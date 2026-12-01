"""Owner and guardian operations for the demo Safe:  python -m ops <command>

Owner commands are Safe transactions signed by the cold owner keys in .env.demo (threshold of them) and relayed
by a funded account (RELAYER_PK, default GUARDIAN1_PK). The relayer only pays gas; it cannot change what was signed.

Immediate (tightening) owner commands go through at once. Protected (loosening) ones run the full timelock flow:
  1. the owners schedule the exact call in ActionTimelock,
  2. guardians may veto it during the review window,
  3. once it matures, the owners send that exact call and OwnerTxGuard consumes the approval.
Re-running a protected command picks up where it left off. --direct skips the timelock to show the guard refusing.

  status                         registry state, watchers, pending timelock actions
  rearm <1|2|3|address>          protected   give a watchtower back its one pause
  resume                         protected   clear an incident pause
  sweep <eth|hwgusd> <amount>    protected   move funds to the registered cold wallet
  set-operator <address>         protected   replace the hot payout signer
  pause                          immediate   owner incident pause
  revoke-operator                immediate   remove the hot signer, voiding its queued payouts
  lower-cap <eth|hwgusd> <amt>   immediate   lower an asset's rolling cap
  cancel <opId>                  immediate   withdraw a scheduled action
  escalate                       guardian    turn a watchtower pause into an incident pause
  veto <opId>                    guardian    veto a scheduled action during review
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
from decimal import Decimal
from pathlib import Path

from eth_account import Account
from eth_utils import keccak
from web3 import Web3
from web3.exceptions import ContractCustomError, ContractLogicError
from web3.logs import DISCARD

REPO = Path(__file__).resolve().parent.parent
ZERO = "0x0000000000000000000000000000000000000000"
STATUS = ["Available", "MonitoringLocked", "TemporarilyPaused", "IncidentPaused"]
EXPLORER = "https://sepolia.etherscan.io/tx/"


def load_env(path: Path) -> dict:
    out = {}
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k.strip()] = v.split("#", 1)[0].strip()
    return out


def abi(name: str) -> list:
    p = REPO / "out" / f"{name}.sol" / f"{name}.json"
    if not p.exists():
        sys.exit(f"{p} missing: run `forge build` first")
    return json.loads(p.read_text())["abi"]


class Ops:
    def __init__(self, rpc: str, deployment: dict, env: dict):
        self.w3 = Web3(Web3.HTTPProvider(rpc, request_kwargs={"timeout": 30}))
        self.d = deployment
        c = lambda key, name: self.w3.eth.contract(Web3.to_checksum_address(deployment[key]), abi=abi(name))
        self.safe = c("safe", "Safe")
        self.registry = c("registry", "WatchtowerRegistry")
        self.module = c("payoutModule", "PayoutModule")
        self.timelock = c("timelock", "ActionTimelock")
        self.guard = c("ownerGuard", "OwnerTxGuard")
        self.token = c("token", "DemoToken")
        self.env = env
        self.errors = {}  # 4-byte selector -> signature, for decoding reverts
        for con in (self.safe, self.registry, self.module, self.timelock, self.guard, self.token):
            for item in con.abi:
                if item["type"] == "error":
                    sig = f"{item['name']}({','.join(i['type'] for i in item['inputs'])})"
                    self.errors["0x" + keccak(text=sig)[:4].hex()] = sig
        relayer_key = env.get("RELAYER_PK") or env.get("GUARDIAN1_PK")
        self.relayer = Account.from_key(relayer_key) if relayer_key else None
        self._nonce = 0
        self._min_block = 0  # block of our last included transaction
        try:
            self.w3.provider.make_request("anvil_nodeInfo", [])["result"]
            self.anvil = True
        except Exception:
            self.anvil = False

    # ------------------------------------------------------------------ helpers

    def owner_keys(self) -> list:
        owners = {o.lower() for o in self.safe.functions.getOwners().call()}
        threshold = self.safe.functions.getThreshold().call()
        accts = [Account.from_key(self.env[f"OWNER{i}_PK"]) for i in (1, 2, 3) if self.env.get(f"OWNER{i}_PK")]
        accts = list({a.address.lower(): a for a in accts if a.address.lower() in owners}.values())
        if len(accts) < threshold:
            sys.exit(f"need {threshold} owner keys in .env.demo, found {len(accts)}")
        return sorted(accts[:threshold], key=lambda a: int(a.address, 16))  # Safe wants ascending signers

    def decode(self, e: Exception) -> str:
        data = getattr(e, "data", None) or (e.args[1] if len(e.args) > 1 else None)
        if isinstance(data, dict):
            data = data.get("data")
        if isinstance(data, str) and data.startswith("0x") and len(data) >= 10:
            sel = data[:10]
            if sel == "0x08c379a0":  # Error(string)
                try:
                    return "Error(" + self.w3.codec.decode(["string"], bytes.fromhex(data[10:]))[0] + ")"
                except Exception:
                    pass
            sig = self.errors.get(sel)
            if sig:
                types = sig[sig.index("(") + 1:-1]
                args = ""
                if types:
                    try:
                        args = ", ".join(str(a) for a in self.w3.codec.decode(types.split(","), bytes.fromhex(data[10:])))
                    except Exception:
                        pass
                return f"{sig.split('(')[0]}({args})"
            return f"revert {sel}"
        return str(e)

    def chain_time(self) -> int:
        return self.w3.eth.get_block("latest")["timestamp"]

    def read(self, fn):
        """Call a view at or after our last included transaction. Load-balanced RPCs can route a read to a node
        that has not seen that block yet, which would show stale state (an unscheduled action, an old Safe nonce)."""
        for _ in range(30):
            try:
                n = max(self._min_block, self.w3.eth.block_number)
                return fn.call(block_identifier=n)
            except (ContractLogicError, ContractCustomError):
                raise
            except Exception:
                time.sleep(2)
        sys.exit("RPC did not catch up with our last transaction; try again or use --rpc")

    def send(self, fn, label: str, sender=None) -> dict:
        """Simulate, then send from `sender` (default: relayer). Exits with the decoded reason if it would revert."""
        acct = sender or self.relayer
        if acct is None:
            sys.exit("no relayer: set RELAYER_PK or GUARDIAN1_PK in .env.demo. Nothing sent.")
        try:
            fn.call({"from": acct.address})
        except (ContractLogicError, ContractCustomError, ValueError) as e:
            sys.exit(f"  {label}: would revert with {self.decode(e)}. Nothing sent.")
        base = self.w3.eth.get_block("latest")["baseFeePerGas"]
        prio = max(1, min(self.w3.eth.max_priority_fee, Web3.to_wei(0.01, "gwei")))
        tx = fn.build_transaction({
            "from": acct.address,
            "nonce": max(self.w3.eth.get_transaction_count(acct.address, "pending"), self._nonce if acct is self.relayer else 0),
            "maxPriorityFeePerGas": prio,
            "maxFeePerGas": 2 * base + prio,
            "chainId": self.w3.eth.chain_id,
        })
        # Glamsterdam repricing: trust the node's estimate. Safe needs headroom for the 63/64 rule.
        tx["gas"] = min(int(self.w3.eth.estimate_gas(tx) * 1.5), 16_000_000)
        h = self.w3.eth.send_raw_transaction(acct.sign_transaction(tx).raw_transaction)
        if acct is self.relayer:
            self._nonce = tx["nonce"] + 1
        print(f"  {label}: sent {Web3.to_hex(h)}")
        r = self.w3.eth.wait_for_transaction_receipt(h, timeout=180, poll_latency=2)
        ok = r["status"] == 1
        self._min_block = max(self._min_block, r["blockNumber"])
        print(f"  {label}: {'included' if ok else 'REVERTED'} in block {r['blockNumber']}, gas {r['gasUsed']:,}"
              + ("" if self.anvil else f"  {EXPLORER}{Web3.to_hex(h)}"))
        if not ok:
            sys.exit(1)
        return r

    def safe_tx(self, to: str, value: int, data: bytes, label: str) -> dict:
        """Owner-signed Safe transaction: Call only, no refunds (OwnerTxGuard rejects anything else)."""
        to = Web3.to_checksum_address(to)
        nonce = self.read(self.safe.functions.nonce())
        h = self.read(self.safe.functions.getTransactionHash(to, value, data, 0, 0, 0, 0, ZERO, ZERO, nonce))
        sigs = b""
        for a in self.owner_keys():
            s = Account.unsafe_sign_hash(h, a.key)
            sigs += s.r.to_bytes(32, "big") + s.s.to_bytes(32, "big") + bytes([s.v])
        fn = self.safe.functions.execTransaction(to, value, data, 0, 0, 0, 0, ZERO, ZERO, sigs)
        return self.send(fn, label)

    def op_id(self, to: str, value: int, data: bytes) -> bytes:
        return self.timelock.functions.opId(Web3.to_checksum_address(to), value, data, 0).call()

    def wait_until(self, t: int):
        """Wait for chain time to reach t. On an anvil fork, jump the clock instead."""
        if self.anvil:
            gap = t - self.chain_time()
            if gap > 0:
                self.w3.provider.make_request("evm_increaseTime", [gap + 1])
                self.w3.provider.make_request("evm_mine", [])
            return
        while True:
            left = t - self.chain_time()
            if left <= 0:
                return
            print(f"  review window: {left}s left (guardians can veto until then)", end="\r", flush=True)
            time.sleep(min(6, max(2, left)))

    # ------------------------------------------------------------------ flows

    def immediate(self, to: str, data: bytes, label: str):
        print(f"{label} (immediate)")
        self.safe_tx(to, 0, data, label)

    def protected(self, to: str, value: int, data: bytes, label: str, *, direct=False, schedule_only=False):
        if direct:
            print(f"{label} without the timelock (expect the owner guard to refuse)")
            self.safe_tx(to, value, data, label)
            return
        oid = self.op_id(to, value, data)
        print(f"{label} (protected)\n  opId {Web3.to_hex(oid)}")
        ready = self.read(self.timelock.functions.readyAt(oid))
        if ready == 0:
            sched = self.timelock.functions.schedule(Web3.to_checksum_address(to), value, data, 0)
            r = self.safe_tx(self.d["timelock"], 0, bytes.fromhex(sched._encode_transaction_data()[2:]), "schedule")
            # The receipt also holds Safe events; skip them quietly instead of warning.
            ready = self.timelock.events.Scheduled().process_receipt(r, errors=DISCARD)[0]["args"]["readyAt"]
        else:
            print(f"  already scheduled, matures at {ready}")
        if schedule_only:
            print(f"  scheduled. Matures in {max(0, ready - self.chain_time())}s; run the same command again to execute.")
            return
        self.wait_until(ready)
        print()
        if self.read(self.timelock.functions.readyAt(oid)) == 0:
            sys.exit("  the action is no longer scheduled: a guardian vetoed it or the owners cancelled it.")
        self.safe_tx(to, value, data, "execute")

    def guardian(self, fn, label: str):
        key = self.env.get("GUARDIAN1_PK")
        acct = Account.from_key(key)
        print(f"{label} (guardian {acct.address})")
        self.send(fn, label, sender=acct)

    def status(self):
        r = self.registry.functions
        st = r.status().call()
        print(f"registry: {STATUS[st]}  (fresh {r.freshCount().call()}/{len(r.getWatchers().call())}, need {r.minFresh().call()})")
        now = self.chain_time()
        until = r.pausedUntil().call()
        if until > now:
            print(f"  temporary pause by {r.pausedBy().call()} for {until - now}s more")
        if r.incidentPaused().call():
            print("  INCIDENT PAUSE: owners must `resume`")
        for i, w in enumerate(r.getWatchers().call(), 1):
            active, armed, last_hb, last_block, _ = r.watchers(w).call()
            age = f"{now - last_hb}s ago" if last_hb else "never"
            print(f"  watcher {i} {w}  {'armed' if armed else 'DISARMED (needs rearm)'}  heartbeat {age}")
        print(f"operator (hot signer): {self.module.functions.operator().call()}")
        print(f"timelock delay: {self.timelock.functions.delay().call()}s   relayer: {self.relayer.address} "
              f"({Web3.from_wei(self.w3.eth.get_balance(self.relayer.address), 'ether')} ETH)")
        pending = self.pending()
        print(f"pending timelock actions: {len(pending)}")
        for oid, ready, to, data in pending:
            state = f"matures in {ready - now}s" if ready > now else "matured, ready to execute"
            print(f"  {Web3.to_hex(oid)}  {state}  to {to}  data {Web3.to_hex(data)[:10]}")

    def pending(self) -> list:
        start = int(self.d.get("startBlock", 0))
        head = self.w3.eth.block_number
        ev = self.timelock.events.Scheduled
        out, step, frm = [], 5000, start
        while frm <= head:
            to = min(head, frm + step - 1)
            try:
                logs = ev.get_logs(from_block=frm, to_block=to)
            except Exception:
                if step <= 500:
                    raise
                step //= 4
                continue
            for lg in logs:
                ready = self.timelock.functions.readyAt(lg["args"]["id"]).call()
                if ready:
                    out.append((lg["args"]["id"], ready, lg["args"]["to"], lg["args"]["data"]))
            frm = to + 1
        return out


def asset_of(ops: Ops, name: str) -> str:
    n = name.lower()
    if n == "eth":
        return ZERO
    if n in ("hwgusd", "token"):
        return ops.d["token"]
    sys.exit("asset must be eth or hwgusd")


def main():
    sys.stdout.reconfigure(line_buffering=True)  # keep progress lines in order with error exits
    p = argparse.ArgumentParser(prog="python -m ops", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("command")
    p.add_argument("args", nargs="*")
    p.add_argument("--rpc", help="RPC URL (default OPS_RPC_URL, else publicnode)")
    p.add_argument("--deployment", default=str(REPO / "deployments" / "11155111.json"))
    p.add_argument("--direct", action="store_true", help="protected commands: skip the timelock (the guard should refuse)")
    p.add_argument("--schedule-only", action="store_true", help="protected commands: schedule and stop")
    a = p.parse_args()

    env = load_env(REPO / ".env.demo")  # demo role keys only; .env (deployer key) is never read
    # publicnode by default: in testing, Alchemy's load balancer often served a "latest" block minutes behind.
    rpc = a.rpc or os.environ.get("OPS_RPC_URL") or "https://ethereum-sepolia-rpc.publicnode.com"
    ops = Ops(rpc, json.loads(Path(a.deployment).read_text()), env)
    reg, mod, tl = ops.registry.functions, ops.module.functions, ops.timelock.functions
    enc = lambda fn: bytes.fromhex(fn._encode_transaction_data()[2:])
    prot = lambda to, value, data, label: ops.protected(to, value, data, label, direct=a.direct, schedule_only=a.schedule_only)
    cmd, args = a.command, a.args

    def need(n, usage):
        if len(args) != n:
            sys.exit(f"usage: python -m ops {cmd} {usage}")

    if cmd == "status":
        ops.status()
    elif cmd == "rearm":
        need(1, "<1|2|3|address>")
        w = ops.d["watchers"][int(args[0]) - 1] if args[0] in ("1", "2", "3") else args[0]
        w = Web3.to_checksum_address(w)
        if reg.watchers(w).call()[1]:
            print(f"watcher {w} is already armed; nothing to do.")
            return
        prot(ops.d["registry"], 0, enc(reg.rearm(w)), f"rearm {w}")
    elif cmd == "resume":
        if not reg.incidentPaused().call():
            print("no incident pause is active; nothing to do.")
            return
        prot(ops.d["registry"], 0, enc(reg.resumeFromIncident()), "resumeFromIncident")
    elif cmd == "sweep":
        need(2, "<eth|hwgusd> <amount>")
        amt = int(Decimal(args[1]) * 10**18)
        cold = ops.guard.functions.coldWallet().call()
        if asset_of(ops, args[0]) == ZERO:
            prot(cold, amt, b"", f"sweep {args[1]} ETH to cold wallet {cold}")
        else:
            prot(ops.d["token"], 0, enc(ops.token.functions.transfer(cold, amt)), f"sweep {args[1]} hwgUSD to cold wallet {cold}")
    elif cmd == "set-operator":
        need(1, "<address>")
        prot(ops.d["payoutModule"], 0, enc(mod.setOperator(Web3.to_checksum_address(args[0]))), f"setOperator {args[0]}")
    elif cmd == "pause":
        ops.immediate(ops.d["registry"], enc(reg.ownerPause()), "ownerPause")
    elif cmd == "revoke-operator":
        ops.immediate(ops.d["payoutModule"], enc(mod.revokeOperator()), "revokeOperator")
    elif cmd == "lower-cap":
        need(2, "<eth|hwgusd> <amount>")
        ops.immediate(ops.d["payoutModule"], enc(mod.lowerCap(asset_of(ops, args[0]), int(Decimal(args[1]) * 10**18))), f"lowerCap {args[0]} {args[1]}")
    elif cmd == "cancel":
        need(1, "<opId>")
        ops.immediate(ops.d["timelock"], enc(tl.cancel(bytes.fromhex(args[0].removeprefix("0x")))), "cancel")
    elif cmd == "escalate":
        ops.guardian(reg.escalate(), "escalate")
    elif cmd == "veto":
        need(1, "<opId>")
        ops.guardian(tl.veto(bytes.fromhex(args[0].removeprefix("0x"))), "veto")
    else:
        p.print_help()
        sys.exit(2)


if __name__ == "__main__":
    main()
