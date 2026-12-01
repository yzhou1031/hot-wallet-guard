"""Offline watchtower regressions. A controllable RPC serves blocks, logs and receipts."""
import json
from types import SimpleNamespace

import pytest
from web3 import Web3
from web3.exceptions import TransactionNotFound

from watchtower.bot import SYSTEM_ADDRESS, TRANSFER_TOPIC, Watchtower
from watchtower.detector import Outflow, RollingDetector


def bh(number, branch=0):
    return (number + branch * 10000).to_bytes(32, "big")


def blocks(end, fork_at=None):
    def digest(n):
        return bh(n, int(fork_at is not None and n >= fork_at))
    return {n: {"number": n, "hash": digest(n), "parentHash": digest(max(0, n - 1)),
                "timestamp": 100 + n * 12, "baseFeePerGas": 1} for n in range(end + 1)}


def event(chain, number, amount):
    return {"address": SYSTEM_ADDRESS, "blockNumber": number, "logIndex": 0,
            "blockHash": chain[number]["hash"], "transactionHash": bh(number + 500),
            "data": bh(amount), "topics": [bytes.fromhex(TRANSFER_TOPIC[2:]), bh(123), bh(456)]}


class View:
    def __init__(self, fn):
        self.fn = fn

    def call(self, *args, **kwargs):
        return self.fn()

    def build_transaction(self, args):
        return dict(args)


class Chain:
    def __init__(self, end=12):
        self.blocks = blocks(end)
        self.block_number = 2
        self.events = []
        self.status = 0
        self.nonce = 0
        self.sent = []
        self.pool = {}
        self.receipts = {}
        self.max_priority_fee = 1
        self.chain_id = 31337
        self.broadcast_timeout = False
        self.preflight_error = False

    def get_block(self, number):
        return self.blocks[number]

    def get_logs(self, flt):
        for n, block in self.blocks.items():
            if flt["blockHash"] == Web3.to_hex(block["hash"]):
                return [e for e in self.events if e["address"].lower() == flt["address"].lower()
                        and e["blockNumber"] == n]
        raise ValueError("unknown block hash")

    def pause(self):
        if self.preflight_error:
            raise TimeoutError("pause simulation unavailable")

    def send_raw_transaction(self, raw):
        tx_hash = Web3.keccak(raw)
        self.sent.append(raw)
        self.pool[tx_hash.hex()] = {"hash": tx_hash}
        self.nonce = int.from_bytes(raw, "big") + 1
        if self.broadcast_timeout:
            raise TimeoutError("accepted; connection closed")
        return tx_hash

    def get_transaction_receipt(self, tx_hash):
        try:
            return self.receipts[Web3.to_hex(hexstr=tx_hash).removeprefix("0x")]
        except KeyError:
            raise TransactionNotFound("transaction absent")

    def get_transaction(self, tx_hash):
        try:
            return self.pool[Web3.to_hex(hexstr=tx_hash).removeprefix("0x")]
        except KeyError:
            raise TransactionNotFound("transaction absent")

    def mine(self, block, status=1):
        tx_hash = Web3.keccak(self.sent[-1])
        self.receipts[tx_hash.hex()] = {"transactionHash": tx_hash, "blockNumber": block,
                                        "blockHash": self.blocks[block]["hash"], "status": status, "gasUsed": 42000}
        self.status = 2 if status else 0

    def wait_for_transaction_receipt(self, tx_hash, **kwargs):
        self.mine(self.block_number)
        return self.get_transaction_receipt(Web3.to_hex(tx_hash))

    def get_transaction_count(self, *args):
        return self.nonce

    def estimate_gas(self, tx):
        return 42000


def watcher(tmp_path, chain, dry=True):
    w = Watchtower.__new__(Watchtower)
    w.id = 1
    w.d = {"startBlock": 1}
    w.w3 = SimpleNamespace(eth=chain)
    w.safe = Web3.to_checksum_address("0x" + bh(123).hex()[-40:])
    w.safe_topic = "0x" + bh(123).hex()
    w.token = Web3.to_checksum_address("0x" + bh(456).hex()[-40:])
    w.module = Web3.to_checksum_address("0x" + bh(789).hex()[-40:])
    w.registry = SimpleNamespace(address=w.module, functions=SimpleNamespace(
        status=lambda: View(lambda: chain.status), watchers=lambda a: View(lambda: [True, True, 0, 0, 0]),
        pause=lambda: View(chain.pause), pausedBy=lambda: View(lambda: w.safe),
        heartbeat=lambda *args: View(lambda: None)))

    def sign(tx):
        raw = bh(tx["nonce"])
        return SimpleNamespace(raw_transaction=raw, hash=Web3.keccak(raw))

    w.acct = SimpleNamespace(address=w.safe, sign_transaction=sign)
    w.detector = RollingDetector(60, {"ETH": 5, w.token.lower(): 100})
    w.state_path = tmp_path / "state.json"
    w.log_path = tmp_path / "logs.jsonl"
    w.max_range = 200
    w.max_lag = 20
    w.heartbeat_every = 0
    w.last_hb_wall = 0
    w.dry_run = dry
    w._next_nonce = 0
    w._block_cache = {}
    w.pause_stagger_s = 0
    w.state = w._load_state(0)
    return w


def records(w, kind):
    if not w.log_path.exists():
        return []
    return [r for r in map(json.loads, w.log_path.read_text().splitlines()) if r["type"] == kind]


def catch_up(w):
    for _ in range(12):
        if w.process():
            return
    pytest.fail("did not catch up")


@pytest.mark.parametrize("restart_count", [0, 2])
def test_active_window_crosses_exactly_once(tmp_path, restart_count):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 3), event(chain.blocks, 2, 3)]
    w = watcher(tmp_path, chain)
    catch_up(w)
    for _ in range(restart_count):
        w = watcher(tmp_path, chain)
        catch_up(w)
    chain.block_number = 3
    catch_up(w)
    catch_up(watcher(tmp_path, chain))
    assert [r["window_total"] for r in records(w, "detect")] == [6]


def test_legacy_checkpoint_rebuilds_active_window(tmp_path):
    chain = Chain()
    chain.block_number = 3
    chain.events = [event(chain.blocks, 1, 3), event(chain.blocks, 2, 3)]
    (tmp_path / "state.json").write_text(json.dumps({"last_processed": 1, "hashes": {"1": Web3.to_hex(bh(1))}}))
    w = watcher(tmp_path, chain)
    catch_up(w)
    assert [r["window_total"] for r in records(w, "detect")] == [6]


@pytest.mark.parametrize("restart", [False, True])
def test_transient_pause_failure_retried_without_new_blocks(tmp_path, restart):
    chain = Chain()
    chain.preflight_error = True
    chain.events = [event(chain.blocks, 1, 6)]
    w = watcher(tmp_path, chain, dry=False)
    with pytest.raises(TimeoutError):
        w.process()
    chain.preflight_error = False
    catch_up(watcher(tmp_path, chain, dry=False) if restart else w)
    assert len(chain.sent) == 1
    assert len(records(w, "pause_sent")) == 1


def test_ambiguous_broadcast_reconciles_hash_across_restart(tmp_path):
    chain = Chain()
    chain.broadcast_timeout = True
    chain.events = [event(chain.blocks, 1, 6)]
    w = watcher(tmp_path, chain, dry=False)
    with pytest.raises(TimeoutError):
        w.process()
    chain.broadcast_timeout = False
    w = watcher(tmp_path, chain, dry=False)
    w.maybe_heartbeat(w.process())
    assert len(chain.sent) == 1
    assert records(w, "heartbeat_withheld")
    chain.mine(2)
    catch_up(w)
    assert len(chain.sent) == 1
    assert len(records(w, "pause_sent")) == 1


def test_competing_pause_resolves_response(tmp_path):
    chain = Chain()
    chain.status = 2
    chain.events = [event(chain.blocks, 1, 6)]
    w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    assert chain.sent == []
    assert len(records(w, "pause_not_needed")) == 1


def test_sparse_checkpoint_reorg_replays_all_replacements(tmp_path):
    chain = Chain()
    chain.block_number = 6
    chain.events = [event(chain.blocks, 4, 3)]
    w = watcher(tmp_path, chain)
    catch_up(w)
    chain.blocks = blocks(12, fork_at=2)
    chain.events = [event(chain.blocks, 3, 6)]
    chain.block_number = 7
    catch_up(w)
    assert [r["trigger_block"] for r in records(w, "detect")] == [3]


def test_orphan_trigger_cooldown_is_removed():
    d = RollingDetector(60, {"ETH": 5})
    def out(n, label):
        return Outflow("ETH", 3, n, label, 0, 100 + n * 12, "tx", "to")
    assert d.add(out(1, "old1")) is None
    assert d.add(out(2, "old2"))
    assert d.forget_blocks_after(1) == 1
    assert d.add(out(2, "new2"))


def test_deep_reorg_with_unchanged_head_withholds_heartbeat(tmp_path):
    chain = Chain(75)
    chain.block_number = 73
    w = watcher(tmp_path, chain)
    w.max_range = 1
    for _ in range(72):
        w.process()
    assert w.process()
    chain.blocks = blocks(75, fork_at=1)
    restarted = watcher(tmp_path, chain)
    for _ in range(2):
        restarted.maybe_heartbeat(restarted.process())
    assert len(records(w, "heartbeat_withheld")) == 2


def test_mixed_fork_logs_do_not_trigger_or_advance(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 6), event(blocks(2, fork_at=1), 1, 7)]
    w = watcher(tmp_path, chain, dry=False)
    with pytest.raises(ValueError):
        w.process()
    assert chain.sent == []
    assert w.state["last_processed"] == 0
    assert w.detector.window_total("ETH") == 0


def test_latency_uses_first_outflow_and_distinguishes_crossing_block(tmp_path):
    chain = Chain()
    chain.block_number = 4
    chain.events = [event(chain.blocks, 1, 3), event(chain.blocks, 3, 3)]
    w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    [detect] = records(w, "detect")
    [pause] = records(w, "pause_sent")
    assert (detect["first_block"], detect["trigger_block"]) == (1, 3)
    assert detect["detect_after_s"] == pytest.approx(detect["t"] - 112, abs=1)
    assert (pause["inclusion_after_s"], pause["blocks_after_first"], pause["blocks_after_trigger"]) == (36, 3, 1)


def test_replay_from_sparse_ancestor_preserves_canonical_response(tmp_path):
    chain = Chain()
    chain.block_number = 6
    chain.events = [event(chain.blocks, 2, 6)]
    w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    chain.blocks = blocks(12, fork_at=4)
    chain.status = 0
    chain.pool.clear()
    chain.receipts.clear()
    chain.events = [event(chain.blocks, 2, 6)]
    chain.block_number = 7
    catch_up(watcher(tmp_path, chain, dry=False))
    assert len(records(w, "detect")) == 1
    assert chain.sent == [bh(0), bh(0)]
    catch_up(watcher(tmp_path, chain, dry=False))
    assert chain.sent == [bh(0), bh(0)]


def test_reorged_receipt_must_match_canonical_header_before_heartbeat(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 6)]
    w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    chain.blocks = blocks(12, fork_at=2)
    restarted = watcher(tmp_path, chain, dry=False)
    restarted.maybe_heartbeat(restarted.process())
    assert records(w, "heartbeat_withheld")
    assert chain.sent == [bh(0)]
    chain.mine(2)
    catch_up(restarted)
    assert chain.sent == [bh(0)]


def test_dropped_broadcast_replays_only_the_original_signed_bytes(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 6)]
    chain.broadcast_timeout = True
    w = watcher(tmp_path, chain, dry=False)
    with pytest.raises(TimeoutError):
        w.process()
    chain.pool.clear()
    chain.broadcast_timeout = False
    catch_up(watcher(tmp_path, chain, dry=False))
    assert chain.sent == [bh(0), bh(0)]
    assert len(records(w, "pause_sent")) == 1


def test_damaged_window_cannot_be_loaded_as_healthy(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 3)]
    w = watcher(tmp_path, chain)
    catch_up(w)
    state = json.loads(w.state_path.read_text())
    state["windows"]["1"]["events"].clear()
    w.state_path.write_text(json.dumps(state))
    with pytest.raises(ValueError):
        watcher(tmp_path, chain)


def test_legacy_replay_preserves_cooldown_across_checkpoint(tmp_path):
    chain = Chain()
    chain.block_number = 10
    chain.events = [event(chain.blocks, n, 3) for n in (3, 4, 6, 9)]
    (tmp_path / "state.json").write_text(json.dumps({"last_processed": 8, "hashes": {"8": Web3.to_hex(bh(8))}}))
    w = watcher(tmp_path, chain)
    catch_up(w)
    assert [r["trigger_block"] for r in records(w, "detect")] == [4, 9]


def test_log_backend_on_other_fork_cannot_report_empty_canonical_block(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 6)]
    current = chain.get_logs
    def stale_logs(flt):
        if "blockHash" in flt:
            raise ValueError("block hash unknown to log backend")
        return []  # the stale fork has no transfers at this height
    chain.get_logs = stale_logs
    w = watcher(tmp_path, chain)
    with pytest.raises(ValueError, match="block hash unknown"):
        w.process()
    assert w.state["last_processed"] == 0
    chain.get_logs = current
    catch_up(w)
    assert [r["trigger_block"] for r in records(w, "detect")] == [1]


@pytest.mark.parametrize("expired_block,restart", [(1, False), (2, True)])
def test_expired_legacy_trigger_only_rebuilds_history(tmp_path, expired_block, restart):
    chain = Chain()
    chain.block_number = 12
    chain.events = [event(chain.blocks, n, amount) for n, amount in [(expired_block, 6), (5, 1), (9, 1)]]
    (tmp_path / "state.json").write_text(json.dumps({"last_processed": 11, "hashes": {"11": Web3.to_hex(bh(11))}}))
    w = watcher(tmp_path, chain, dry=False)
    if restart:
        w.max_range = 1
        assert not w.process()
        assert w.state["last_processed"] == 1
        w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    assert chain.sent == []
    snapshot = w.state["windows"]["11"]
    assert [e["block_number"] for e in snapshot["events"]] == [9]


def test_recent_legacy_incident_still_gets_response(tmp_path):
    chain = Chain()
    chain.block_number = 12
    chain.events = [event(chain.blocks, 9, 6)]
    (tmp_path / "state.json").write_text(json.dumps({"last_processed": 11, "hashes": {"11": Web3.to_hex(bh(11))}}))
    w = watcher(tmp_path, chain, dry=False)
    catch_up(w)
    assert [r["trigger_block"] for r in records(w, "pause_sent")] == [9]


def test_persisted_pending_pause_survives_expired_window(tmp_path):
    chain = Chain()
    chain.events = [event(chain.blocks, 1, 6)]
    chain.preflight_error = True
    w = watcher(tmp_path, chain, dry=False)
    with pytest.raises(TimeoutError):
        w.process()
    chain.block_number = 12
    chain.preflight_error = False
    catch_up(watcher(tmp_path, chain, dry=False))
    assert [r["trigger_block"] for r in records(w, "pause_sent")] == [1]
