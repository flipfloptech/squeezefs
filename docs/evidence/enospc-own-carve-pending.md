# The full-store row's ENOSPC: a carve counted in the population before the window (charter §8)

**Date:** 2026-12-08. **Tier:** full (the supply figure under charter §8's terminal law). **Ledger
row:** `docs/gates/flakes.md`, "A FULL DATA STORE ANSWERS ENOSPC — NEVER EIO …" (opened 2026-12-06).

## The miss, reproduced

The train's miss (`6c8e8bc7`, 2026-12-06): the fill refused ENOSPC at 3,670 files with 17 MiB of
`df` afterwards, on the write right after the write cache's drain armed. Two earlier theories went
nowhere (the open packs' room — ruled out: one pack scope; the landed `writeCacheAdmits` diagnostic
— the wrong site for this miss). The reproduction: the pinned-budget row (`SQUEEZEFS_MEM_BUDGET_MB=
1520`, the gate's 543 MiB bound, the drain's kick at the fill's edge) in a loop under synthetic load
(20 CPU burners, 4 zram writers; `~/tmp/suites/perf030/enospc-loop.sh`, `load.sh`): 1 miss in ~5
runs, every time 3,601 files and 23–25 MiB of `df` afterwards. Idle, the same row never misses.

The refusal was at the striped arm (`write_admit.zig`, `admitWrite` → `ringUncovered(0)`): a staged
write the write cache's shard refused at its cap (`staging_over_cap_refusals 1`) fell to the own-block
arm, whose admission read `free < claim`. The arithmetic, traced at that site:

    ring claim 368,742,400 B (3,601 × 100 KiB, nothing credited yet); reachable free 264,241,152 B = 2 × 126 blocks
    vol A: capacity 191, population 65, virgin 126, grant-armed, remaining 0, used 65
    window: n 0, installed 0, consumed 0, reference 0, topup_inflight 1; block_grant_blocks 128, topups 2
    (vol B identical)

## The cause

Each data volume's writer window (`block_grant.WriterArm`, the holder's own) was EMPTY with its
first top-up IN FLIGHT: the holder had already carved the 64-block grant — bits set, population
65 — and the writer had not installed it. `freeSupplyBlocks` on a grant-armed allocator is
`remaining + (bitmap − population)`: during that gap it read 64 blocks short per volume, 128 MiB
in all, against a claim that needed 352 MiB of a 382 MiB store. The gap is the carve's record:
`HolderGrants.blockGrant` sets the bits, then `bitmap.drain()` rides the journal lane before the
reply; under load that is milliseconds, and the first top-up of a volume comes with its first mint —
the drain's first pack, at the write cache's high water, where the fill's headroom is ~22 MiB. A write
arriving in the gap (the staged path's `writeCacheAdmits`, as in the gate's miss, or the own-block arm
after a shard's over-cap refusal, as here) met `free < claim + growth`. The law was right; its supply
figure was wrong for the length of one record.

## The fix

`HolderGrants.own_writer` / `own_carve_pending`: a carve for the holder's own writer adds its length
to the pending count the instant the bits are set (undone on the deferred ungrant); `LocalSink.ask`
hands it back as it returns the grant (the writer's `topup` installs it next, on the same thread).
`HolderView.own_carve_pending` carries it; `freeSupplyBlocks` adds it to the supply and `usedBlocks`
leaves it out. A joiner's carve is not the holder's supply and is not counted; a joiner's own view
comes from the reply that carries the grant, so it never had the gap.

## Red → green

- `block_alloc` "the supply on an armed allocator counts a carve the holder has not handed to the
  window yet …": with a fake lease, the carve moving into the population leaves the supply unchanged
  (190 blocks) and the used count at 1; handed and installed, the same; ten mints later 180 / 11.
- `block_grant` carve test: `ownCarvePending` 64 after the own writer's carve, 0 after the hand; a
  `LocalSink` replay returns `already` with nothing pending; another writer's carve leaves it at 0.
- The reproduction loop under load with the fix ported into the same tree: 40 fills, 0 misses
  (3,875–3,879 files admitted each time, `df` 0 KiB), where the tree without it missed in 1 of ~5.
- The full gate on the landing tree: (recorded in the commit).

## Leftovers

`fix/enospc-open-room` (the open-room theory, shelved 2026-12-06) is deleted with this landing, as
the owner ruled; the `writeCacheAdmits` refusal line (`58a6b26d`) stays — it names the arithmetic at
the staged site should the law ever refuse again.
