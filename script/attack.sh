#!/usr/bin/env bash
# Scene 2 demo: the attacker holds the hot key and drains in a same-block burst while the watchtowers run.
# Expected: the burst succeeds (it stays under the cap), the watchtowers see it in the EIP-7708 logs,
# one of them pauses, and the attacker's follow-up payout reverts with NotOperational(TemporarilyPaused).
# Usage: script/attack.sh [count=4] [amount_wei=2000000000000000] [rpc]
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
N=${1:-4}; AMT=${2:-2000000000000000}; R=${3:-https://ethereum-sepolia-rpc.publicnode.com}
set -a; source .env.demo; set +a
get() { python -c "import json;print(json.load(open('deployments/11155111.json'))['$1'])"; }
REG=$(get registry); MOD=$(get payoutModule); SAFE=$(get safe)
ETH=0x0000000000000000000000000000000000000000; TO=0x000000000000000000000000000000000000dEaD
HOT=$(cast wallet address --private-key "$HOT_PK")
names=(Available MonitoringLocked TemporarilyPaused IncidentPaused)
st() { cast call "$REG" 'status()(uint8)' --rpc-url "$R"; }

echo "registry status: ${names[$(st)]};  safe balance $(cast balance "$SAFE" --ether --rpc-url "$R") ETH"
nonce=$(cast nonce "$HOT" --block pending --rpc-url "$R")
echo "ATTACK: $N payouts of $AMT wei with consecutive nonces"
hashes=()
for ((k=0; k<N; k++)); do
  hashes+=("$(cast send "$MOD" 'payout(address,address,uint256)' "$ETH" "$TO" "$AMT" --private-key "$HOT_PK" \
      --rpc-url "$R" --nonce $((nonce+k)) --gas-limit 1500000 --async 2>/dev/null)")
done
t_sent=$(date +%s)
for h in "${hashes[@]}"; do
  set -- $(cast receipt "$h" --json --rpc-url "$R" | python -c 'import json,sys;r=json.load(sys.stdin);print(int(r["status"],16),int(r["blockNumber"],16))')
  echo "  block $2 status $1 $h"; BURST_BLOCK=$2
done
burst_ts=$(cast block "$BURST_BLOCK" -f timestamp --rpc-url "$R")

echo "waiting for a watchtower to pause (max 120 s)..."
for i in $(seq 1 60); do s=$(st); [ "$s" = "2" ] || [ "$s" = "3" ] && break; sleep 2; done
s=$(st); echo "registry status: ${names[$s]}"
if [ "$s" = "2" ] || [ "$s" = "3" ]; then
  by=$(cast call "$REG" 'pausedBy()(address)' --rpc-url "$R")
  until_ts=$(cast call "$REG" 'pausedUntil()(uint64)' --rpc-url "$R" | cut -d' ' -f1)
  echo "  paused by $by until $until_ts ($(( until_ts - burst_ts ))s after the burst block)"
fi
echo "FOLLOW-UP: attacker tries another payout"
out=$(cast call "$MOD" 'payout(address,address,uint256)' "$ETH" "$TO" "$AMT" --from "$HOT" --rpc-url "$R" 2>&1 | tail -1)
case "$out" in
  *"$(cast sig 'NotOperational(uint8)')"*) echo "  reverts: NotOperational(${names[$s]})" ;;
  *) echo "  result: $out" ;;
esac
echo "safe balance: $(cast balance "$SAFE" --ether --rpc-url "$R") ETH"
echo "--- watchtower logs for this burst ---"
grep -h "\"$BURST_BLOCK\|trigger_block\": $BURST_BLOCK\|pause_" watchtower/logs/watcher*.jsonl | grep -E '"type": "(detect|pause_sent|pause_not_needed|skip|pause_not_possible)"' | tail -12
