# Cluster file locks, PR-0: what serving FLUSH and OPEN costs, and entries beyond pool buffers

Decision 0005 §4.2, §4.5. 2026-12-30, `7.4.0-rc5-1-mainline-sqz-rc`, 32 threads, RAM-backed images
(ext4 on zram), ReleaseSafe, one metadata and two data volumes. A throwaway patch, not in the tree, answered FLUSH OK on the ring
worker and dropped `FOPEN_NOFLUSH`. Two runs per arm, the second in reverse order; 2 s per cell. Both values are shown.

| Row | Zero-copy, today | Zero-copy + FLUSH | Copying, today | Copying + OPEN + FLUSH |
|---|---|---|---|---|
| open + close, 1 thread, µs | 9.6 / 11.1 | 10.3 / 13.0 | 0.9 / 1.0 | 11.2 / 11.5 |
| open + close, 16 threads, k/s | 667 / 710 | 483 / 475 | 1,976 / 1,976 | 492 / 480 |
| create + 4 KiB + close, 1 thread, µs | 93 / 78 | 92 / 96 | 88 / 77 | 75 / 79 |
| create + 4 KiB + close, 16 threads, k/s | 54.6 / 56.8 | 55.0 / 53.9 | 62.0 / 61.8 | 57.3 / 57.0 |

* **Zero-copy (a privileged mount, the default):** 1–2 µs per close; about 30 % off a loop that only opens and closes on 16
  threads; nothing outside the noise once a file is created and written.
* **Copying:** the OPEN is the cost, 12× on one thread and a quarter of the rate on 16; creates lose 8 % on 16.
* The FLUSHes were real: `transport_flush_inline_serves` 1.23 M against 1.10 M releases in the zero-copy arm, 0 today.
* The one-thread create row is too noisy to rank the arms. The patch does no lock lookup and no landing (§6), so it is a floor.

**Entries beyond buffers.** The kernel sizes the pool from its length and never compares it with the entry count
(`fuse_uring_add_bufpool`); a request without a payload takes no buffer (`fuse_uring_prep_buffer`), and `SETLKW` has none. Run: a
queue depth of 32 with the pool handed to the kernel cut to an eighth, 4 buffers per queue. The rows above were unchanged (478 k/s, 56.9 k/s), and
fio with 8 jobs × QD32 of 64 KiB direct random reads and writes finished with every crc32c verified. No waiters
were parked in that run; PR-2's smoke row does that.
