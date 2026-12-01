#!/usr/bin/env bash
# Start / stop / inspect the three watchtowers as separate background processes.
#   script/watchtowers.sh start [--dry-run]   start watchers 1-3 (each with its own key, RPC, state, log)
#   script/watchtowers.sh stop                stop them
#   script/watchtowers.sh status              process state + on-chain registry state
#   script/watchtowers.sh logs [N]            follow watcher N's log (default: all, last 20 lines)
# RPC per watcher: WATCHER<N>_RPC_URL from .env/.env.demo if set; defaults are three different providers:
#   1 = $SEPOLIA_RPC_URL (yours), 2 = publicnode, 3 = Tenderly public gateway.
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
PY=watchtower/.venv/Scripts/python.exe
[ -x "$PY" ] || PY=watchtower/.venv/bin/python
RUN=watchtower/run
mkdir -p "$RUN" watchtower/logs
# Only the RPC URL is read from .env: the deployer key never enters the watchers' environment.
[ -f .env ] && SEPOLIA_RPC_URL=$(grep -E '^SEPOLIA_RPC_URL=' .env | head -1 | cut -d= -f2- | sed 's/[[:space:]]*#.*//')
set -a; source .env.demo; set +a
: "${WATCHER1_RPC_URL:=${SEPOLIA_RPC_URL:-https://ethereum-sepolia-rpc.publicnode.com}}"
: "${WATCHER2_RPC_URL:=https://ethereum-sepolia-rpc.publicnode.com}"
: "${WATCHER3_RPC_URL:=https://gateway.tenderly.co/public/sepolia}"
export WATCHER1_RPC_URL WATCHER2_RPC_URL WATCHER3_RPC_URL

alive() { [ -f "$RUN/w$1.pid" ] && kill -0 "$(cat "$RUN/w$1.pid")" 2>/dev/null; }

case "${1:-status}" in
  start)
    shift
    for n in 1 2 3; do
      if alive $n; then echo "watcher $n already running (pid $(cat "$RUN/w$n.pid"))"; continue; fi
      nohup "$PY" -u -m watchtower --id $n "$@" >> "watchtower/logs/watcher$n.out" 2>&1 &
      echo $! > "$RUN/w$n.pid"
      host=$(eval echo "\$WATCHER${n}_RPC_URL" | sed -E 's#(https?://[^/]+).*#\1#')
      echo "watcher $n started (pid $!, rpc $host)"
    done ;;
  stop)
    for n in 1 2 3; do
      if alive $n; then kill "$(cat "$RUN/w$n.pid")" && echo "watcher $n stopped"; else echo "watcher $n not running"; fi
      rm -f "$RUN/w$n.pid"
    done ;;
  status)
    for n in 1 2 3; do alive $n && echo "watcher $n: running (pid $(cat "$RUN/w$n.pid"))" || echo "watcher $n: stopped"; done
    R=https://ethereum-sepolia-rpc.publicnode.com
    REG=$(python -c "import json;print(json.load(open('deployments/11155111.json'))['registry'])")
    names=(Available MonitoringLocked TemporarilyPaused IncidentPaused)
    s=$(cast call "$REG" 'status()(uint8)' --rpc-url $R); echo "registry status: $s (${names[$s]})"
    now=$(cast block latest -f timestamp --rpc-url $R)
    for n in 1 2 3; do
      pk=$(eval echo "\$WATCHER${n}_PK"); a=$(cast wallet address --private-key "$pk")
      w=$(cast call "$REG" 'watchers(address)(bool,bool,uint64,uint64,uint64)' "$a" --rpc-url $R | cut -d' ' -f1 | tr '
' ' ')
      set -- $w
      echo "  watcher $n $a armed=$2 last heartbeat $(( now - $3 ))s ago, checkpoint block $4"
    done ;;
  logs)
    if [ -n "${2:-}" ]; then tail -n 20 -f "watchtower/logs/watcher$2.out"; else tail -n 20 watchtower/logs/watcher*.out; fi ;;
  *) echo "usage: $0 start [--dry-run] | stop | status | logs [N]"; exit 1 ;;
esac
