from watchtower.detector import Outflow, RollingDetector

E = 10**18


def out(amount, ts, block, idx=0, h=None, asset="ETH"):
    return Outflow(asset, amount, block, h or f"0x{block:064x}", idx, ts, f"0xtx{block}{idx}", "0xdead")


def test_fires_once_when_window_total_reaches_threshold():
    d = RollingDetector(60, {"ETH": 6 * E // 1000})
    assert d.add(out(2 * E // 1000, 100, 1, 0)) is None
    assert d.add(out(2 * E // 1000, 100, 1, 1)) is None
    t = d.add(out(2 * E // 1000, 100, 1, 2))
    assert t and t.window_total == 6 * E // 1000
    # More outflows in the same burst don't re-fire.
    assert d.add(out(2 * E // 1000, 100, 1, 3)) is None


def test_duplicate_logs_counted_once():
    d = RollingDetector(60, {"ETH": 3})
    o = out(2, 100, 1, 0)
    assert d.add(o) is None
    assert d.add(o) is None  # same (block hash, log index), e.g. re-read after reconnect
    assert d.window_total("ETH") == 2


def test_window_is_rolling_chain_time():
    d = RollingDetector(60, {"ETH": 5})
    assert d.add(out(3, 100, 1)) is None
    # 60 s later the first outflow has left (t - 60, t]
    assert d.add(out(3, 160, 6)) is None
    assert d.window_total("ETH") == 3
    assert d.add(out(2, 170, 7)) is not None


def test_assets_are_separate():
    d = RollingDetector(60, {"ETH": 5, "0xtok": 5})
    assert d.add(out(4, 100, 1, 0, asset="ETH")) is None
    assert d.add(out(4, 100, 1, 1, asset="0xtok")) is None


def test_reorg_forgets_orphaned_outflows():
    d = RollingDetector(60, {"ETH": 10})
    d.add(out(3, 100, 1, 0))
    d.add(out(3, 112, 2, 0))
    assert d.forget_blocks_after(1) == 1
    assert d.window_total("ETH") == 3
    # The replacement block's log is new and can be counted.
    assert d.add(out(3, 112, 2, 0, h="0xnew")) is None
    assert d.window_total("ETH") == 6


def test_refires_after_window_passes():
    d = RollingDetector(60, {"ETH": 4})
    assert d.add(out(4, 100, 1)) is not None
    assert d.add(out(4, 200, 9)) is not None
