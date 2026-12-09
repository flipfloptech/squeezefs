# 60 s idle-session hazard: keepalive and ABA-proof link-loss recovery

**Date:** 2026-12-09. **Tier:** full (succession park and fencing coherence; `src/wire/dialer.zig`,
`src/meta/sym/joined.zig`, `src/meta/sym/wire_plane.zig`).

## The hazard

`listener.zig` reaps an authenticated TCP session after `SESSION_IDLE_TIMEOUT_MS` (60 s). On the
dialer, EOF fires `Mux.on_lost` → `JoinedSet.onManagerLinkLost` → `parkForSuccession`, which parked
the volume (and every peer volume) with `reregister_pending = true`. Only `successionReregister`
cleared that flag, and `member_fence.wantsRegister` is false while the host stays registered — so a
quiet non-home joined volume (`v1`, which carries no periodic membership renewals) or a transient
TCP drop while the manager remained alive wedged the mount in `.succession` until `T_park_max`
poisoned it (`docs/handoff/2026-11-25-workstation.md`, `2026-12-09-workstation.md`).

A second race surfaced while writing the test: `parkForSuccession` called `park_gate.parkFor` before
marking `reregister` and reopening `resolution`, so a concurrent reader observing `isParked()` could
see `.none` in between.

## The change

1. **Keep quiet manager links warm (`dialer.zig`, `joined.zig`, `wire_plane.zig`):** `Mux` records
   `last_activity_ns` on connect, send and reply delivery. `JoinedHalf.follow` (`sqz-member-fol`)
   calls `SharedLink.keepaliveIfIdle` every tick at `IDLE_KEEPALIVE_MS = SESSION_IDLE_TIMEOUT_MS / 2`
   (30 s) for every joined volume (`v0`, `v1`, …), sending one `ping` on an already-live quiet mux
   (never dialing a poisoned/absent mux, never running wire I/O on the checkpoint thread).
2. **ABA-proof link-loss recovery (`joined.zig`, `wire_plane.zig`):** Replaced `reregister_pending`
   with `JoinedSet.ReregisterWord`, packing `(gen: u62, state: {none, link_lost, confirmed})` in one
   atomic `u64`, written BEFORE `park_gate.parkFor`:
   - Device events (`Readmit.on_held`, `drainAfterReadEio`, `censusBeat` seeing `!host_registered`
     or `successor_page`) mark `.confirmed`, which dominates `.link_lost` and clears ONLY on
     `successionReregister`.
   - `onManagerLinkLost` still parks immediately (preserving `d11e0a96`), marking `.link_lost` and
     bumping `gen` (never downgrading `.confirmed`).
   - `JoinedHalf.follow` runs `probeSameManagerIfLinkLost` (first probe immediate, failed retries
     throttled to 500 ms): verifies appender 0's page still names `(mgr_writer, mgr_term)` and the
     host stays registered BEFORE and AFTER an authenticated `ping` (which re-dials the listener and
     re-establishes a live mux), then clears via exact CAS `clearIfUnchangedLinkLost(snap)`. A clean
     manager unmount (`Listener.stop` closes the listening socket before client sockets) or crash
     fails `ping` (`ECONNREFUSED`) and stays parked.

## Model & weakenings

`ReregisterModel` in `src/meta/sym/joined.zig` (`explorer.expectHolds`):
- **Weakening 1** (`check_gen = false`): dropping the generation check lets a stale probe clear a
  second `onManagerLinkLost` that fired after the probe snapshotted (`FinalViolated`).
- **Weakening 2** (`check_confirmed = false`): dropping the `.confirmed` guard lets a stale probe
  clear a device-confirmed succession (`InvariantViolated`).

## Red → green & verification

- **Red:** `joined.zig` `"member fence: an idle-reaped manager link …"` severed a live listener's
  connection (`severAllConnections`), observed `onManagerLinkLost` park the gate, verified `ping`
  still answered, and failed `registrationClearsPark()` before the fix.
- **Green:** unit tests (`member fence:` 99/99 + `ReregisterWord` model + two-volume peer test),
  full `nvmet-smoke` (0 failures across PR matrices and F1–F14, 25m24s), and one full venue gate on
  `7.4.0-rc5-1-mainline-sqz-rc` (rebuilt `fuse.ko` abort-gap fix): **75/75 steps, 3929/4159 passed
  (230 skipped), 31m35s**.
