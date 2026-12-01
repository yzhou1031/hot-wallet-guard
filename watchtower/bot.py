"""Hot Wallet Guard watchtower (PRD F8).

One process = one watchtower, with its own key, its own RPC endpoint and its own state file.
Each cycle it:
  1. reads new blocks in order, checking that each block's parent hash matches the block it processed
     before (reorg check; on a mismatch it rewinds and re-reads);
  2. pulls Safe outflows from receipts' logs:
       - native ETH: EIP-7708 Transfer logs from SYSTEM_ADDRESS 0xff..fe with topic1 = Safe;
       - ERC-20: Transfer logs from allowlisted token contracts with topic1 = Safe;
     PayoutModule events are logged for context only and never used for detection;
  3. runs the rolling-window rule and, when it fires, submits registry.pause() if this watcher is armed
     and no explicit pause is active;
  4. heartbeats with its processed checkpoint (a recent canonical block number and hash), but only while
     it is caught up with no gaps. A watcher with unreconciled data stops reporting healthy progress.
Everything it observes or does is appended to logs/watcher<N>.jsonl for the N3 latency measurements.
"""

from __future__ import annotations

import json
import os
import time
from dataclasses import asdict
from pathlib import Path

from eth_account import Account
from web3 import Web3
from web3.exceptions import ContractLogicError

from .detector import Outflow, RollingDetector

SYSTEM_ADDRESS = "0xfffffffffffffffffffffffffffffffffffffffe"
TRANSFER_TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
ROOT = Path(__file__).resolve().parent

REGISTRY_ABI = json.loads("""[
 {"type":"function","name":"heartbeat","stateMutability":"nonpayable","inputs":[{"name":"b","type":"uint64"},{"name":"h","type":"bytes32"}],"outputs":[]},
 {"type":"function","name":"pause","stateMutability":"nonpayable","inputs":[],"outputs":[]},
 {"type":"function","name":"status","stateMutability":"view","inputs":[],"outputs":[{"type":"uint8"}]},
 {"type":"function","name":"watchers","stateMutability":"view","inputs":[{"type":"address"}],
  "outputs":[{"name":"active","type":"bool"},{"name":"armed","type":"bool"},{"name":"lastHeartbeat","type":"uint64"},{"name":"lastBlock","type":"uint64"},{"name":"lastCounted","type":"uint64"}]},
 {"type":"function","name":"pausedUntil","stateMutability":"view","inputs":[],"outputs":[{"type":"uint64"}]},
 {"type":"function","name":"pausedBy","stateMutability":"view","inputs":[],"outputs":[{"type":"address"}]},
 {"type":"function","name":"maxBlockLag","stateMutability":"view","inputs":[],"outputs":[{"type":"uint64"}]},
 {"type":"function","name":"heartbeatLifetime","stateMutability":"view","inputs":[],"outputs":[{"type":"uint64"}]}
]""")
STATUS = ["Available", "MonitoringLocked", "TemporarilyPaused", "IncidentPaused"]


def _hex(b) -> str:
    return b.hex() if isinstance(b, str) else "0x" + bytes(b).hex().removeprefix("0x")


class Watchtower:
    def __init__(self, wid: int, rpc_url: str, private_key: str, deployment: dict, *,
                 eth_threshold: int, token_threshold: int, window_s: int = 60,
                 heartbeat_every: int = 20, poll_s: float = 3.0, max_range: int = 200,
                 dry_run: bool = False, pause_stagger_s: float = 3.0, start_block: int | None = None):
        self.id = wid
        self.w3 = Web3(Web3.HTTPProvider(rpc_url, request_kwargs={"timeout": 30}))
        self.acct = Account.from_key(private_key)
        self.d = deployment
        self.safe = Web3.to_checksum_address(deployment["safe"])
        self.token = Web3.to_checksum_address(deployment["token"])
        self.module = Web3.to_checksum_address(deployment["payoutModule"])
        self.registry = self.w3.eth.contract(Web3.to_checksum_address(deployment["registry"]), abi=REGISTRY_ABI)
        self.safe_topic = "0x" + "0" * 24 + self.safe[2:].lower()
        self.detector = RollingDetector(window_s, {"ETH": eth_threshold, self.token.lower(): token_threshold})
        self.heartbeat_every = heartbeat_every
        self.poll_s = poll_s
        self.max_range = max_range
        self.dry_run = dry_run
        self.pause_stagger_s = pause_stagger_s * (wid - 1)
        self.state_path = ROOT / "state" / f"watcher{wid}.json"
        self.log_path = ROOT / "logs" / f"watcher{wid}.jsonl"
        self.state_path.parent.mkdir(exist_ok=True)
        self.log_path.parent.mkdir(exist_ok=True)
        self.state = self._load_state(start_block)
        self.last_hb_wall = 0.0
        self.max_lag = self.registry.functions.maxBlockLag().call()
        self._block_cache: dict[int, dict] = {}
        self._next_nonce = 0  # local nonce floor: some providers report a stale pending nonce

    # ------------------------------------------------------------------ persistence / logging

    def _load_state(self, start_block):
        if self.state_path.exists():
            s = json.loads(self.state_path.read_text())
            self.log("resume", last_processed=s["last_processed"], note="backfilling from saved checkpoint")
            return s
        head = self.w3.eth.block_number
        start = start_block if start_block is not None else head - 1
        b = self.w3.eth.get_block(start)
        return {"last_processed": start, "hashes": {str(start): _hex(b["hash"])}}

    def _save_state(self):
        hashes = self.state["hashes"]
        for k in sorted(hashes, key=int)[:-64]:  # keep the last 64 block hashes for reorg checks
            del hashes[k]
        tmp = self.state_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.state))
        os.replace(tmp, self.state_path)

    def log(self, kind: str, **fields):
        rec = {"t": round(time.time(), 3), "watcher": self.id, "type": kind, **fields}
        line = json.dumps(rec, default=str)
        print(line, flush=True)
        with self.log_path.open("a") as f:
            f.write(line + "\n")

    # ------------------------------------------------------------------ chain reading

    def _block(self, n: int) -> dict:
        b = self._block_cache.get(n)
        if b is None:
            b = self.w3.eth.get_block(n)
            self._block_cache[n] = b
            if len(self._block_cache) > 256:
                self._block_cache.pop(min(self._block_cache))
        return b

    def _check_reorg(self, next_block: int) -> bool:
        """True if next_block's parent hash doesn't match what we recorded for next_block - 1."""
        prev = self.state["hashes"].get(str(next_block - 1))
        if prev is None:
            return False
        parent = _hex(self._block(next_block)["parentHash"])
        return parent.lower() != prev.lower()

    def _rewind(self, from_block: int):
        depth = 0
        n = from_block - 1
        # Walk back until our recorded hash agrees with the canonical chain again.
        while str(n) in self.state["hashes"] and depth < 32:
            self._block_cache.pop(n, None)
            if _hex(self._block(n)["hash"]).lower() == self.state["hashes"][str(n)].lower():
                break
            del self.state["hashes"][str(n)]
            n -= 1
            depth += 1
        dropped = self.detector.forget_blocks_after(n)
        self.state["last_processed"] = n
        self.log("reorg", rewound_to=n, depth=depth, dropped_outflows=dropped)

    def _logs(self, frm: int, to: int) -> list[dict]:
        eth = self.w3.eth.get_logs({"fromBlock": frm, "toBlock": to, "address": Web3.to_checksum_address(SYSTEM_ADDRESS),
                                    "topics": [TRANSFER_TOPIC, self.safe_topic]})
        tok = self.w3.eth.get_logs({"fromBlock": frm, "toBlock": to, "address": self.token,
                                    "topics": [TRANSFER_TOPIC, self.safe_topic]})
        ctx = self.w3.eth.get_logs({"fromBlock": frm, "toBlock": to, "address": self.module})
        return [("ETH", l) for l in eth] + [(self.token.lower(), l) for l in tok] + [("ctx", l) for l in ctx]

    # ------------------------------------------------------------------ transactions

    def _send(self, fn, label: str) -> dict | None:
        if self.dry_run:
            self.log("dry_run", action=label)
            return None
        try:
            fn.call({"from": self.acct.address})  # simulate first; skip cleanly if it would revert
        except ContractLogicError as e:
            self.log("skip", action=label, reason=str(e))
            return None
        base = self._block(self.w3.eth.block_number)["baseFeePerGas"]
        try:
            prio = min(self.w3.eth.max_priority_fee, Web3.to_wei(0.01, "gwei"))
        except Exception:
            prio = 1
        prio = max(prio, 1)
        tx = fn.build_transaction({
            "from": self.acct.address,
            "nonce": max(self.w3.eth.get_transaction_count(self.acct.address, "pending"), self._next_nonce),
            "maxPriorityFeePerGas": prio,
            "maxFeePerGas": 2 * base + prio,
            "chainId": self.w3.eth.chain_id,
        })
        # Glamsterdam repricing: always trust the node's estimate, plus a margin.
        tx["gas"] = int(self.w3.eth.estimate_gas(tx) * 1.2)
        signed = self.acct.sign_transaction(tx)
        h = self.w3.eth.send_raw_transaction(signed.raw_transaction)
        self._next_nonce = tx["nonce"] + 1
        r = self.w3.eth.wait_for_transaction_receipt(h, timeout=120, poll_latency=1)
        return {"tx": _hex(h), "block": r["blockNumber"], "status": r["status"], "gasUsed": r["gasUsed"]}

    # ------------------------------------------------------------------ main steps

    def process(self) -> bool:
        """Read new blocks up to head - 1. Returns True when fully caught up.

        One confirmation: a heartbeat checkpoint must be older than the block that includes it (the registry
        checks blockhash(checkpoint)), and load-balanced providers can serve a head their log nodes lack."""
        head = self.w3.eth.block_number - 1
        frm = self.state["last_processed"] + 1
        if frm > head:
            return True
        if self._check_reorg(frm):
            self._rewind(frm)
            return False
        to = min(head, frm + self.max_range - 1)
        events = sorted(self._logs(frm, to), key=lambda x: (x[1]["blockNumber"], x[1]["logIndex"]))
        seen_wall = time.time()
        for asset, lg in events:
            if asset == "ctx":
                self.log("module_event", block=lg["blockNumber"], topic0=_hex(lg["topics"][0])[:10], tx=_hex(lg["transactionHash"]))
                continue
            blk = self._block(lg["blockNumber"])
            o = Outflow(asset=asset, amount=int(_hex(lg["data"]), 16), block_number=lg["blockNumber"],
                        block_hash=_hex(lg["blockHash"]), log_index=lg["logIndex"], timestamp=blk["timestamp"],
                        tx_hash=_hex(lg["transactionHash"]), recipient="0x" + _hex(lg["topics"][2])[-40:])
            self.log("outflow", asset=asset, amount=o.amount, block=o.block_number, block_ts=o.timestamp,
                     tx=o.tx_hash, log_index=o.log_index, to=o.recipient,
                     observed_after_s=round(seen_wall - o.timestamp, 1), source="EIP-7708" if asset == "ETH" else "ERC-20")
            trig = self.detector.add(o)
            if trig:
                self.on_trigger(trig, seen_wall)
        last = self._block(to)
        self.state["last_processed"] = to
        self.state["hashes"][str(to)] = _hex(last["hash"])
        self._save_state()
        return to >= head

    def on_trigger(self, trig, seen_wall: float):
        o = trig.last
        self.log("detect", asset=trig.asset, window_total=trig.window_total, threshold=trig.threshold,
                 trigger_block=o.block_number, trigger_tx=o.tx_hash, detect_after_s=round(seen_wall - o.timestamp, 1))
        if self.pause_stagger_s:
            time.sleep(self.pause_stagger_s)  # let watcher 1 go first; others pause only if it didn't
        status = self.registry.functions.status().call()
        me = self.registry.functions.watchers(self.acct.address).call()
        if status in (2, 3):
            self.log("pause_not_needed", status=STATUS[status], paused_by=self.registry.functions.pausedBy().call())
            return
        if not me[1]:
            self.log("pause_not_possible", reason="watcher disarmed (needs timelocked rearm)")
            return
        res = self._send(self.registry.functions.pause(), "pause")
        if res:
            res["inclusion_after_s"] = round(self._block(res["block"])["timestamp"] - o.timestamp, 1)
            res["blocks_after_trigger"] = res["block"] - o.block_number
            if res["status"] == 1:
                self.log("pause_sent", **res)
            else:
                # Another watcher's pause landed first (PauseActive). A revert leaves this watcher armed.
                self.log("pause_lost_race", paused_by=self.registry.functions.pausedBy().call(), **res)

    def maybe_heartbeat(self, caught_up: bool):
        if time.time() - self.last_hb_wall < self.heartbeat_every:
            return
        if not caught_up:
            self.log("heartbeat_withheld", reason="not caught up", last_processed=self.state["last_processed"])
            return
        cp = self.state["last_processed"]
        head = self.w3.eth.block_number
        if cp >= head or head - cp >= self.max_lag:  # would be too old by inclusion
            self.log("heartbeat_withheld", reason="checkpoint too old", checkpoint=cp, head=head)
            return
        on_chain_last = self.registry.functions.watchers(self.acct.address).call()[3]
        if cp <= on_chain_last:
            return  # nothing new to report yet
        res = self._send(self.registry.functions.heartbeat(cp, bytes.fromhex(self.state["hashes"][str(cp)][2:])), "heartbeat")
        self.last_hb_wall = time.time()
        if res:
            self.log("heartbeat", checkpoint=cp, **res)

    def run(self):
        self.log("start", address=self.acct.address, safe=self.safe, rpc=self.w3.provider.endpoint_uri.split("/v2/")[0].split("/v3/")[0],
                 thresholds=self.detector.thresholds, window_s=self.detector.window_s, dry_run=self.dry_run)
        while True:
            try:
                caught_up = self.process()
                self.maybe_heartbeat(caught_up)
            except KeyboardInterrupt:
                raise
            except Exception as e:  # keep running; a failing RPC just means no heartbeat (fail closed)
                self.log("error", error=f"{type(e).__name__}: {e}"[:300])
                time.sleep(self.poll_s)
            time.sleep(self.poll_s)
