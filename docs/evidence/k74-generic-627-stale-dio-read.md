# generic/627: a DIO read of acked bytes answered zeros — the read seam's settle fell to the map

2026-12-02, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module),
dev `08401ebd`. Found by the 7.4 re-verification's fstests pass (the first
`-g auto` on 7.4; the syncfs-law rows 065/341/342 passed in the same run).

## The red

xfstests generic/627: fio libaio DIO random writes (4 KiB–8 MiB, iodepth
128) into a 5 GiB `fallocate`d file with concurrent async verification
(`verify_backlog=1024`, `verify_async=4`). The verify read of an already
ACKNOWLEDGED write found a 4 KiB header of zeros inside it (`bad magic
header 0, wanted acca`). Six instances, every one a stretch of ONE
sub-block write (e.g. the last 64 KiB of a 940 KiB write; from +620 KiB of
a 2340 KiB write), the rest intact.

**The data was intact.** The reproducer re-reads the bad 4 KiB at the
moment of fio's report: `ca ac 81 05 …` (fio's header) buffered, direct,
after `sync -f`, after a remount — two failures, both the same. A stale
read, no lost write.

## What it was not

- Not the kernel: the FUSE DIO path is identical between 7.3.1 and 7.4-rc5
  (a rename; `fuse_aio_complete` no longer bumps `attr_version` for reads);
  `dev_uring.c` differs by a SETXATTR errno.
- Not the shim (the suite runs without `FSTESTS_PRELOAD`), not the
  zero-copy hold-in-slot arm (`SQUEEZEFS_ZC_HOLD_OVERLAY=0` fails alike),
  not the write cache's size (1 % behaves as 100 %), not image sparseness.
- Latent on 7.3.1 too: three clean v0.2.0 runs had a ~63 % chance at the
  observed rate.

## The trigger

Concurrent host load. The standalone reproducer (`~/tmp/suites/k74/fio627.sh`:
a fresh suite-posture format + mount per iteration, the test's own fio job,
the re-read at failure) gave 0 in 210 on an idle host and 4/80 then 2/80
with a full gate running beside it. Both failing daemons logged one
`transport_lease_overlong` episode (a FUSE_WRITE payload held ≥ 1 s in
admission) and carried ~700 `write_pipeline_admission_waits`: the window
below is widened by scheduling latency.

## The mechanism (`write_side_view.zig`, `device_overlay.zig`, `plane.zig`)

The read seam consults the write side first: the accumulation buffer, then
an open device-overlay record, then the rewrite epoch's shadow, then the
staged ring, then the map. An overlay record's settle has two arms: the
durable merge (`published`: the map flips in the same act) and the FEED
(`fed`: an overwrite's or a fresh block's bytes become the epoch's shadow
B key; the map flips only when the epoch's save lands, possibly much
later). A reader that had acquired the record before its settle and saw it
terminal afterwards got `settle` from `Overlay.serve` — for every terminal
state. The composite returned `settle` without reaching the epoch step; the
plane's `wsStagedBlock` ran the serialized drain (nothing left to settle)
and returned `none`: the read fell to the MAP. For a fed record the map's
key for that block was still the fallocate reservation — zeros.

## The fix (red-first)

- `write_side_view.zig`: the red — a reader parked in the overlay's serve
  (`serve_hold`) while the block drains into the epoch must be redirected
  to the shadow; before the fix it answered `settle`.
- `device_overlay.zig`: a TERMINAL record answers `none` from `serve`
  (nothing to settle; the seam's next steps own the answer — the shadow's
  redirect for `fed`, the map's new key for `published`, the map for
  `superseded`/`fence_dropped`). `settle` remains the verdict of the
  bounded retries alone. "A SERVE OWNS THE RECORD IT READS" keeps its law
  (never another block's bytes) with `none` as the outcome.
- `plane.zig`: after a `settle`'s drain the plane asks the write side
  again (one bounded pass) instead of reading the map at once.

## Proof

The red test red then green; the overlay's and the seam's neighbouring
rows green. The reproducer under a running gate: **0 in 200** with the fix
(4/80, 2/80 before). The full gate on the fixed tree: see the landing
commit. fstests `-g auto` 3/3 on 7.4 is the next pass.
