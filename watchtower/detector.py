"""Pure detection logic (no network), so it can be unit-tested offline.

A watchtower sees outflows from the Safe as (asset, amount, block timestamp, unique id) records.
The id is (block hash, log index), so the same log seen twice, or again after a reconnect backfill, is
counted once. The demo rule (F8) fires when gross outflow of one asset inside a rolling window of
chain time reaches a threshold set below the on-chain cap.
"""

from __future__ import annotations

from collections import deque
from dataclasses import asdict, dataclass, field


@dataclass(frozen=True)
class Outflow:
    asset: str  # "ETH" or token address (lowercase)
    amount: int  # native units
    block_number: int
    block_hash: str
    log_index: int
    timestamp: int  # block timestamp (chain time)
    tx_hash: str
    recipient: str

    @property
    def uid(self) -> tuple[str, int]:
        return (self.block_hash, self.log_index)


@dataclass
class Trigger:
    asset: str
    window_total: int
    threshold: int
    first_ts: int  # earliest outflow counted in the window
    first_block: int
    last: Outflow  # the outflow that crossed the threshold


@dataclass
class RollingDetector:
    window_s: int
    thresholds: dict[str, int]  # asset -> threshold (native units)
    _seen: set = field(default_factory=set)
    _events: dict = field(default_factory=dict)  # asset -> deque[Outflow]
    _fired: dict = field(default_factory=dict)  # asset -> (trigger block, cooldown expiration)

    def add(self, o: Outflow) -> Trigger | None:
        """Record an outflow. Returns a Trigger the first time the window total reaches the threshold."""
        if o.uid in self._seen:
            return None
        self._seen.add(o.uid)
        q = self._events.setdefault(o.asset, deque())
        q.append(o)
        # Keep chain-time order even if logs arrive slightly out of order across ranges.
        if len(q) > 1 and q[-2].timestamp > o.timestamp:
            q = deque(sorted(q, key=lambda e: (e.timestamp, e.block_number, e.log_index)))
            self._events[o.asset] = q
        now = max(e.timestamp for e in q)
        while q and q[0].timestamp <= now - self.window_s:
            q.popleft()
        total = sum(e.amount for e in q)
        threshold = self.thresholds.get(o.asset)
        if threshold is None or total < threshold:
            return None
        if now < self._fired.get(o.asset, (0, 0))[1]:
            return None  # already fired for this burst
        self._fired[o.asset] = (o.block_number, now + self.window_s)
        return Trigger(o.asset, total, threshold, q[0].timestamp, q[0].block_number, o)

    def forget_blocks_after(self, block_number: int) -> int:
        """Reorg handling: drop outflows from blocks above `block_number`. Returns how many were dropped."""
        dropped = 0
        for asset, q in self._events.items():
            keep = deque(e for e in q if e.block_number <= block_number)
            for e in q:
                if e.block_number > block_number:
                    self._seen.discard(e.uid)
                    dropped += 1
            self._events[asset] = keep
        self._fired = {asset: fire for asset, fire in self._fired.items() if fire[0] <= block_number}
        return dropped

    def snapshot(self, timestamp: int) -> dict:
        """Store only events and cooldowns that can affect a later block."""
        return {"events": [asdict(o) for q in self._events.values() for o in q
                           if o.timestamp > timestamp - self.window_s],
                "fired": {asset: list(fire) for asset, fire in self._fired.items() if fire[1] > timestamp}}

    def restore(self, snapshot: dict):
        self._seen.clear()
        self._events.clear()
        for record in snapshot["events"]:
            o = Outflow(**record)
            self._events.setdefault(o.asset, deque()).append(o)
            self._seen.add(o.uid)
        self._fired = {asset: (block, until) for asset, (block, until) in snapshot["fired"].items()}

    def window_total(self, asset: str) -> int:
        return sum(e.amount for e in self._events.get(asset, ()))
