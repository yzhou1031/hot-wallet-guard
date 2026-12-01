# Scene 0: EIP-7708 precheck on Sepolia (run 2026-11-30)

Historical evidence only. The current gate requires three validated samples at every supplied endpoint. This record has three matches on publicnode and one on 1rpc; it does not meet that stricter multi-endpoint criterion. The repaired gate was rerun successfully on December 1 with publicnode and Tenderly; see `../evidence/scene0-2026-12-01.json` for all six receipt checks.

**Result: PASS.** Plain EOA-to-EOA ETH transfers on Sepolia (chain ID 11155111) carry a
`Transfer(address,address,uint256)` log emitted by SYSTEM_ADDRESS
`0xfffffffffffffffffffffffffffffffffffffffe`. The log's sender, recipient and amount
match the transaction. In each receipt it is the only log, so no application event is involved.

Method: `python -I scene0.py <rpc> [<rpc> ...]` scans recent blocks for value-bearing
transactions with empty calldata to an address that has no code. It then reads each receipt
from every RPC and decodes the system logs.

| Block | Tx | Value (wei) | publicnode | 1rpc |
|---|---|---|---|---|
| 12246736 | 0xb270e574d3f026f88acc7ff617b2dae9a90a94a6b84d2ad70bfbcb22fbf0d8c3 | 294647533645600 | 1 log, match | 1 log, match |
| 12246735 | 0x0fdfd81b1f6ee3e41ae2b070d8bdd84844fe1949fb316291cdab42f35aecd48f | 3000000000000000 | 1 log, match | rate-limited |
| 12246734 | 0xd88ae4c562963abcf61caef53a6501e39aac9808b9ee17093cc31225e44a0d9f | 1686885779906930 | 1 log, match | rate-limited |

The topic0 being matched is `0xddf252ad…b3ef`, the standard ERC-20 Transfer signature.

RPC notes: publicnode and 1rpc expose the log. 1rpc rate-limits bursts. tenderly
failed with a TLS error, blastapi returned 403, rpc.sepolia.org returned 404, and drpc's
free tier excludes Sepolia. Use keyed providers (Alchemy/Infura) for the watchtowers.

Not covered here: ETH sent from inside a contract call (the Safe module payout path).
Scene 2 checks that case against our own deployed payout module.
