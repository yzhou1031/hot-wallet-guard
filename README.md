# Hot Wallet Guard

Smart contracts that protect an exchange's Safe v1.5.0 hot wallet. If the payout signer is stolen, the attacker can
move at most a capped amount per rolling window. Any one watchtower can pause payouts, and payouts stop on their
own when fewer than two watchtowers are reporting.

## Contracts (`src/`)

| Contract | Role |
|---|---|
| `PayoutModule` | The only routine payout path. Per-asset rolling cap (exact, kept with a pruned history), a cap on payouts per window, a queue with a delay for large payouts, delay-exempt exchange wallets. |
| `WatchtowerRegistry` | Heartbeats with block-hash checkpoints, a 2-of-3 freshness lockout, one temporary pause per watcher, guardian escalation, owner pause. |
| `ActionTimelock` | Exact-action timelock for loosening changes, with a guardian veto during review. Each approval is consumed once. |
| `OwnerTxGuard` | Safe transaction guard. Tightening calls go through immediately. Loosening calls, Safe config changes and cold sweeps need a matured timelock approval. Everything else is rejected. |
| `PayoutModuleGuard` | Safe module guard. Only the payout module may execute, and only a native transfer or `transfer` on an enabled asset. |
| `Subscription` | The exchange pays ETH per vault per epoch. The platform cut is credited immediately. Guardians get a retainer. Operators are paid per counted heartbeat. All withdrawals are pull-based. |

## Tests

```bash
forge test
```

There are 67 tests against a real Safe v1.5.0 proxy with 2-of-3 cold owners:

- **Scene 1, compromised signer** (`PayoutModule.t.sol`): split drains, window boundaries, failed transfers, deposits, queue rechecks, operator revocation.
- **Scenes 2 and 3, pause and monitors offline** (`Registry.t.sol`): single-watcher pause, 2-of-3 lockout with no transaction needed, bounded interruption, incident recovery.
- **Scene 4, rule removal** (`Governance.t.sol`): hot-key bypass, single owner, direct quorum change, arbitrary payouts, delegatecall, early, replayed, swapped and vetoed timelock actions, cold sweep.
- **Value flow** (`Subscription.t.sol`).
- **N1 loss invariant** (`RollingCap.invariant.t.sol`): a fuzzed attacker never exceeds the cap or the payout count in any rolling window. A deliberately broken cap check is caught.

Scene 0 (the EIP-7708 receipt log on Sepolia) is in `scene0/`.

## Watchtowers (`watchtower/`)

A watchtower is a Python process with its own key, RPC provider and state. It:
- reads each new block's logs, with a parent-hash reorg check and backfill from its saved checkpoint on restart;
- detects ETH outflows from the Safe with **EIP-7708 system logs** (address `0xff…fe`, topic1 = Safe) and token outflows from `Transfer` logs. It does not use traces or app events;
- pauses when gross outflow inside 60 s reaches the threshold (default 0.006 ETH, 60% of the cap);
- heartbeats its processed checkpoint every 20 s, but only while it is caught up. If it falls behind, it stops vouching.

```bash
python -m venv watchtower/.venv && watchtower/.venv/Scripts/python -m pip install web3==7.16.0 pytest
bash script/watchtowers.sh start      # watchers 1-3: your RPC, publicnode, Tenderly
bash script/watchtowers.sh status     # processes + on-chain registry state
bash script/attack.sh                 # Scene 2: hot-key burst; a watcher pauses; the follow-up reverts
bash script/watchtowers.sh stop
```

Everything a watcher sees or does goes to `watchtower/logs/watcher<N>.jsonl`, which holds the latency measurements.
The detector has unit tests: `watchtower/.venv/Scripts/python -m pytest watchtower/tests`.

## Owner and guardian operations (`ops/`)

`python -m ops` sends owner-signed Safe transactions. It signs with the threshold of cold owner keys in `.env.demo`
and relays them from a funded account (`RELAYER_PK`, default Guardian 1). The relayer only pays gas and cannot change
what the owners signed. `.env`, which holds the deployer key, is never read.

```bash
P=watchtower/.venv/Scripts/python
$P -m ops status                  # registry state, watchers, pending timelock actions
$P -m ops rearm 1                 # protected: schedule -> 90 s review -> execute
$P -m ops rearm 1 --direct        # skip the timelock: the owner guard refuses (NotScheduled)
$P -m ops resume                  # protected: clear an incident pause
$P -m ops sweep eth 0.001         # protected: sweep to the registered cold wallet only
$P -m ops pause | revoke-operator | lower-cap eth 0.005 | cancel <opId>   # immediate (tightening)
$P -m ops escalate | veto <opId>  # guardian actions
```

Protected commands can be run again safely: if the action is already scheduled, the command waits for it to mature
and then executes it. `--schedule-only` stops after scheduling, which leaves a window for a guardian veto. Every call
is simulated first, and a revert is decoded by name instead of being sent. By default the script uses publicnode;
override with `--rpc` or `OPS_RPC_URL`. On an anvil fork it moves the clock forward instead of waiting.

## Status page (`web/`)

Live at **https://hot-wallet-guard.vercel.app**

A static, read-only page. The browser reads the contracts from public Sepolia RPCs (publicnode, then Tenderly) on
every block, so there is no backend and no key. Add `?rpc=<url>` to use another endpoint.

It shows:
- the payout state, with a distinct reason for each case: open, budget used up, monitoring lockout, watchtower pause and incident pause;
- each watchtower's heartbeat age, checkpoint and pause right;
- the rolling budget per asset, queued payouts and pending timelock actions;
- pauses, with response time from the first outflow of the burst;
- the outflows the watchtowers see through EIP-7708 logs.

```bash
python -m http.server 5178 --directory web     # local preview at http://localhost:5178
cd web && npx vercel deploy --prod --yes       # redeploy (static, no build step)
```

`web/deployment.json` is a copy of `deployments/11155111.json`. Copy it again after a redeploy.

## Deploy to Sepolia

The demo uses the canonical Safe v1.5.0 singleton and factory. The script checks their code hashes against
safe-deployments before using them.

1. **Your wallet.** Copy `.env.example` to `.env`. Set `DEPLOYER_PRIVATE_KEY` (a Sepolia wallet with about 0.15 ETH) and `SEPOLIA_RPC_URL`.
2. **Demo role keys.** Run `bash script/gen-demo-keys.sh`. It writes throwaway keys for the 3 cold owners, the hot signer, 3 watchers and 2 guardians to `.env.demo`, which is gitignored. Test only.
3. **Simulate.** Run `bash script/deploy.sh`. No transactions are sent.
4. **Deploy.** Run `bash script/deploy.sh --broadcast`. Addresses go to `deployments/11155111.json`, and transaction hashes go to `broadcast/`.
5. **Smoke test.** Run `bash script/smoke.sh "$SEPOLIA_RPC_URL"`. It sends two heartbeats, makes payouts until the cap, and shows the cap rejecting the next one.

The deploy sends this ETH:

| Recipient | ETH |
|---|---|
| The Safe | 0.05 |
| Hot signer | 0.01 (gas) |
| Each of the 3 watchers | 0.01 (gas) |
| Guardian 1 | 0.01 (gas) |
| Deploy gas | small |

Demo policy:

| Setting | Value |
|---|---|
| ETH cap | 0.01 ETH per 60 s |
| Large-payout threshold | 0.003 ETH |
| Payout delay | 45 s |
| Admin timelock | 90 s |
| Heartbeats | 2-of-3 fresh, 60 s lifetime |
| Temporary pause | 90 s |
| hwgUSD cap | 10,000 per 60 s |

Payouts stay locked until two watchers are sending heartbeats.

To rehearse on a local fork without spending anything:

```bash
anvil --fork-url <sepolia-rpc> --port 8546
DEPLOY_OUT=deployments/fork.json DEPLOYER_PRIVATE_KEY=<anvil key 0> bash -c 'set -a; source .env.demo; forge script script/Deploy.s.sol:Deploy --rpc-url http://127.0.0.1:8546 --broadcast'
bash script/smoke.sh http://127.0.0.1:8546 deployments/fork.json
```
