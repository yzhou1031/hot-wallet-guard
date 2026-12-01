#!/usr/bin/env bash
# Creates .env.demo with fresh THROWAWAY keys for the demo roles (cold owners, hot signer, watchers, guardians).
# These are test-only keys. Never reuse them, never put real funds on them. Prints addresses only.
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.foundry/bin:$PATH"
command -v forge >/dev/null 2>&1 || { echo "forge not found. On Windows, run with Git Bash, not WSL:" >&2;
  echo '  & "C:/Program Files/Git/bin/bash.exe" '"$0" >&2; exit 1; }
if [ -f .env.demo ]; then echo ".env.demo already exists; delete it first to regenerate." >&2; exit 1; fi
umask 077
roles=(OWNER1 OWNER2 OWNER3 HOT WATCHER1 WATCHER2 WATCHER3 GUARDIAN1 GUARDIAN2)
{
  echo "# Throwaway demo keys generated $(date -u +%Y-%m-%dT%H:%M:%SZ). Test only."
  for r in "${roles[@]}"; do
    pk=$(cast wallet new --json | sed -n 's/.*"private_key": *"\(0x[0-9a-fA-F]*\)".*/\1/p' | head -1)
    [ -n "$pk" ] || { echo "cast wallet new failed" >&2; exit 1; }
    echo "${r}_PK=$pk"
  done
} > .env.demo
for r in "${roles[@]}"; do
  pk=$(grep "^${r}_PK=" .env.demo | cut -d= -f2)
  printf '%-10s %s\n' "$r" "$(cast wallet address --private-key "$pk")"
done
