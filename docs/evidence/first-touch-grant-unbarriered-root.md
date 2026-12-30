# A first-touch grant named a root no barrier had covered

Two unit tests in `src/meta/sym/bind.zig` had been red on `dev` since `f751b6f3` (bisected: its
parent `01458c9b` passes both). One was a product bug, the other a wrong expectation.

**The bug** ("the page-budget overflow law"). `f751b6f3` made a grant fold the manager's live tree
into tree 0's words (`Plane.unleasedLiveWordsFn`), root included. A commit's first touch mints the
slot's tree BEFORE it asks for the lease, so the `Leased` row named a root whose image had only been
written, never barriered. After a power cut the journal entry can survive without the image, and the
mount refuses (`openGuestTrees`: the root "does not verify"). The law is images before pointers
(`SmoJournal.barrier`). The power cut itself was not reproduced; the test pins the pointer.

**The fix.** The grant takes the live root (and node count) only when tree 0 already names a root:
that one moved by an SMO, which barriers its images first. Otherwise the grant stays virgin and the
checkpoint's C4b names the root, as before `f751b6f3`. The seq floor and the cursor are still folded,
so F5's three parts hold.

**The expectation** ("handover in one process"). It wanted slot 3 back in region 0's rotor at the
remount. That happened only because the F5 bug zeroed tree 0's `last_written`, so a released slot
ranked as never leased. With the stamp kept, the arm picks a never-leased slot first
(`sym_slot_leases.md` §2.2). The test now asserts that: slot 3 `Unleased` at g 2 with its stamp, then
leased to region 0 at g 3 by its first write.

**Red.** With the fix reverted, the overflow test fails on its new assertion
(`expected 0, found 4259840`, the minted root's address). With it, both tests and Bug F5 pass (44/44).

**Left open.** C4b itself journals a freshly minted root before the same cycle's barrier #1, so a
much narrower form of this window predates `f751b6f3` and remains.
