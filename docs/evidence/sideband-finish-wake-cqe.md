# The sideband's `finish` met the wake CQE it never reaped — a panic at unmount

2026-12-02/03, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module),
dev `54116197`. Found by the train on `db942f80` (once in ~25 gates): smoke
"A RE-JOINED MEMBER RELEASES ITS RETIRED INCARNATION'S NODE CACHE" — daemon B
died at "stop requested … unmounting" with `integer does not fit in
destination type` in the sideband thread.

## Finding the cast

The trace named `threadMain` at the `armRead()` call — the panic
trampoline sits in the function's cold tail, so the line was the nearest
entry, not the site. Guards on `buf.len` and on `reap`'s casts (two
diagnostic builds, 4 parallel loops of the row's filtered smoke binary beside
a gate: 2/781, then 4/~600 — the row alone idle: 0/400) never fired.
`objdump -dl` of the daemon and the branches INTO the `integerOutOfBounds`
trampoline named it: `session.zig` `finish()`, `const idx: u32 =
@intCast(cqe.user_data - write_ud_base)` — a second copy of `reap`'s cast,
without `reap`'s `consumeWake` ahead of it.

## The race

`requestStop` sets `stop` and writes the ring's eventfd. The parked thread
wakes, `reap`s (the wake READ's CQE may not have landed yet), loops to the
`stop` check, exits, and `finish` cancels the standing `/dev/fuse` READ and
drains CQEs until it has seen the READ's and the cancel's. The wake CQE
landing in that drain carried `user_data = maxInt` (the ring's `wake_ud`),
above every cell's, and the cast of `maxInt - (1 << 32)` to u32 panicked.
Contention widens the window (the loops reproduced it only beside a gate).

## The fix (red-first)

- The red: a Sideband over a pipe end that never reads, the READ and the
  wake armed, the eventfd written, no reap, then `finish` — it panicked with
  the production message; green after.
- `finish` consumes the wake CQE first (`consumeWake`), as `reap` does.
- `cellOf(user_data, ncells)`: the cell index of a write CQE, null for the
  READ's, the cancel's, the ring's own — computed inside the cells' range,
  never a cast of a foreign user_data; both drains use it.
- The row's filtered binary, 4 parallel loops beside a full gate: 1051 passes,
  0 failures. The full gate on the tree: every step green but the static rail
  that caught the test's bare skip (removed).
