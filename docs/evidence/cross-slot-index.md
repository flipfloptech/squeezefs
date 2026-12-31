# A block of two slot trees outlives every reference but the last (2026-12-31)

**Found as** the online-fsck row's `[C3] refcount 62 vs 64` (`docs/gates/flakes.md`). The count was
wrong, and the block was freed under live files: DATA LOSS on `dev` `86c4cbe3`.

**Cause.** The holder counts a block from the slot trees open on it. Two things put one block into
two trees: a pack filled while its mount was alone (it packs across slots until its first peer), and
a clone. When a slot left for a peer, its references folded into one count kept in RAM alone: not
expanded when the slot came back, not rebuilt when the holder remounted with the peer still up. The
next deletes on the holder ended the count and the block was reused under the peer's files.
`fsck --offline --scrub` read clean after it: the counts are rebuilt from the references, and the
lost block's new content carries a valid checksum of its own.

**Red** (`f56faa28`): four smoke rows of two daemons, all four failing: solo packs across the
holder's remount / the peer's leave / the peer's kill -9, and a clone across the holder's remount.

**Fix** (decision 0002 row 579, charter §5.5): a TOKEN per `(slot, block)`, durable in tree 0 of the
slot's volume before the entry that grants the slot; turned back into the tree's references at its
return; taken by the lessee's shipped free under the lease digest the free was judged with.

**A member's own clone** (second landing). A joined mount clones across two of ITS slots: the manager
minted none of it and counted nothing. Red on `4aec2596`: B clones, leaves, joins again and takes the
clone's slot alone; A remounts, counts the source only, deletes it, and the clone's 16 MiB read as
zeros. Now B asks first (`ShareBlocks`, up to 512 blocks a call): A takes a token for both slots,
durable before it answers, and B publishes after it, both slots held from before the ask. No answer:
the bytes are copied. A mount's clones within one slot, and the manager's own, send nothing. The
SHARED bit on the references, which nothing ever read, is gone (old records still decode).

**Models** (`cross_slot_model.zig`), each weakening failing: the clone published before the ask, or
the ask answered before the record; no digest; the probe ahead of the digest;
the member's lease word ahead of its tree; the grant's entry ahead of the token's record.

**Green**: the five rows, fsck clean after each; the unit suite.

**Existing volumes** need no conversion: tokens are taken at a slot's next grant. The wire changed
(`FreeBlocks` carries the digest), so every mount of a set runs this version. Files already damaged
stay damaged. Fsck cannot name them, but for one case: a freed block granted again under another slot,
while both slots are in use, is C16 online (the merged-census row meets it).

**C16** is now the check of this law in the merged block plane: a member's reference in a slot no
token stands for, or an uncounted block of two slots.

**Known limit.** A member whose rotor-acquire reply is lost for good never agrees with the holder's
word of its leases; its frees of cross-slot blocks wait until it leaves. Space, never data.
