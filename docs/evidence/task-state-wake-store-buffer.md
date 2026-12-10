# `TaskState.wake` x86_64 TSO store-buffering lost wake (`pr5 F3` & `early claim probes`)

## Why
Two `docs/gates/flakes.md` rows (`nvmet pr5 F3` and `nvmet early claim probes`) hung on bring-up in `coverBringUpResidue → writeSlotStateEntry → smo.writeEntry → submitStructural` waiting on `futex_wait_queue`, while `sqz-jrnl0` slept in `io_cqring_wait` with 0 in-flight ring ops and the submitted cell sitting unseen in `JournalLane.inbound`.

Root cause:
1. `JournalLane.spawn` leaves stage-B fiber `f.state = .scheduled`.
2. The bring-up thread pushes a cell into `JournalLane.inbound` (ending with `cell.seq.store(..., .release)`, buffered in x86_64's store buffer) and calls `f.state.wake()`.
3. Previously, `TaskState.wake()` loaded `word` with `.acquire` and returned `false` on `.scheduled` / `.notified` with no fence or RMW. Under x86_64 TSO, that plain load reordered ahead of `cell.seq.store`, observed `.scheduled`, and returned `false` while `sqz-jrnl0` executed `beginPoll()` (`SCHEDULED → RUNNING`), ran `inbound.tryPop()` (missing the still-buffered store), and parked `f` (`RUNNING → IDLE`) into an unbounded `io_cqring_wait` (`owesCompletion() == false`).
4. `src/exec/task_state_model.zig` missed this because it skipped waker steps while `rpc == 0` and did not model store buffering.

## What changed
- **`src/exec/task_state.zig`**:
  - On `.scheduled` and `.notified`, `TaskState.wake()` now executes a SeqCst no-op CAS (`cmpxchgStrong(cur, cur, .seq_cst, .acquire)`) to drain the producer's store buffer and re-verify `word` atomically; if the runner transitioned `word` to `.running` or `.idle`, the loop delivers the wake.
  - Upgraded `.idle → .scheduled`, `.running → .notified`, `beginPoll()` (`SCHEDULED → RUNNING`), and `endPollPending()` (`RUNNING → IDLE`) to `.seq_cst` so producer store-buffer drain and runner state transitions are totally ordered before the runner's inbound scan.
- **`src/exec/task_state_model.zig`**:
  - Added 3-thread exhaustive store-buffering model `PublishStoreBufferModel(comptime elided_plain_load: bool)` (runner, producer, hardware store-buffer drainer).
  - Proven weakening: `.elided_plain_load = true` fails with `error.FinalViolated` (`error.LostWakeDeadlock`); `.elided_plain_load = false` holds exhaustively (< 200 states).

## Verification
- Kernel: stock Linux `7.4.0-rc5-1-mainline-sqz-rc` with the rebuilt `fuse.ko` abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`), Zig 0.17.0.
- `scripts/venue test "exec.task_state"`: pass (including `PublishStoreBufferModel(false)` `expectHolds` and `PublishStoreBufferModel(true)` `expectFails(error.FinalViolated)`).
- `scripts/venue test "meta.journal_lane"`: pass (strict storm 4×32 windows: 0 tick rescues).
