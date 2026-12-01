#!/usr/bin/env bash
# Usage: script/deploy.sh             # simulate against $SEPOLIA_RPC_URL (no transactions sent)
#        script/deploy.sh --broadcast  # actually deploy
#        script/deploy.sh --resume     # continue a broadcast that stopped partway (e.g. RPC nonce lag)
# Needs .env (DEPLOYER_PRIVATE_KEY, SEPOLIA_RPC_URL) and .env.demo (from script/gen-demo-keys.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
command -v forge >/dev/null 2>&1 || { echo "forge not found. On Windows, run with Git Bash, not WSL:" >&2;
  echo '  & "C:/Program Files/Git/bin/bash.exe" '"$0" >&2; exit 1; }
[ -f .env ] || { echo "missing .env (see .env.example)" >&2; exit 1; }
[ -f .env.demo ] || { echo "missing .env.demo (run script/gen-demo-keys.sh)" >&2; exit 1; }
set -a; source .env; source .env.demo; set +a
EXTRA=()
for a in "$@"; do
  if [ "$a" = "--broadcast" ] || [ "$a" = "--resume" ]; then
    # Sepolia runs Glamsterdam gas rules (EIP-8037 state-creation repricing). Forge's local simulation uses
    # older rules and badly underestimates gas (a new-account transfer is ~207k gas now, not 21k), so ask
    # the node for each transaction's gas just before sending it, one transaction at a time. The 1.12
    # margin keeps the largest deploy (PayoutModule, ~14.2M) under the 16,777,216 per-tx cap (EIP-7825).
    EXTRA=(--skip-simulation --slow --gas-estimate-multiplier 112)
  fi
done
if [ ${#EXTRA[@]} -gt 0 ]; then
  # Broadcast/resume: the script's own address predictions go to a scratch file; the real record is
  # rebuilt from what forge actually sent (see script/record.py).
  CHAIN=$(cast chain-id --rpc-url "$SEPOLIA_RPC_URL")
  export DEPLOY_OUT="deployments/.predicted-$CHAIN.json"
  status=0
  forge script script/Deploy.s.sol:Deploy --rpc-url "$SEPOLIA_RPC_URL" "$@" "${EXTRA[@]}" || status=$?
  python script/record.py "$CHAIN" "$DEPLOY_OUT"
  exit $status
fi
forge script script/Deploy.s.sol:Deploy --rpc-url "$SEPOLIA_RPC_URL" "$@"
