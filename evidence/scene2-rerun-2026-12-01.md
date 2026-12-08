# Scene 2 rerun with the rewritten watchtower (2026-12-01)

The bot was rerun after the verification fixes (PR #1, merge 219ac9d). It is the same deployment as
`sepolia-2026-11-30.md`. The detection rule is unchanged: 0.006 ETH of gross outflow within 60 s (60% of the
0.01 ETH cap), read only from EIP-7708 system logs with topic1 = Safe.

Setup:
- The Nov 30 watcher state files were moved to `watchtower/state/legacy-2026-11-30/`, so the bot started fresh.
- With those files, the new bot would first replay about 4,500 blocks by block hash, at 3 log calls plus 1 block
  read per block. That would have taken many minutes on public RPCs.
- All three watchers rebuilt their window from block 12252010. Payouts were open about 10 s after the start.

| Watcher | Provider |
|---|---|
| 1 | Alchemy |
| 2 | publicnode |
| 3 | Tenderly public gateway |

## Burst

The hot signer sent 4 × 0.002 ETH into block 12252013 (timestamp 1796151120). All four succeeded, because
0.008 ETH is under the 0.01 cap.

| Payout | Tx |
|---|---|
| 1 | 0x0f44a87fd16b8cbb75ff9684faf039c0d85e1dd30499602078d6207a36a220a6 |
| 2 | 0x14b0065119bb163808617c2eef49f967b68c0162eafccec164aed48629c5ddba |
| 3 | 0x060206d64d5351b8f85cf33ed0ca1f57bab60e9f811e427dd55a9180286a36b1 (crossed the threshold) |
| 4 | 0x9a31d7eccf63eba10d5b16b766f76d633c81c815459bfb6a786e07ff3b7b4af9 |

## Response

| Watcher | Detected (s after burst block) | Pause tx | Outcome |
|---|---|---|---|
| 3 | 13.6 | 0x49db63a5f6aebad720f1bf7944215d59bbbebe8f34b80f54192c49ab34f23e91 | Block 12252015, reverted `PauseActive` (19,975 gas), stays armed |
| 2 | 16.6 | **0x9ae9d1030679d2011ed81dc7cccb3b481aa64af076e731aa215ed5385a7043ac** | **Paused**, block 12252015 (44,329 gas) |
| 1 | 16.7 | 0x7b0c7d06fe859d8bfb3029c72772a946422ebe17de83861606638e4218c2eae3 | Block 12252015, reverted `PauseActive` (19,975 gas), stays armed |

The pause was included **2 blocks after the burst, but 60 s later**. Sepolia block timestamps:

| Block | Seconds after the burst |
|---|---|
| 12252013 (burst) | 0 |
| 12252014 | 12 |
| 12252015 (pause) | 60 |
| 12252016 | 72 |

The earliest detection (13.6 s) came after block 12252014 had already been produced. The next block came after a
48 s gap, about three missed slots. Detection was as fast as on Nov 30 (14–29 s then, 14–17 s now). The extra
inclusion time came from the chain, not the watchtowers.

The pause did **not** land inside the burst's cap window. The cap counts payouts in `(t − 60, t]`, and
`PayoutModule._charge` prunes any entry with `time <= t − 60`
([`src/PayoutModule.sol`, lines 332–338](../src/PayoutModule.sol#L332-L338)). At block
12252015, exactly 60 s after the burst, the burst had already left the window, so the cap was fully available again
in the same block as the pause. Payouts ordered ahead of the pause in that block could have spent up to another
full cap, subject to the remaining balance. The pause stopped later payouts; the cap still limited additional
spending to the newly available allowance.

Result:
- The registry status went to `TemporarilyPaused`, paused by watcher 2 until 150 s after the burst
  (60 s + the 90 s pause).
- The attacker's follow-up payout reverted with `NotOperational(TemporarilyPaused)`.
- The Safe went from 0.014 to 0.006 ETH. The loss was bounded by the burst.
- The status page (hot-wallet-guard.vercel.app) showed "Paused by a watchtower" and computed
  "Paused 2 blocks / 60s later" from chain data.

## Observations

- **All three watchers sent a pause.** Each staggers by (id − 1) × 3 s, but none could see the others' pending
  pause before block 12252015, so all three transactions landed in the same block. Two reverted harmlessly
  (19,975 gas each) and stayed armed. The stagger only helps when blocks arrive on time.
- **Pause gas was 44,329**, against 142,249 on Nov 30. The likely cause, not separately verified: the first pause
  wrote `pausedUntil` and `pausedBy` from zero, which costs more under the EIP-8037 state-creation pricing. This
  time those slots were already non-zero.
- After the burst, all watchers briefly withheld heartbeats ("not caught up") while resolving their pause
  responses, then resumed.

## Recovery

The owners rearmed watcher 2 through the timelock with `python -m ops rearm 2`:

| Step | Tx | Block | Gas |
|---|---|---|---|
| Schedule | 0xabb77f0bea1f10786d570b51a4f40bd29b83280eb6d1c44d508233bb531885d1 | 12252022 | 187,674 |
| Execute (after 90 s) | 0x282bb370ccc0ba8d0085336965ce7863655b5d0e45ae3dfbdd8a61074bfe93f3 | 12252032 | 94,729 |

All three watchers are armed again. The watchtowers were stopped after the run, so the registry returns to
`MonitoringLocked` once heartbeats expire.
