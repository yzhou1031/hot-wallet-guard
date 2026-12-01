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

The Solidity tests run against a real Safe v1.5.0 proxy with 2-of-3 cold owners:

- **Scene 1, compromised signer** (`PayoutModule.t.sol`): split drains, window boundaries, failed transfers, deposits, queue rechecks, operator revocation.
- **Scenes 2 and 3, pause and monitors offline** (`Registry.t.sol`): single-watcher pause, 2-of-3 lockout with no transaction needed, bounded interruption, incident recovery.
- **Scene 4, rule removal** (`Governance.t.sol`): hot-key bypass, single owner, direct quorum change, arbitrary payouts, delegatecall, early, replayed, swapped and vetoed timelock actions, cold sweep.
- **Value flow** (`Subscription.t.sol`).
- **N1 loss invariant** (`RollingCap.invariant.t.sol`): a fuzzed attacker never exceeds the cap or the payout count in any rolling window. A deliberately broken cap check is caught.

Scene 0 (the EIP-7708 receipt log on Sepolia) is in `scene0/`.

Offline checks used by CI:

```bash
python -m pip install web3==7.16.0 pytest
python -m pytest watchtower/tests ops/tests scene0/tests script/tests -q
node --check web/app.js
node --test web/tests/*.test.cjs
```

These tests simulate RPC failures and chain reorganizations. They do not send live transactions.

## Watchtowers (`watchtower/`)

Each watchtower uses its own signing key, RPC endpoint and local state. It checks parent hashes across each range, requests logs by the hash of each verified block (EIP-234), and checks each returned log against that block. An RPC log backend that does not recognize the hash must return an error, which withholds the heartbeat. The detector counts ETH outflows from the Safe in **EIP-7708 system logs** (address `0xff…fe`, topic1 = Safe) and token outflows in allowlisted ERC-20 `Transfer` logs. A gross outflow of 0.006 ETH within 60 seconds triggers a pause attempt by default.

The watcher saves the detector window, cooldowns and pending pause responses together. On restart it validates the saved checkpoint against its provider, even if the head height is unchanged. For a legacy file containing only block hashes, it searches backward for a full detector window without Safe outflows, then replays forward to restore both event history and trigger cooldowns. Sustained activity can require replay from the deployment start block, or from genesis when the manifest omits it. The watcher withholds heartbeats until this replay catches up. During a reorganization, the watcher restores the latest matching checkpoint and replays its successors. If none of the 64 retained checkpoints matches, it withholds heartbeats until a verified history is available.

Before broadcasting a pause, the watcher saves the signed transaction and its hash locally. After an ambiguous result it checks the receipt and pending transaction by hash. If the provider has lost the transaction and the trigger is still canonical, the watcher can rebroadcast the same signed bytes. Pending transactions, inconsistent receipts and unresolved history withhold heartbeats. An orphaned trigger with an outstanding signature requires a reconciled outcome before monitoring can report healthy again. Dry runs use a separate checkpoint file.

```bash
python -m venv watchtower/.venv && watchtower/.venv/Scripts/python -m pip install web3==7.16.0 pytest
bash script/watchtowers.sh start      # watchers 1-3: your RPC, publicnode, Tenderly
bash script/watchtowers.sh status     # processes + on-chain registry state
bash script/attack.sh                 # Scene 2: hot-key burst; a watcher pauses; the follow-up reverts
bash script/watchtowers.sh stop
```

The watcher writes observations and responses to `watchtower/logs/watcher<N>.jsonl`. Detection and inclusion latency start at the block timestamp of the first counted outflow. Logs identify the first block and the threshold-crossing block separately. Run the offline detector and watchtower tests with `watchtower/.venv/Scripts/python -m pytest watchtower/tests`.

## Owner and guardian operations (`ops/`)

Legacy replay retains its original cutoff across restarts: expired historical triggers rebuild detector cooldowns without sending new pauses. Already saved pending responses are still reconciled even after their original window expires.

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

The page distinguishes observed chain state from browser estimates of heartbeat freshness. An expired estimate or a snapshot older than 30 seconds cannot show a green payout-open banner. Timelock history follows each schedule cycle, including a new schedule of a previously vetoed action.

## Subscription enrollment and refunds

Only the subscription's immutable `platform` can call `setRegistryAllowed(registry, true)`. The platform must vet the address as a known direct `WatchtowerRegistry` deployment; interface compatibility alone does not establish trust. Removing approval blocks new payments while allowing funded epochs to settle. Each funded epoch retains its payer and remaining operator reserve, so later payers cannot redirect earlier refunds and claims cannot consume other pools. Integer-division residue stays in its epoch.

The deployment script enrolls the new registry automatically when `PLATFORM` is the deployer. A custom platform must submit enrollment itself before billing can accept payments. The script reports that pending action. The old Sepolia Subscription is unchanged by these source edits and must be replaced before using the corrected accounting.

## Experiment evidence

Scene 0 is a strict read-only gate: by default it requires three distinct transfers with matching successful receipts at every supplied Sepolia endpoint. It returns a nonzero exit for insufficient samples, unavailable receipts, a wrong chain or malformed/mismatched logs. Endpoint credentials are omitted from its output.

```bash
python -I scene0/scene0.py https://ethereum-sepolia-rpc.publicnode.com --json-out evidence/scene0-new-run.json
python script/export_evidence.py watchtower/logs/watcher1.jsonl watchtower/logs/watcher2.jsonl watchtower/logs/watcher3.jsonl --out evidence/watchtower-2026-11-30.json
```

The checked-in watcher JSON exports allowlisted public fields from the November 30 logs, excluding provider URLs, error text and keys. Its three watcher observations concern **one burst**, not three independent trials. It includes successful and reverted heartbeat gas cases separately. It does not establish exhaustive transfer coverage.

The repaired Scene 0 gate passed on December 1 with three transfers checked against both publicnode and Tenderly (six matching successful receipts). The sanitized result is in `evidence/scene0-2026-12-01.json`; provider aliases follow the command used: rpc-1 publicnode, rpc-2 Tenderly.

Before paper results are final, collect the PRD's N4/N5 comparisons: trace-derived ETH ground truth; protocol logs vs application events vs traces for coverage, latency and RPC calls; equivalent plain Safe, Allowance Module and protected payout gas; and false pauses under a normal workload. Those measurements remain outstanding. The live deployment and hosted page have not been updated by these local repairs.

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
