"""Run one watchtower:  python -m watchtower --id 1

Keys come from .env.demo (WATCHER<N>_PK). The RPC is WATCHER<N>_RPC_URL if set, else SEPOLIA_RPC_URL from .env.
Give each watcher a different provider so one outage can't silence all three.
"""

import argparse
import json
import os
from pathlib import Path

from .bot import Watchtower

REPO = Path(__file__).resolve().parent.parent


def load_env(path: Path) -> dict:
    out = {}
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                out[k.strip()] = v.split("#", 1)[0].strip()
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--id", type=int, required=True, choices=[1, 2, 3])
    p.add_argument("--rpc", help="override RPC URL")
    p.add_argument("--deployment", default=str(REPO / "deployments" / "11155111.json"))
    p.add_argument("--eth-threshold", type=float, default=0.006, help="ETH per window that triggers a pause")
    p.add_argument("--token-threshold", type=float, default=6000, help="hwgUSD per window that triggers a pause")
    p.add_argument("--window", type=int, default=60)
    p.add_argument("--heartbeat-every", type=int, default=20)
    p.add_argument("--start-block", type=int)
    p.add_argument("--dry-run", action="store_true", help="detect and log, never send transactions")
    a = p.parse_args()

    dotenv = {k: v for k, v in load_env(REPO / ".env").items() if k == "SEPOLIA_RPC_URL"}  # never the deployer key
    env = {**dotenv, **load_env(REPO / ".env.demo"), **os.environ}
    rpc = a.rpc or env.get(f"WATCHER{a.id}_RPC_URL") or env.get("SEPOLIA_RPC_URL")
    if not rpc:
        raise SystemExit("no RPC URL: set WATCHER<N>_RPC_URL or SEPOLIA_RPC_URL")
    key = env.get(f"WATCHER{a.id}_PK")
    if not key:
        raise SystemExit(f"WATCHER{a.id}_PK missing from .env.demo")
    deployment = json.loads(Path(a.deployment).read_text())

    Watchtower(
        a.id, rpc, key, deployment,
        eth_threshold=int(a.eth_threshold * 10**18), token_threshold=int(a.token_threshold * 10**18),
        window_s=a.window, heartbeat_every=a.heartbeat_every, dry_run=a.dry_run, start_block=a.start_block,
    ).run()


if __name__ == "__main__":
    main()
