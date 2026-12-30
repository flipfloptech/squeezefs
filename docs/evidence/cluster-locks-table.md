# Cluster file locks, PR-1: the authority's table and the four models

Decision 0005 §11, PR-1 (light tier, portable). Nothing mounts with it yet: `flock`/`fcntl` stay
per mount until PR-5.

**`src/locks/table.zig`** is what a slot's lessee will keep in RAM (§5.2): POSIX/OFD ranges, `flock`
locks, the wait queue. The caller's lock guards it. Choices the decision left open:

* A new request is judged against held locks only, as on local Linux, so a try-lock never answers
  "would block" for a lock nobody holds. Queued waiters are granted in arrival order.
* The client names each blocked call (`wait`), so a re-sent or restarted call finds its own place.
* An old seq answers `stale` and does nothing. Idle streams are remembered per member (256), then
  folded into a floor that can only refuse more. A client still waiting re-sends under a new seq.
* The memory to grant every waiter is reserved when it queues: a release never fails for memory.
* A grant can narrow its owner's lock and so free a waiter ahead of it; the sweep repeats until
  nothing more is granted.

Tests: 12, among them 12,000 random operations against a byte map (outcomes, contents, fewest
entries, no two owners clashing, no waiter left behind a free range) and every allocation failing.

**Models.** Each holds, and each weakening fails.

| Model | States | Depth | Weakenings |
|---|---|---|---|
| `lock_authority_model` | 178 | 12 | grant while parked; open before every answer; no `g` check; the bit after the grant |
| `lock_wait_model` | 110 | 8 | undo a merged grant; no seq; grant mid-restart |
| `lock_interrupt_model` | 38 | 7 | no re-check; no fence; look before recording |
| `lock_release_model` | 119 | 13 | release before landing; drop before recovery; drop before the fence |

Limits: one lock, two or three clients and one failover per model. Lease expiry is modelled as an
order (park before evict), not as clocks.
