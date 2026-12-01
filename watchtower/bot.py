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

import hashlib
import json
import os
import time

from pathlib import Path

from eth_account import Account
from web3 import Web3
from web3.exceptions import ContractLogicError, TransactionNotFound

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
    return Web3.to_hex(hexstr=b) if isinstance(b, str) else Web3.to_hex(b)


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
        suffix = ".dry-run" if dry_run else ""
        self.state_path = ROOT / "state" / f"watcher{wid}{suffix}.json"
        self.log_path = ROOT / "logs" / f"watcher{wid}.jsonl"
        self.state_path.parent.mkdir(exist_ok=True)
        self.log_path.parent.mkdir(exist_ok=True)
        self.state = self._load_state(start_block)
        self.last_hb_wall = 0.0
        self.max_lag = self.registry.functions.maxBlockLag().call()
        self._block_cache: dict[int, dict] = {}
        self._next_nonce = 0  # local nonce floor: some providers report a stale pending nonce

    # ------------------------------------------------------------------ persistence / logging

    def _config(self):
        return {"chain": self.w3.eth.chain_id, "registry": self.registry.address, "safe": self.safe,
                "signer": self.acct.address, "window": self.detector.window_s, "thresholds": self.detector.thresholds,
                "dry_run": self.dry_run}

    def _new_state(self, number, block):
        return {"version": 2, "config": self._config(), "last_processed": number,
                "hashes": {str(number): _hex(block["hash"])},
                "windows": {str(number): {"events": [], "fired": {}}}, "responses": []}

    @staticmethod
    def _checksum(state):
        return hashlib.sha256(json.dumps(state, sort_keys=True).encode()).hexdigest()

    def _load_state(self, start_block):
        if self.state_path.exists():
            s = json.loads(self.state_path.read_text())
            cp = s["last_processed"]
            if str(cp) not in s["hashes"] or max(map(int, s["hashes"])) != cp:
                raise ValueError("incomplete checkpoint history")
            if "version" in s:
                checksum = s.pop("checksum", None)
                if checksum != self._checksum(s):
                    raise ValueError("watchtower state checksum mismatch")
                if s["version"] != 2 or s["config"] != self._config():
                    raise ValueError("checkpoint version or watchtower configuration changed")
                if s["windows"].keys() != s["hashes"].keys() or not isinstance(s["responses"], list):
                    raise ValueError("incomplete detector or response state")
                self.detector.restore(s["windows"][str(cp)])
            elif s.keys() != {"last_processed", "hashes"}:
                raise ValueError("unrecognized legacy watchtower state")
            self.log("resume", last_processed=cp)
            return s
        start = start_block if start_block is not None else max(0, self.w3.eth.block_number - 1)
        block = self.w3.eth.get_block(start)
        if start_block is None:
            # A fresh watcher also needs the active window preceding its first heartbeat.
            return {"last_processed": start, "hashes": {str(start): _hex(block["hash"])}}
        return self._new_state(start, block)

    def _save_state(self):
        tmp = self.state_path.with_suffix(".tmp")
        with tmp.open("w") as f:
            json.dump({**self.state, "checksum": self._checksum(self.state)}, f)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, self.state_path)

    def log(self, kind: str, **fields):
        rec = {"t": round(time.time(), 3), "watcher": self.id, "type": kind, **fields}
        line = json.dumps(rec, default=str)
        print(line, flush=True)
        with self.log_path.open("a") as f:
            f.write(line + "\n")

    # ------------------------------------------------------------------ chain reading

    def _ancestor(self):
        for number in sorted(map(int, self.state["hashes"]), reverse=True):
            block = self.w3.eth.get_block(number)
            if _hex(block["hash"]) == self.state["hashes"][str(number)]:
                return number, block
        self.log("reorg_unresolved", last_processed=self.state["last_processed"])
        return None

    def _migrate(self, number, block):
        # Any trigger before a full window without outflows has expired. A
        # fixed lookback can erase the cooldown that determined a later firing.
        replay_cutoff = block["timestamp"] - self.detector.window_s
        floor = max(0, int(self.d.get("startBlock", 1)) - 1)
        floor = min(floor, number)
        quiet_tip = block
        while number > floor:
            transfers = any(asset != "ctx" for asset, _ in self._logs(block))
            parent = self.w3.eth.get_block(number - 1)
            if parent["number"] != number - 1 or parent["hash"] != block["parentHash"]:
                raise ValueError("chain changed during legacy window reconstruction")
            if transfers:
                quiet_tip = parent
            elif quiet_tip["timestamp"] - parent["timestamp"] >= self.detector.window_s:
                block = quiet_tip
                break
            number, block = number - 1, parent
        number = block["number"]
        if self.w3.eth.get_block(number)["hash"] != block["hash"]:
            raise ValueError("chain changed during legacy window reconstruction")
        # Keep this original horizon in the durable state. Chunked replay (or a
        # restart during it) must warm cooldowns without responding to incidents
        # already expired when migration began. Existing v2 pending responses
        # are reconciled separately and are never discarded by this cutoff.
        state = self._new_state(number, block)
        state["replay_cutoff"] = replay_cutoff
        self._commit(state)
        self.log("rebuild_window", from_block=number + 1)

    def _rewind(self, number):
        # Each retained checkpoint has its own detector snapshot. Restoring one
        # recovers expired-on-the-old-tip events as well as canonical cooldowns.
        hashes = {k: h for k, h in self.state["hashes"].items() if int(k) <= number}
        windows = {k: self.state["windows"][k] for k in hashes}
        self._commit({**self.state, "hashes": hashes, "windows": windows, "last_processed": number})
        self.detector.restore(windows[str(number)])
        self.log("reorg", rewound_to=number)

    def _logs(self, block):
        # EIP-234 pins empty results as well as returned logs to this block.
        block_hash = _hex(block["hash"])
        transfer = {"blockHash": block_hash, "topics": [TRANSFER_TOPIC, self.safe_topic]}
        eth = self.w3.eth.get_logs({**transfer, "address": Web3.to_checksum_address(SYSTEM_ADDRESS)})
        tok = self.w3.eth.get_logs({**transfer, "address": self.token})
        ctx = self.w3.eth.get_logs({"blockHash": block_hash, "address": self.module})
        events = [("ETH", l) for l in eth] + [(self.token.lower(), l) for l in tok] + [("ctx", l) for l in ctx]
        for asset, lg in events:
            if lg["blockNumber"] != block["number"] or lg.get("removed") or _hex(lg["blockHash"]) != block_hash:
                raise ValueError("log does not belong to verified block range")
            address = {"ETH": SYSTEM_ADDRESS, "ctx": self.module}.get(asset, self.token)
            if lg["address"].lower() != address.lower() or not lg["topics"]:
                raise ValueError("unexpected log source")
            if asset != "ctx":
                topics = list(map(_hex, lg["topics"]))
                if (len(topics) != 3 or topics[:2] != [TRANSFER_TOPIC, self.safe_topic]
                        or len(topics[2]) != 66 or len(_hex(lg["data"])) != 66):
                    raise ValueError("malformed Transfer log")
        return sorted(events, key=lambda item: item[1]["logIndex"])

    # ------------------------------------------------------------------ transactions

    def _sign(self, fn):
        fn.call({"from": self.acct.address})
        base = self.w3.eth.get_block(self.w3.eth.block_number)["baseFeePerGas"]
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
        return {"raw": _hex(signed.raw_transaction), "hash": _hex(signed.hash), "nonce": tx["nonce"]}

    def _broadcast(self, signed):
        raw = bytes.fromhex(signed["raw"][2:])
        if _hex(Web3.keccak(raw)) != signed["hash"]:
            raise ValueError("signed transaction does not match saved hash")
        h = self.w3.eth.send_raw_transaction(raw)
        if _hex(h) != signed["hash"]:
            raise ValueError("RPC returned unexpected transaction hash")
        self._next_nonce = max(self._next_nonce, signed["nonce"] + 1)
        return self.w3.eth.wait_for_transaction_receipt(h, timeout=120, poll_latency=1)

    def _send(self, fn, label):
        if self.dry_run:
            self.log("dry_run", action=label)
            return None
        try:
            signed = self._sign(fn)
        except ContractLogicError as e:
            self.log("skip", action=label, reason=str(e))
            return None
        receipt = self._broadcast(signed)
        return {"tx": signed["hash"], "block": receipt["blockNumber"], "status": receipt["status"],
                "gasUsed": receipt["gasUsed"]}

    # ------------------------------------------------------------------ main steps

    def _read_range(self, frm, to):
        parent = self.state["hashes"][str(frm - 1)]
        blocks = {}
        events = []
        for n in range(frm, to + 1):
            b = self.w3.eth.get_block(n)
            if b["number"] != n or _hex(b["parentHash"]) != parent:
                raise ValueError("disconnected block range")
            blocks[n] = b
            parent = _hex(b["hash"])
            events.extend(self._logs(b))
        if _hex(self.w3.eth.get_block(to)["hash"]) != parent:
            raise ValueError("chain changed while reading logs")
        return blocks, events

    def _ingest(self, frm, to):
        blocks, events = self._read_range(frm, to)
        # Work on a fresh detector. A malformed log or failed write must leave
        # both the in-memory checkpoint and detector at their previous boundary.
        detector = RollingDetector(self.detector.window_s, self.detector.thresholds)
        detector.restore(self.state["windows"][str(frm - 1)])
        seen = time.time()
        responses = list(self.state["responses"])
        known = {(r["trigger_hash"], r["log_index"]) for r in responses}
        for asset, lg in events:
            n = lg["blockNumber"]
            if asset == "ctx":
                self.log("module_event", block=n, topic0=_hex(lg["topics"][0])[:10], tx=_hex(lg["transactionHash"]))
                continue
            o = Outflow(asset, int(_hex(lg["data"]), 16), n, _hex(lg["blockHash"]), lg["logIndex"],
                        blocks[n]["timestamp"], _hex(lg["transactionHash"]), "0x" + _hex(lg["topics"][2])[-40:])
            self.log("outflow", asset=asset, amount=o.amount, block=n, block_ts=o.timestamp, tx=o.tx_hash,
                     log_index=o.log_index, to=o.recipient, observed_after_s=round(seen - o.timestamp, 1),
                     source="EIP-7708" if asset == "ETH" else "ERC-20")
            trig = detector.add(o)
            if trig and o.uid not in known:
                if o.timestamp <= self.state.get("replay_cutoff", -1):
                    self.log("historical_detect", trigger_block=n, asset=asset,
                             note="expired before checkpoint reconstruction")
                    continue
                known.add(o.uid)
                response = {"asset": asset, "window_total": trig.window_total, "threshold": trig.threshold,
                            "trigger_block": n, "trigger_hash": o.block_hash, "trigger_tx": o.tx_hash, "log_index": o.log_index,
                            "first_ts": trig.first_ts, "first_block": trig.first_block,
                            "detect_after_s": round(seen - trig.first_ts, 1)}
                responses.append(response)
                self.log("detect", **response)
        key = str(to)
        hashes = {**self.state["hashes"], key: _hex(blocks[to]["hash"])}
        windows = {**self.state["windows"], key: detector.snapshot(blocks[to]["timestamp"])}
        for old in sorted(hashes, key=int)[:-64]:
            del hashes[old], windows[old]
        self._commit({**self.state, "last_processed": to, "hashes": hashes, "windows": windows, "responses": responses})
        self.detector = detector

    def _commit(self, state):
        old = self.state
        self.state = state
        try:
            self._save_state()
        except Exception:
            self.state = old
            raise

    def process(self) -> bool:
        """Return healthy only after verified ingestion and response reconciliation."""
        head = self.w3.eth.block_number - 1
        cp = self.state["last_processed"]
        if cp > head:
            return False
        ancestor = self._ancestor()
        if ancestor is None:
            return False
        number, block = ancestor
        if "version" not in self.state:
            self._migrate(number, block)
            cp = self.state["last_processed"]
        elif number != cp:
            self._rewind(number)
            return False
        if cp < head:
            self._ingest(cp + 1, min(head, cp + self.max_range))
        ready = self._responses()
        return ready and self.state["last_processed"] == self.w3.eth.block_number - 1

    def _responses(self):
        oldest = min(map(int, self.state["hashes"]))
        for response in list(self.state["responses"]):
            resolution = response.get("resolution")
            if resolution:
                n, block_hash = resolution
                if _hex(self.w3.eth.get_block(n)["hash"]) == block_hash:
                    if n < oldest:
                        self._remove_response(response)
                    continue
                del response["resolution"]
            canonical = _hex(self.w3.eth.get_block(response["trigger_block"])["hash"]) == response["trigger_hash"]
            if not canonical and "signed" not in response:
                self._remove_response(response)
                continue
            if not self._respond(response, canonical):
                return False
        return True

    def _remove_response(self, response):
        self._commit({**self.state, "responses": [r for r in self.state["responses"] if r is not response]})

    def _resolve(self, response, number, block_hash):
        response["resolution"] = [number, block_hash]
        try:
            self._save_state()
        except Exception:
            del response["resolution"]
            raise
        return True

    def _respond(self, response, canonical):
        signed = response.get("signed")
        if signed:
            try:
                receipt = self.w3.eth.get_transaction_receipt(signed["hash"])
            except TransactionNotFound:
                try:
                    self.w3.eth.get_transaction(signed["hash"])
                except TransactionNotFound:
                    if not canonical or self.dry_run:
                        return False
                    receipt = self._broadcast(signed)  # replay the identical signature and nonce
                else:
                    return False  # known, still pending
        else:
            if self.pause_stagger_s:
                time.sleep(self.pause_stagger_s)
            number = self.w3.eth.block_number
            block_hash = _hex(self.w3.eth.get_block(number)["hash"])
            status = self.registry.functions.status().call(block_identifier=number)
            armed = self.registry.functions.watchers(self.acct.address).call(block_identifier=number)[1]
            if status in (2, 3) or not armed or self.dry_run:
                if status in (2, 3):
                    self.log("pause_not_needed", status=STATUS[status],
                             paused_by=self.registry.functions.pausedBy().call(block_identifier=number))
                elif not armed:
                    self.log("pause_not_possible", reason="watcher disarmed")
                else:
                    self.log("dry_run", action="pause")
                if block_hash != _hex(self.w3.eth.get_block(number)["hash"]):
                    return False
                return self._resolve(response, number, block_hash)
            signed = self._sign(self.registry.functions.pause())
            # Write ahead of broadcast. Even a timeout after RPC acceptance or
            # a process restart will reconcile this exact transaction first.
            response["signed"] = signed
            try:
                self._save_state()
            except Exception:
                del response["signed"]
                raise
            receipt = self._broadcast(signed)
        number = receipt["blockNumber"]
        block = self.w3.eth.get_block(number)
        if _hex(receipt["transactionHash"]) != signed["hash"] or receipt["blockHash"] != block["hash"]:
            return False
        self._next_nonce = max(self._next_nonce, signed["nonce"] + 1)
        fields = {"tx": signed["hash"], "block": number, "gasUsed": receipt["gasUsed"], "status": receipt["status"],
                  "first_block": response["first_block"], "trigger_block": response["trigger_block"],
                  "inclusion_after_s": block["timestamp"] - response["first_ts"],
                  "blocks_after_first": number - response["first_block"],
                  "blocks_after_trigger": number - response["trigger_block"]}
        if receipt["status"] == 1:
            self.log("pause_sent", **fields)
        elif self.registry.functions.status().call(block_identifier=number) in (2, 3):
            self.log("pause_lost_race", paused_by=self.registry.functions.pausedBy().call(block_identifier=number), **fields)
        else:
            self.log("pause_reverted", **fields)
            del response["signed"]
            self._save_state()
            return False
        return self._resolve(response, number, _hex(block["hash"]))

    def maybe_heartbeat(self, caught_up: bool):
        if time.time() - self.last_hb_wall < self.heartbeat_every:
            return
        if not caught_up:
            self.log("heartbeat_withheld", reason="not caught up", last_processed=self.state["last_processed"])
            return
        cp = self.state["last_processed"]
        head = self.w3.eth.block_number
        if (cp != head - 1 or _hex(self.w3.eth.get_block(cp)["hash"]) != self.state["hashes"][str(cp)]
                or head - cp >= self.max_lag):  # would be too old by inclusion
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
