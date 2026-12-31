# Cluster file locks, PR-2: one mount serves its own locks

Decision 0005 §4, §11 (full tier). 2026-12-30, `7.4.0-rc5-1-mainline-sqz-rc` with the venue's patched `fuse.ko`, x86-64, root.
**Off unless `SQUEEZEFS_TEST_CLUSTER_LOCKS=on`**: every mount still leaves `flock`/`fcntl` to its kernel. With it on the
mount is its own authority, so locks still exclude within that mount only. PR-3 brings the wire.

**What runs.** `locks/service.zig` (what is held, waited for, and through which `fh`), `locks/bpf.zig` (close mark, OFD note, restart),
64 ring entries per queue for waiting calls, `cli/file_locks.zig` (bring-up: each program is proven on this host and mount before
use; if one is not, every lock call is ENOLCK, with one log line and a `status` line).
What the work changed in the design is in §4.9; directory locks (§2) can never be served.

**Rows** (`smoke: FILE LOCKS…`; the script also passes on ext4, its reference):

| Row | Result |
|---|---|
| 8 processes × 60 increments under a blocking lock; `flock`, POSIX, OFD | none lost |
| One try-lock straight after another process's `close`, 300 per kind; after `kill -9`, 40 per kind | always free |
| Last `dup`; a second descriptor's close ends POSIX locks only; EDEADLK; a signal or a kill ends a wait | as on ext4 |
| 80 waiters on one CPU | 64 wait, 16 ENOLCK; 32 MiB written, synced and read back past them |
| A 35 s wait under a 15 s request timeout, per kind | granted, no signal or error seen |
| Programs that cannot load | mount up, every call ENOLCK, `status` says why |

**Model.** `lock_close_model`: 30 states, depth 11. Fails when a conflict is answered without verifying, when a missing mark is
taken for an open file, when the `fh` is entered after the lock is asked for, and when the release precedes the landing.

**A late release, found by repeating the rows:** a try-lock right after a close was refused, 14 times in 2.4 million
(`flock` and OFD; POSIX locks end in the FLUSH that close waits for), and never in 2.4 million since the fix. The file's RELEASE had
freed the lock and removed the close mark after the conflict was found and before the mark was read, and no mark was read as "open".
The model had put both reads under one lock, which the code does not; it now has them apart. Red test: `lock service: a RELEASE
between a conflict and its look at the mark…`.

**Found by the smoke, not by the debug tests:** three `bpf(2)` argument structs ended in padding, which the kernel reads as later
fields; ReleaseSafe left garbage there (EINVAL). The padding is named now, and a struct with any does not compile.

**Cost** (32 threads, RAM-backed images, zero-copy session, 2 s per cell, two runs, off then on in each):

| Row | Off | On |
|---|---|---|
| open + close, 1 thread, µs | 7.5 / 8.8 | 9.3 / 13.1 |
| open + close, 16 threads, k/s | 704 / 859 | 631 / 635 |
| create + 4 KiB + close, 1 thread, µs | 71 / 75 | 78 / 89 |
| create + 4 KiB + close, 16 threads, k/s | 57.0 / 66.4 | 65.3 / 66.1 |

10–26 % off 16 threads that only open and close (30 % was accepted). The one-thread rows are noisy; both lean slower with it on.

**Not covered:** arm64, waiters in another pid namespace, more than one mount.
