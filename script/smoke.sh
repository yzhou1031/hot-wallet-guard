#!/usr/bin/env bash
# Post-deploy smoke test on a live chain or a fork:
#   1. payouts start locked (no fresh watchers)
#   2. two watchers heartbeat -> Available
#   3. the hot signer pays 0.002 ETH at a time until the 0.01 ETH rolling cap rejects one
# Heartbeats are refreshed whenever monitoring goes stale (60 s lifetime vs 12 s blocks).
# Usage: script/smoke.sh <rpc-url> [deployment.json] [burst]   (burst = run only step 4)
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
command -v forge >/dev/null 2>&1 || { echo "forge not found. On Windows, run with Git Bash, not WSL:" >&2;
  echo '  & "C:/Program Files/Git/bin/bash.exe" '"$0" >&2; exit 1; }
R=${1:?rpc url}
set -a; source .env.demo; set +a
CHAIN=$(cast chain-id --rpc-url "$R")
J=${2:-deployments/$CHAIN.json}
get() { python -c "import json;print(json.load(open('$J'))['$1'])"; }
REG=$(get registry); MOD=$(get payoutModule); SAFE=$(get safe)
ETH=0x0000000000000000000000000000000000000000
TO=0x000000000000000000000000000000000000dEaD
AMT=2000000000000000
HOT=$(cast wallet address --private-key "$HOT_PK")
mine() { cast rpc anvil_mine "$1" --rpc-url "$R" >/dev/null 2>&1 || true; }  # no-op on a live chain
status() { cast call "$REG" 'status()(uint8)' --rpc-url "$R"; }
names=(Available MonitoringLocked TemporarilyPaused IncidentPaused)

heartbeat() {  # $1 = watcher key
  local n h
  n=$(( $(cast block-number --rpc-url "$R") - 1 ))
  h=$(cast block "$n" -f hash --rpc-url "$R")
  cast send "$REG" 'heartbeat(uint64,bytes32)' "$n" "$h" --private-key "$1" --rpc-url "$R" >/dev/null 2>&1
}
refresh() {
  mine 1; heartbeat "$WATCHER1_PK" && echo "  watcher1 heartbeat ok" || echo "  watcher1 heartbeat FAILED"
  mine 1; heartbeat "$WATCHER2_PK" && echo "  watcher2 heartbeat ok" || echo "  watcher2 heartbeat FAILED"
}
why() {  # decode why a payout would revert right now
  local out
  out=$(cast call "$MOD" 'payout(address,address,uint256)' "$ETH" "$TO" "$AMT" --from "$HOT" --rpc-url "$R" 2>&1)
  case "$out" in
    *$(cast sig 'CapExceeded()')*) echo "CapExceeded" ;;
    *$(cast sig 'TooManyPayouts()')*) echo "TooManyPayouts" ;;
    *$(cast sig 'NotOperational(uint8)')*) echo "NotOperational" ;;
    *) echo "other: $(echo "$out" | tail -1)" ;;
  esac
}

if [ "${3:-}" != "burst" ]; then
s=$(status); echo "1. status before heartbeats: $s (${names[$s]})"
echo "2. heartbeats:"; refresh
s=$(status); echo "   status after heartbeats: $s (${names[$s]})"

echo "3. payouts of 0.002 ETH (cap 0.01 ETH per 60 s):"
paid=0
for i in 1 2 3 4 5 6 7; do
  [ "$(status)" = "0" ] || { echo "  monitoring went stale, refreshing"; refresh; }
  reason=$(why)
  if [ "$reason" != "other: 0x" ] && [ "${reason#other}" = "$reason" ]; then
    echo "  payout $i: REJECTED before sending -> $reason (after $paid successful payouts)"
    [ "$reason" = "CapExceeded" ] && break || continue
  fi
  if tx=$(cast send "$MOD" 'payout(address,address,uint256)' "$ETH" "$TO" "$AMT" \
            --private-key "$HOT_PK" --rpc-url "$R" --json 2>/dev/null); then
    paid=$((paid+1))
    echo "  payout $i: sent  $(echo "$tx" | python -c 'import json,sys;print(json.load(sys.stdin)["transactionHash"])')"
  else
    echo "  payout $i: send failed -> $(why)"
  fi
done
echo "remaining budget (wei): $(cast call "$MOD" 'remaining(address)(uint256)' "$ETH" --rpc-url "$R")"

fi

echo "4. attacker burst: payouts with consecutive nonces so they land in one block"
refresh   # always: the burst must land while monitoring is fresh, so a revert can only be the cap
CAP=$(cast call "$MOD" 'assets(address)(bool,uint32,uint32,uint128,uint128)' "$ETH" --rpc-url "$R" | sed -n 4p | cut -d' ' -f1)
n=$(( CAP / AMT + 1 ))   # one more than a full window allows, whatever has aged out by inclusion
nonce=$(cast nonce "$HOT" --block pending --rpc-url "$R")
echo "  cap $CAP wei -> sending $n payouts of $AMT wei (nonces $nonce..$((nonce+n-1)))"
hashes=()
for ((k=0; k<n; k++)); do
  # Fixed gas limit: estimating against the pre-burst state would understate nothing, but must not fail.
  h=$(cast send "$MOD" 'payout(address,address,uint256)' "$ETH" "$TO" "$AMT" --private-key "$HOT_PK"         --rpc-url "$R" --nonce $((nonce+k)) --gas-limit 1500000 --async 2>/dev/null)
  hashes+=("$h")
done
ok=0; bad=0
for h in "${hashes[@]}"; do
  r=$(cast receipt "$h" --json --rpc-url "$R" 2>/dev/null)
  st=$(echo "$r" | python -c 'import json,sys;r=json.load(sys.stdin);print(int(r["status"],16), int(r["blockNumber"],16))')
  set -- $st
  if [ "$1" = "1" ]; then ok=$((ok+1)); echo "  block $2  success  $h"; else bad=$((bad+1)); echo "  block $2  REVERTED $h"; fi
done
echo "  burst result: $ok succeeded, $bad reverted; reason now: $(why)"
echo "remaining budget (wei): $(cast call "$MOD" 'remaining(address)(uint256)' "$ETH" --rpc-url "$R")"
echo "safe balance: $(cast balance "$SAFE" --ether --rpc-url "$R") ETH"
