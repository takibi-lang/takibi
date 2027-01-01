# Memory model

This document defines what a correct memory access is in Takibi. It is
normative: when `SPEC.md`, a comment or the compiler disagrees with a rule
here, one of them is wrong and must be changed. `SPEC.md` stays normative for
syntax, types and what the compiler accepts today.
[MEMORY_SAFETY_CONTRACT.md](MEMORY_SAFETY_CONTRACT.md) is different: it lists,
at a dated revision, which properties the compiler and kernel had evidence
for. It defines nothing, and this document gives no evidence counts for it.

**Many rules here are not enforced yet.** Section 10 says, rule by rule, what
the compiler does today and which issue will enforce the rest. Until then an
unenforced rule is a duty of the programmer and the reviewer.

The decisions behind the rules are recorded in `DECISIONS.md` (2026-12-22,
#2131).

## 1. The claim

> As long as every `unsafe` site upholds the obligations in section 8, a
> program the compiler accepts has no out-of-bounds access, no use after
> free, no uninitialized read and no data race.

The claim is a goal until the rules in section 10 are enforced.

The central idea: mutable shared storage is reached only through an
authority, and every place that makes an authority from nothing is visible as
`unsafe`.

The claim does not cover:

- stack overflow, deadlock, leaks, side channels
- integer truncation that no range proof depends on
- reading user memory twice and trusting that both reads agree
- whether a lock-free algorithm is correct. Types show only that it has no
  data race. Its ordering is checked with herd7 and TLA+
- errors in the compiler, LLVM or assembly code

## 2. Terms

**Place.** Storage that a program can name: a variable, a field of a place, an
element or range of a place, or the target of a pointer. A place has a type,
an address and a size. Two places **overlap** when they share a byte.

**Live.** A place is live from its creation to its end. A local ends with its
scope. A global never ends. A pool slot ends when it is freed. A new holder of
the same bytes gets a new place, even at the same address.

**Initialized.** A byte is initialized once a value has been written to it
since the place became live. A zeroed global is initialized. A value is
initialized when every byte of its fields is; its padding may not be. For a
variant, only the fields of its current case count.

**Access.** One read or write of a place. There are three kinds:

- **plain**: an ordinary load or store. The compiler may split, merge, move
  or remove it
- **volatile**: an access through an `io` type. It is emitted once, as
  written, and kept in order with other volatile accesses. It is for device
  registers. It is not atomic and orders no other memory
- **atomic**: one indivisible access to an atomic cell, with an ordering:
  relaxed, acquire, release, or both

**Cell type.** A type whose value may change while it is shared: `AtomicWord`,
`Atomic(T)`, and lock types built from them (`Mutex`, `TaskMutex`). A cell is
accessed only by atomic operations.

**Context.** A flow of control that can run between two instructions of
another: a core, an interrupt handler, an exception handler, or a device that
reads or writes memory. The hardware page-table walker counts as a device.

**Permission.** The right to access a place. There are three:

- **shared**: read plain data; use atomic operations on cells
- **exclusive**: read and write, and nobody else may access the place
- **none**: no access. A place lent out exclusively gives its owner none until
  the borrow ends

**Authority.** A value that proves a permission: an owner, a guard, a slot, a
pin, a CPU authority, a DMA token. An authority that must be unique is linear:
it is consumed exactly once. **Making an authority from nothing** (minting)
means creating one without consuming another that proves the same thing.

**Borrow.** A permission lent for a while. `&T` and `[]const T` lend shared
permission. `&mut T` and `[]T` lend exclusive permission. A borrow is
**derived** from the place or authority it was made from. A pointer computed
or cast from a borrow is derived from that borrow.

**Fact.** Something the compiler has proved and may use later: a range
(`n < 4`), a variant case, that bytes are initialized, or that a lock is held.

**Ordered before.** Access A is ordered before access B when one of these
holds, directly or through a chain:

- A comes before B in one context
- A comes before a release write, an acquire read sees that write, and B
  comes after the read
- A comes before a lock is released, and B comes after its next acquisition
- both are on one core, and interrupts were masked so that the handler ran
  entirely before or entirely after the other
- A and B are on the two sides of a DMA hand-over (section 7)
- A comes before a core stops for the stopped world, and B is made with
  `MachineStopped`

**Data race.** Two accesses to overlapping bytes from different contexts,
where at least one is a write, not both are atomic, and neither is ordered
before the other. A handler and the code it interrupted are different
contexts, even on one core. Volatile does not prevent a race.

Orderings are written as acquire and release. How a target implements them
(`ldar`, `fence r, rw`, and so on) is not part of the model.

Acquire and release alone do not order a release store before a later acquire
load of another place. AArch64 and x86-64 code may rely on that order between
atomic operations (SPEC.md, "Atomic cells"); riscv32 code may not. It changes
nothing in the definition of a data race, which a protocol that needs the
order meets with atomics on both sides.

## 3. Rules for borrows

**B1. `&mut T` and `[]T` are exclusive while lent.** Until the borrow ends,
every access to the place goes through it or through something derived from it.

**B2. `&T` and `[]const T` are frozen while lent.** Nobody writes the place.
The only exception is a field of a cell type: any holder of `&T` may use
atomic operations on it, and a value read from it is not a fact about its next
value. The other fields of the same struct stay frozen. So an operation on a
cell takes `&AtomicWord`, not `&mut AtomicWord`. A field declared
`guarded_by` is no part of what a `&T` freezes: it is reached only through the
guard of its lock, or an authority that it names, which may write it (#2135). What a pointer or slice inside
it refers to is not part of the field.

**B3. A borrow lasts from its creation to its last use.** Uses of anything
derived from it count. A use in a later turn of a loop counts. The end of the
scope does not. Three borrows have fixed ends:

- a `borrow` argument lasts for the whole call
- the slice of a `for x in s` loop is lent until the loop ends
- a borrow from an authority ends at the latest when the authority is consumed

An authority itself does not end at its last use. A guard is held until it is
consumed.

**B4. `let b = a;` reborrows.** `a` cannot be used until the last use of `b`.
A borrow of one field or element lends only that part.

**B5. Two borrows conflict when their places may overlap and at least one is
exclusive.** Only these are known not to overlap:

1. different constant indices
2. different fields
3. constant ranges that do not overlap
4. the two sides of a split at a shared boundary, `s[0..<k]` and `s[k..<n]`

Everything else is rejected, even when it happens not to overlap.

**B6. One call may not use a place in conflicting ways.** This covers shared,
exclusive and consumed arguments. Passing an owner as `borrow` and `sink` in
one call is a conflict.

**B7. `&T` and `&mut T` cannot be stored** in a field, a global or an array
element. A local variant may carry one. A slice may be stored in a global. A
slice loaded from a global has unknown origin, so using it together with
another borrow is rejected unless both are read-only.

**B8. A shared borrow never becomes a writable one.** A `&T` becomes a `*T`
only by a cast in `unsafe`, and writing through that pointer violates B2. A
`guarded_by` field is the exception of B2: under the guard, or under an
authority that the field names, `guarded_ref` writes
it and lends it as `&mut`, whatever reference reached the struct. The writable
use comes from the guard, not from the `&T`.

**B9. Borrowing the inside of an authority uses the authority.** `region_at`,
`guarded_ref` and the pool record functions follow B1 to B6 like any other
borrow. A guard may be passed to a call while a writable view of what it
protects is live. The call is judged by the places that the callee, or a
function that it calls, accesses: it is refused when one of them may be the
place of the view (B5). So a callee that takes the guard and does not touch
that place is accepted, and one that makes a second view of it is not. The
accesses of functions that call each other are followed until nothing changes.
A function value cannot take a guard, and what an `extern fn` or code inside
`unsafe` does is not followed. Two `region_at` calls with different constant keys give different places,
as two constant indices do (B5). With any other keys they may overlap. A view
that a function returns as `&guarded_ref(g, r.f)` overlaps the field `f` of
every record of that struct under that guard, because nothing shows that two
references are of two records (#2135).

The compiler does not give LLVM `noalias`. The rules protect the program's
meaning and the compiler's own facts, not an optimization.

## 4. Evaluation order

**E1.** Operands and arguments are evaluated from left to right, each to a
value. `&&` and `||` skip the right operand as usual.

**E2.** An assignment `p = e` evaluates the address of `p` first, then `e`,
then stores. The store needs its permission at the store, not before. So
`v.len = next(&v)` is legal. Whatever authority `p` goes through must still be
held at the store.

**E3.** `p op= e` means `p = p op e`, as `SPEC.md` says. So the address of `p`
is evaluated twice, and a call inside it runs twice: `a[next()] += 1` reads one
element and may write another. Each use needs its own permission and bounds.

**E4. A borrow made as an argument is reserved when it is evaluated and
becomes active when the call starts.** While it is reserved, the other
arguments may read the place. They may not write it, borrow it exclusively,
consume it, or release the authority it is derived from.

| Call | Result |
| --- | --- |
| `push(&v, v.len)` | legal; `v.len` is read before the call |
| `push(&v, grow(&v))` | rejected; `grow` borrows `v` exclusively |
| `use2(record_of(owner), drop(owner))` | rejected; the authority is gone |

**Why E4.** The kernel has the first form: a text search finds about 40 calls
that lend a place and name a field of it in the same argument list, almost all
of them `place_take(guard, &c.mutex, c.value)`, which B5 already allows. The
other two are the shapes behind #1747 and #1778. Rejecting the first form as
well would force a temporary for no gain in safety. Allowing the second would
need the reader to know the order in which borrows start.

## 5. Rules for storage and authorities

**S1. Shared storage needs an authority.** A mutable global must be
protected, and the compiler's table of classes is the definition of
protected: a global whose class is `none` is a plain global. `--facts` writes
the class of each global, and the "Classes" table of
[GLOBAL_PROTECTION.md](GLOBAL_PROTECTION.md) says what each one means: atomic,
under a lock, per-CPU, a region or pool, a `Place`, written once, a published
record, and the others there. A plain `let mut` global is banned in every
program, `linux_user/` included. A global that assembly or a debugger must see
is touched only inside `unsafe`.

**S2. What each authority gives.** The compiler derives which types of a
program are authorities, and `--facts` lists them with the reason
(`mints.tsv`; the rule is in SPEC.md, "Making an authority"). This table says
what the kinds permit.

| Authority | Permission |
| --- | --- |
| owner of a value, `region(T)[b, n]`, `RegionSlot` | exclusive, on all of it |
| guard of lock L | exclusive, on the places guarded by L only |
| `RegionPin` | the element is live; shared permission only |
| `RegionHeldView` | the element is live while the pool guard that it was probed under is held (F3); shared permission only |
| `RegionInspection` | the element is live; shared, read only |
| `CpuHere` (from `preempt_off` or a masked handler) | this core's per-CPU element, as in section 6 |
| `MachineStopped` | read any core's data by value; write through `stopped_store` |
| the running process's `ProcessCurrent` | its record is live; see section 9 |
| DMA CPU token, protocol state with `access write` | exclusive, for the CPU |
| DMA device token, protocol `device` state | none for the CPU, except as section 7 says |

Many pins of one element exist by design, so a pin cannot give exclusive
permission. That needs a lock or an owner as well.

**S3. A slot from a pool is uninitialized** at every allocation, whatever the
last holder left there. Reading it, or passing it where an initialized value
is required, is rejected until it is zeroed or every field is written. Code
that means to keep old contents says so in a type or uses `unsafe`. Bytes
given to a user program or a device need their padding initialized too.

**S4. An authority is never duplicated.** Copying, storing or re-making one
that must be unique is a violation. Turning one authority into another by
consuming it needs no mark when types check that they match.

**S5. What protects a record's fields.** Each plain field of a process record
is declared with what protects it. A pipe or a socket is split into one part
that its lock's owner uses and one part that a pin may use. For the first,
`guarded_by(lock)` names a lock in the same record, and `guarded_ref` asks for
its guard (#2135). The parts of a process record that the run lock protects are
`guarded_by(scheduled_process_run_lock)`: they are read and written under a
guard of that lock, or copied with `stopped_read`. The parts that only the
running process or the owner of a record uses, the identity and its own backing,
are `guarded_by(ProcessCurrent[self, phase], ScheduledProcessOwner[self])`:
reached through one of the two, of the record that the reference names.

The offset, the count of operations and the detached mark of an ext2 open file
description are `guarded_by` the lock of their pool, so each read and write of
them asks for that pool's guard.
So are the reference counts, the chain links and the reclaim and cleanup marks
of an ext2 inode record.
And so is the handle of the image record in an address space's backing; its
translation tables and its list of leaf tables carry no clause.
A socket's name, its two options and its mark of a lent port are `guarded_by`
the lock of the object reference counts.

## 6. Per-CPU data

**P1. Plain per-CPU fields are read and written by value.** `store[cpu].f` and
`store[cpu].f = v` are the whole interface. A reference or slice into a plain
per-CPU field is not allowed.

**P2. A cell field of a per-CPU element may be borrowed with `&`** until the
end of the block that supplied the CPU authority.

**P3. A large per-CPU buffer is used in place only through a second, unique
authority**: a linear token taken by an atomic claim on a cell of the same
element, or a `Place`. `ClaimCell(T)` (`kernel/lib/claim_cell.tkb`) is the
kernel's form of it; the crash snapshots and the trace probes use it.

**P4. An interrupt can come between two accesses of a plain per-CPU field.**
Stopping preemption does not stop interrupts. So:

1. A field that only the process switch writes may be read with preemption off.
2. A field that an interrupt function writes itself is accessed with the
   interrupt masked, or is a cell.
3. A function that switches the process from an interrupt takes a value that
   proves that the preempt count was zero.

The compiler asks one question of every access that is not known to be masked:
can an interrupt function reach another access of the same field, where one of
the two writes? If so, it refuses the program. "Reach" follows every call. A
function that is used as a value counts as called.

What an interrupt reaches only behind the proof, a parameter of type
`PreemptCountZero`, is not counted. The interrupted code had no `preempt_off`
block open, so such an access cannot fall into one. This is why (1) holds: the
switch writes the field, and it runs only when no such block is open. The same
argument covers a write by the task and a read by the switch, so the compiler
allows both.

`PreemptCountZero` is a private linear view. `kernel/kernel/cpu_authority.tkb`
makes it in three places:

- `preempt_count_zero_at` reads the count of the interrupted stack. This is
  the one run-time check.
- `preempt_count_zero_of_user` is for a frame that returns to the user. The
  user has no `preempt_off` block of the kernel open.
- `preempt_count_zero_adopt` is for the hook after the switch. The tick had
  the proof, and assembly cannot carry it.

The state of the interrupt mask itself (`irq_pmr` in
`kernel/arch/arm64/boot/cpu.tkb`) cannot be protected by the mask. It is made of
cells, and the reason is written there.

**P5. A mask does not stop an `nmi` function** (#2562). A plain per-CPU field
that an `nmi` function reaches is used by `nmi` functions only, or nobody writes
it. The compiler refuses every other access of the field, masked or not and
with or without the proof, where one of the two writes. The repair is a cell.
Values that must agree go into one cell: an `nmi` function that comes between two
stores cannot wait for the second one, because the writer is the code under it.

The debugger's stop request is such a function. It read the scheduler's two
handles and their live bits. Address, generation and live bit of a handle must
agree, and it could find a new generation beside an old address; the generation
check then refused the handle, and the debugger showed no process. The
scheduler now publishes one word for each of the two processes, the PID plus one
(`ExecutionObservation` in `kernel/kernel/process.tkb`), and the stop request
reads neither. The debugger reads the words when the machine has stopped.

**What P4 and P5 trust.**

- Which functions an interrupt enters: those declared `interrupt`, and the
  parts of an exception entry that has one. The trap function of riscv32 serves
  interrupts and system calls and is not declared so. That kernel has one
  per-CPU field, and only its interrupt path uses it.
- The three places that make the proof, assembly and `extern fn`.
- That a function declared `irq_masking_guard`, `masks_irq` or
  `restores_saved_irq` does what it says.
- That one `nmi` function does not interrupt another. The kernel has one case: the
  stop that is no debug stop runs the same handler as an ordinary interrupt, and
  a debug stop can come on top of it. The handler's plain fields are only read
  while the inner stop lasts, and the inner stop writes them all first.
- The way of an `nmi` interrupt before its handler. `gic_irq_dispatch` is declared
  `interrupt`, and the entry before it reads the current process's live bit and
  generation (`kernel_process_entry_generation`). For the debug stop the answer is
  only the frame's index in the type and decides nothing; the frame goes back as
  it came. `scripts/buildcheck_nmi_entry.py` holds the calls of the dispatch.

**Why.** A `CpuHere` is not unique. An interrupt handler, or a second
`preempt_off` inside the first, makes another one for the same core. A borrow
through either would claim to be exclusive while the other exists. By-value
access needs no exclusivity between statements, and the task cannot move to
another core inside the block. Existing code already prefers this: of about 400
uses of per-CPU globals, 13 borrow, and 4 of those borrow a cell (section 9).

## 7. Devices

**D1. `io` is for device registers only.** Sharing with an interrupt handler or
another core uses a cell or a guard.

**D2. A buffer passes to the device when its CPU authority is consumed**:

- `dma_begin_tx` / `dma_begin_rx`, or
- a protocol transition from a CPU state into a `device` state

That step does the cache work first, then gives a device authority. From then
on the CPU may not write the buffer. The CPU's earlier writes must be ordered
before the write that lets the device find the buffer, such as a ring index,
and that write before the doorbell. The device may start at the first of
these two, not only at the doorbell.

**D3. It comes back when the device authority is consumed**:

- `dma_finish_owned_tx` / `dma_finish_owned_rx`, or
- a protocol transition from a `device` state back to a CPU state

This is allowed only after the device is **observed** to be finished: a
completion for this request, or a confirmed reset or halt. A timeout is not an
observation. Without one the buffer stays with the device for good (the
`Unconfirmed` state). The observation is ordered before the CPU's first read,
and for received data the cache lines are invalidated in between.

**D4. While the device owns a buffer the CPU may read it in two ways**:

- a buffer the device only reads may be read (`access read`), such as a packet
  kept for retransmission
- one element of a buffer the device writes may be copied out through a
  `snapshot` observation, which invalidates its cache lines first. The copy
  may be stale or half written, and it is not a fact about the buffer. The
  observation declares its read order (GitHub issue #2493): `first f` reads the
  field that the device writes last, orders it before the rest, and decides
  from it alone, so the other fields are at least as new as `f`; `unordered`
  promises nothing about the order

**D5. A ring that is never idle changes hands one element at a time.** The
ring as a whole stays with the device. Its descriptors are read by snapshot,
and the packet buffer behind each one has its own owner that follows D2 and D3.

**D6. The page-table walker reads live tables at any time.** An entry in a
live table is written with one indivisible store. It is not reused until the
translation has been invalidated on every core that may hold it.

**D7. Some memory belongs to both sides for a whole session**: the device
reads it while the CPU writes it (a virtqueue's descriptor table and avail
ring, xHCI's table of device contexts). Its state is `device access write`
(GitHub issue #2550). The CPU has no plain read or write there. It stores a
whole element, or pushes an entry and then lets a transition move the index.
The compiler emits the order: the entry is visible, then the index, and the
index is visible before the doorbell. The element that is written must not be
in use by the device; that is trusted.

**Why these points.** They are what the kernel's drivers already do. The fixed
buffers of xHCI and virtio-blk use the built-ins (8 `dma_begin_*` sites). The
rings and packets of virtio-net, GEM and xHCI use protocols. The
generated code already ties the cache work to the state change.

## 8. Facts, and the obligations of `unsafe`

### When a fact ends

**F1.** A fact about a place ends when the place is written, or when an
exclusive borrow of it, or of a place that contains it, is made or passed on.

**F2.** A call ends every fact about places the callee can reach by its
arguments or by authorities it can take.

**F3.** A fact learned under a guard belongs to that acquisition. It ends when
the guard is released. Taking the lock again does not bring it back.

An owner or witness that a function returns while it is lent a guard is such a
fact. So is one that a function receives as a parameter beside a guard: the
function may not use it after it consumes or moves that guard. Neither is a
fact if its type is declared `outlives_guard`: then something else than the lock
keeps it true.

**F4.** Testing a mutable global, a cell or a volatile place gives no fact
about it. Copy it to a local first. Facts about the copy stay true.

**F5.** When a place ends, every fact and borrow derived from it ends.

**F6.** At a join, a fact survives only if it holds on every path. In a loop it
must also hold after the body.

### What `unsafe` must uphold

Even inside `unsafe`, code must not:

1. touch storage that is not live, or go outside its bounds
2. read an uninitialized value
3. make a value its type does not allow, such as a `bool` that is 7
4. cause a data race
5. access a lent place in a way that conflicts with section 3
6. duplicate an authority that must be unique

Obligation 5 applies to raw pointers as well. A pointer derived from a borrow
acts for that borrow: using it is legal while the borrow could be used, and it
keeps the borrow alive. This may be relaxed when a real case shows it is too
strict.

`unsafe { }` says these are met here. `unsafe fn` passes a condition to the
caller, and states it in a comment. No effect says that a function contains
`unsafe`: the compiler lists the functions that reach it (#2137).

`unsafe` is needed to:

- make an authority from nothing
- read or write through a raw pointer, `*T` or `*io T`
- call an `extern fn`
- call a function whose safety depends on its arguments
- do anything that needs it today, such as an unchecked index

It is not needed to make or compare a pointer, to turn one authority into
another when types check it, or to make a token that carries only a duty and
gives no access.

A built-in whose safety depends on its arguments counts as an `unsafe fn`.
Examples are the instructions that change address translation, and cache
invalidation of a caller-supplied range. Each row of the built-in tables of the
compiler states whether its built-in does, and [WORDS.md](../WORDS.md) prints
what the caller must show.

### Table of operations

This covers every operation of the language at 27230cc5. An operation not in
the table is rejected until it is added. "Ends" lists the facts it ends,
besides F5 and F6. In the last column, "now" is what the compiler asks today
and "goal" is the rule.

| Operation | Permission it needs | Ends | `unsafe` |
| --- | --- | --- | --- |
| **Values** | | | |
| literals, `sizeof`, `alignof`, `offsetof`, `static_assert`, `src_loc`, `contains_stable_owner` | none | nothing | no |
| string, `bs"..."`, `embed_file` | none; gives a borrow of read-only storage that is always live | nothing | no |
| integer casts, arithmetic, comparison, `checked_*`, `min`, `max`, `wrapping_*`, `i32_min` | none; operands initialized | nothing | no |
| `&&`, `\|\|`, `if`, `match`, loops | as their parts | as their parts; F6 | no |
| struct, tuple, variant, enum value | moves linear parts in | nothing | no; a literal of a private authority type is a mint (below) |
| `let (a, b) = t`; the payload a `match` arm binds | moves linear parts out | nothing | no |
| a function named as a value | none | nothing | no; an `unsafe fn` cannot become an ordinary pointer |
| `s.len` | none beyond holding `s`; the length is part of the slice value | nothing | no |
| **Places** | | | |
| declare a local without a value | none; the place is uninitialized. A global without a value is zero | nothing | no |
| read a variable, field or element | shared; initialized; in bounds | nothing | no |
| write a variable, field or element | exclusive | facts about it | no |
| copy a whole struct or array | shared on the source, exclusive on the target | facts about the target | no |
| move a linear value | exclusive | the source is no longer initialized | no |
| assignment, `op=` | read and write as above, in the order of E2 and E3 | facts about the target | no |
| index or slice without a proof of bounds | as an element | as an element | now yes, goal yes |
| `&place` as `&T` | shared; initialized | nothing | no |
| `&place` as `&mut T`; slice as `[]T` | exclusive; initialized unless the type says `uninit` | facts about it (F1) | no |
| `a[i..<j]`, header overlay `bytes as &T` | as the borrow it is made from | as that borrow | no |
| `for x in s` | shared on `s` for the loop | nothing | no |
| **Raw pointers** | | | |
| `&x as *T`, an array as a pointer | as `&mut x`; as `&x` when `x` is a cell or is reached through a shared borrow | nothing | no |
| `&T` as `*T` | none; B8 for a write through the pointer | nothing | now yes (#2158), goal yes |
| `&mut T` as `*T`, `p + n`, `p == q` | none | nothing | no |
| computed integer to pointer | none | nothing | now yes, goal yes |
| literal address to `*T` | none | nothing | now no, goal no |
| any address to `*io T`; `*T` to a type with a stricter claim | none | nothing | now yes, goal yes |
| `*p`, `p.f`, `p[i]` for `*T` | the pointee is live, in bounds; shared or exclusive | on a write, facts about everything it may overlap | now yes (#2158, #2137), goal yes |
| `*p`, `p.f` for `*io T` | the address is a device register | nothing; F4 | now yes, goal yes |
| `p[a..<b]`, `raw as &T`, `raw as &mut T`; `&p.f`, `p.f as []T` or `p as []const u8` as a reference or a slice, for `p: *T` | the pointee is live and initialized, and the borrow rules hold | nothing | now yes, goal yes |
| **Calls** | | | |
| direct call; `borrow mut` argument | what the signature says | F1, F2 | no |
| call of an `unsafe fn` | what its comment says | F1, F2 | now yes, goal yes |
| call through a function pointer | as the pointer type says; a function that asks more is not a value (#2236) | every fact about places reachable by arguments or authorities; all moves of its arguments | no; yes through the type `unsafe fn(...)`. An `unsafe fn` cannot become an ordinary pointer |
| `extern fn` | what its declaration says | as an indirect call | now yes, goal yes; it is not a value |
| `return`, `break`, `continue` | no borrow of a local leaves its scope | facts about ended places | no |
| **Authorities** | | | |
| `view V[...]`; literal of a linear, affine or `cpu_authority` type | the writer shows that no other exists | nothing | now yes, goal yes if it gives access to memory (section 5, S2); else no |
| consume an authority (`sink`, release, transition) | the authority; no live borrow from it | every fact and borrow derived from it | no |
| `guarded_ref(g, p)` | `g` holds the lock of `p` | as the borrow it makes; F3 | no |
| `stopped_read`, `stopped_store` | `MachineStopped`. For a `guarded_by` field no guard is asked, and the value may be of an update that the stopping CPU had begun | facts about the target of a store | no |
| `preempt_off (c) { }` | none; gives a CPU authority for the block | at the end, borrows from `c` | no |
| `store[c].f` on per-CPU data | `CpuHere`; section 6 | facts about the field on a write | no |
| `place_take`, `place_put`, `field_take`, `field_put` | exclusive on the place (its guard) | facts about the place; `take` leaves it empty | no |
| `place_is_full`, `place_borrow` | the guard of the place | nothing | no |
| **Regions and pools** | | | |
| `region_of`, `region_table_of` | first claim of the backing, checked at run time in one atomic step | nothing | no |
| `region_of_unlocked` | the same, and the caller shows that nothing else claims at the same time | nothing | yes |
| `region_split`, `region_merge`, `region_count`, `region_release`, `places_*`, `slots_*` | the region | facts about it when it is consumed | no |
| `region_at` | borrow of the region; `&mut` needs it exclusively | F1 | no |
| `region_into_bytes`, `region_bytes_typed` | the region | the target is uninitialized unless zeroed | `region_bytes_typed` to a type with a claim: now yes, goal yes; otherwise no |
| `region_bytes_assume`, `*_unproven` | the caller shows what the name claims | nothing | now yes, goal yes |
| `io_handle_attach` | consumes the byte region of the registers | nothing | no |
| `region_table_lock`, `region_pool_lock`, `region_pool_unlock` | as any lock | F3 at the release | no |
| `region_pool_grow`, `region_pool_shrink`, the pool's counts | the pool guard; growing consumes a region, whose size and address are checked (SPEC.md) | the chunk that leaves the pool | no |
| `region_handle_*`, `region_held_*` words | none; a handle is a number and gives no access | nothing | no |
| `region_alloc` | the pool guard | the slot is uninitialized (S3) | no |
| `region_give`, `region_hold` | the slot, initialized | borrows from the slot | no |
| `region_take`, `region_take_held`, `region_pin` | the pool guard, or the pool's own check | nothing | no |
| `region_probe_held` | the pool guard | nothing; its answer ends at the release of that guard (F3) | no |
| `region_unpin`, `region_retire`, `region_free` | the authority it consumes; no live borrow | facts and borrows from it; the place ends | no |
| `region_slot_record` | the slot; exclusive | F1 | no |
| `region_pin_record`, `region_held_record`, `region_inspection_record` | a pin, a held view, an inspection; shared (S2) | nothing | no |
| `region_slot_at`, `region_pin_at`, `region_inspection_at` | as the record functions of the same authority; they give a raw pointer to an element that is not a struct | nothing | no |
| `region_slot_adopt` | consumes a slot; that it belongs to this pool is checked at run time | borrows from the slot | no |
| `region_slot_abandon`, `region_table_keep`, `places_keep` | the authority; no live borrow. The memory is never used again | facts and borrows from it | no |
| `region_held_view_drop`, `region_inspection_drop` | the authority; no live borrow | borrows from it; the element stays | no |
| `region_pool_next`, `region_pool_holds`, `region_pool_holds_slot`, `region_pool_empty_chunks` | the pool guard; they give numbers and names, not access | nothing | no |
| `region_pool_lock_is_held`, `region_pool_lock_contended_hint` | none; the answer may be old at once | nothing | no |
| `region_slot_zero` | the slot; exclusive; zero is valid for the type | facts about it; all bytes become initialized | no |
| **Memory helpers** | | | |
| `slice_copy(d, s)` | exclusive on `d`, shared on `s`; no overlap, which the compiler checks by B5 | facts about `d` | no |
| overlapping copy (memmove) | exclusive on the whole range | facts about it | not in the language yet; #2135 |
| `slice_eq` | shared on both | nothing | no |
| `zero_fill` | exclusive; zero is valid for the type | facts about it; bytes become initialized | no |
| `assume_init` | the bytes are initialized | nothing | now yes, goal yes |
| **Cells and publication** | | | |
| `atomic_word_*`, `Atomic(T)` load and store | shared on the cell | nothing; F4 | no |
| `atomic_*` on an address | the address is live, aligned and used only atomically | nothing; F4 | now yes, goal yes |
| `publish_begin`, store through the token | exclusive on the payload, against other writers. `publish_begin` writes zero to all of it | facts about the record | no |
| `publish_commit`, `publish_abandon` | the token | the token | no |
| `publish_copy` | shared on the record, exclusive on the copy and on the scratch record | facts about the copy and the scratch record | no |
| `signal_fence` | none; orders accesses against a handler on this core | nothing | no |
| **Devices** | | | |
| `io struct` register, `IoHandle` read and write | the handle, or the declared register block | nothing; F4 | no |
| `dma_publish`, `dma_consume` | none; orders memory against a device | nothing | no |
| `dma_prepare_tx(p, n)` | the range is live | nothing | now yes, goal yes |
| `dma_prepare_rx(p, n)`, `dma_finish_rx(p, n)` | exclusive on whole cache lines | facts about the range | now yes, goal yes |
| `dma_begin_*`, `dma_finish_owned_*`, protocol transitions | the token; D2 or D3 | facts and borrows from the consumed token | no; the observation is trusted and limited to named files |
| `P_init`, `P_release` | the whole region, exclusively; the initial state's owner | facts and borrows from the consumed authority | no |
| `P_S_f`, `P_S_set_f`: data that a state's owner carries | the owner; shared or exclusive | `P_S_set_f`: facts about the field | no |
| `dma_cpu_slice`, `P_S_read`, `P_S_write`, `P_S_bytes` | the CPU-side token; shared or exclusive | facts about what is written | no |
| `P_S_store`, `P_S_push`, and the transition with `first`/`last` | the device token; writes elements the device is not using (D7) | facts about what is written | no; that the element is not in use is trusted |
| `dma_device_span`, `P_S_span`, `P_S_span_at`, `dma_span_length` | the device token; no access to the bytes | nothing | no |
| `dma_span_address` | the address leaves the checker | nothing | now yes, goal yes |
| observation (`P_O`) | the device token; no access to the bytes, except for a snapshot (D4) | nothing | no; the function that asks the device is trusted |
| `P_C_value`, `P_C_release` of a snapshot `C` | the copy; its release consumes it and tells the device | the copy ends | no |
| `io_read_span`, `io_write_span`, `io_readv`, `io_writev` | exclusive or shared on the buffer, for the call | facts about a buffer read into | now yes, goal yes |
| `io_span_length`, `io_span_end` | the span; `io_span_end` consumes it and ends its loan of the buffer | borrows from the consumed span | no |
| **Machine** | | | |
| `mrs_*`, `csrr_*`, `read_tp` | none | nothing | no |
| `isb`, `dsb_*`, `fence*`, `wfi`, `interrupt_wait`, `interrupt_notify` | none | nothing | no |
| `tlbi_*`, `sfence_vma*` | none; removing a translation twice is harmless | nothing | no |
| `msr_*`, `csrw_*` that change translation, vectors or the stack | every live place keeps its address | every fact, unless the caller shows otherwise | now yes, goal yes |
| `msr_*`, `csrw_*` that mask or unmask interrupts | none | unmasking ends what P4 relied on | no; `csrw_sstatus` yes, because it also writes the bits of the trap return |
| `smc4`, `hvc4`, `svc5` | what the callee does | as an `extern fn` | now yes, goal yes |
| `vector_table`, `exception_entry`, `exception_restore` | the saved frame belongs to the interrupted context | nothing in that context | trusted generated code |

Two points need more than a cell:

- **`publish_copy` may read while a writer writes.** This is the one read that
  may overlap a plain write. The values read are unknown and are thrown away
  unless the sequence word is the same before and after. Nothing else may read
  a record's payload while a writer may be active.
- **Volatile access to shared memory is not in the table** because it is not
  allowed. `io` on ordinary shared memory gives no order and no indivisibility.

## 9. The rules against the kernel

Counts are from text searches at 27230cc5 and are approximate.

| Pattern | Verdict |
| --- | --- |
| Scheduler and per-CPU state, about 400 uses | legal by value. 9 borrows of plain fields were illegal, 5 in `exception_evidence.tkb` and 4 probe traces in `process.tkb`. Since #2182 their buffers are in a `ClaimCell`, the claim of P3 |
| Spinlock guards, 451 `guarded_ref` | legal. The compiler already refuses two slices of one guarded field in one call |
| Process, pipe, socket and descriptor records | **not legal as written**; see below |
| Page tables, 2 raw accesses in `mmu.tkb` | legal inside `unsafe`. The entry write is a plain 8-byte store and must become an indivisible one (D6) |
| User memory, 7 raw accesses in `user_memory.tkb` | legal inside `unsafe`. User bytes can change at any time, so they are copied once and give no facts |
| Pools and slot reuse, about 26 allocation sites | legal. `region_slot_zero` covers the production records; the others fill the slot or are tests. The compiler checks each (#2139) |
| DMA buffers and rings | legal; section 7 describes them. The compiler orders the writes of the tables and rings that the device reads meanwhile (D7) |
| Atomics, about 1,900 calls | legal. An operation on a cell takes `&` |
| Interrupt handlers | shared cells are legal. Plain per-CPU fields fall under P4. Since #2182 the flags that a tick shares with the code it takes, such as `reschedule_pending`, are cells with relaxed access |
| `slice_copy` within one buffer, about 14 | legal: all have constant ranges that do not overlap |
| Packet headers, 14 functions | legal: the header view is made again after the slice below it was used, mostly for a checksum |
| `syscall_scratch`, 10 functions | legal: each splits one buffer of the call's own slot into parts that do not overlap, or reads what it needs before the next slice |
| A run-lock guard passed beside a writable view it protects, 9 calls | legal (B9): their callees do not access the place of the view |
| Raw pointer parameters, 188 | legal; each access through one needs `unsafe` |

### Records reached through a pin or a witness

This is the one pattern the rules make impossible as the kernel writes it.
Every pool record function returns `&mut` to the whole record, although
several holders can have one at once:

- **Pipes and sockets** (`pipe.tkb`, `net/tcp.tkb`). Split since #2135: the
  pool record holds the lock, the words read with no lock and, for a socket,
  the frame links; `pipe_of` and `tcp_connection_of` give `&mut` to the rest.
  The record functions still return `&mut` to the whole record, so a taker or
  a reader of a word forms a short one while the holder has its own (S2).
- **Processes** (`process.tkb`). The running process reaches its record with
  no lock (`scheduled_process_record_current`), while another core holds the
  run lock and `&mut` to the same record.

About 200 calls take a record from a pin or held view, and about 380 use the
four main process record functions. Eight record types are pinned.

It is not only a matter of form. `kernel_process_is_child` read `has_parent`
and then `orphaned` of its own record with no lock, while
`kernel_process_orphan_children` on another core clears the first and then sets
the second. A reader between them saw neither, and an exiting child was then
handled as process 1. It reads the pair under the run lock since #2181; its
comment lists the reads of the pair that still take no lock, and why.

What the rules already fix: a pin or witness gives `&T` (S2), cells are used
through it, and `&mut` covers only what a lock or an owner protects. What is
**open** is how a program writes down which lock or owner protects each plain
field of a record whose lock lies elsewhere. `guarded_by` can name a global lock
or a lock in the same record, and a guard's type can say which lock of which
record it holds, `guards(Pipe.lock)`. See section 11.

## 10. What is enforced today

"Enforced" means the compiler checks the rule by design. Open compiler defects
still let some programs through; they are in the issue tracker, not here.

"Today" was checked with small programs compiled at 27230cc5.

| Rule | Today | Enforced by |
| --- | --- | --- |
| B1, B2 exclusive and frozen borrows | enforced for references and slices, also where the two places only may overlap: `two(&p, &p)`, `two(&rows[i], &rows[j])` and a write while lent are rejected. Not for a raw pointer made from the place | `lib/ir_borrow.ml` ([BORROW_LIST.md](BORROW_LIST.md)); the rest #2135 |
| B2 cells through `&T` | enforced: `&p.word` through `&P` is accepted for a cell and for a struct of cells only, and refused for any other field. `LockedCell` writes its value through `&` and the guard (`guarded_by`). The other types that keep a plain value beside a cell (`SetOnce`, `StopCell`, `BootOnce`, `InitOnce`) still take `&mut` where they write the value | #2135 |
| B3, B4 length of a borrow, reborrow | enforced as B1 and B2 are. A use after the owner was consumed, got another value or left its scope is rejected, on every path and in every turn of a loop. A borrow of a local that is returned, stored outside the function or used after the local's scope is rejected (F5), and so is what a `borrow` parameter lent when it is stored | `lib/ir_borrow.ml`; the rest #2135 |
| B5, B6 what may overlap, conflicts in a call | enforced: only the four forms count as apart. For form 4 both sides are cut at one value of `k`, also across the turns of a loop | `lib/ir_borrow.ml`; Alcotest group `ir-borrow` |
| B7 no stored references | enforced for fields, globals, array elements and tuples. A slice from a mutable global that holds a slice, also one inside a value copied from it, is not used beside another borrow unless both are read-only | - |
| B8 no write through a shared borrow | enforced outside `unsafe`: a `&T` becomes a `*T` only by a written cast in `unsafe`, and a write through a `*T` needs `unsafe`. Inside `unsafe` a write through a pointer made from `&T` is not refused. A string literal is a `*u8` without a mark, so there only the write is marked | `lib/types.ml`, `lib/type_inf.ml`, Alcotest groups `shared-to-raw` and `raw-write`; a pointer type that only reads #2583 |
| B9 `region_at`, `guarded_ref`, records | partly: two `&mut` to one slot or pin, and two writable slices from one `borrow` through `P_S_bytes` or `dma_cpu_slice`, are rejected unless a form of B5 shows them apart; so are two results of a function that returns `&guarded_ref(g, r.f)`, also for two records, and beside one an access to `q.f` through any reference and a call that accesses it under the guard. A guard given to a call while a view of a guarded field is live compiles, if the call does not borrow the record too and does not access that field, as B9 says | #2135 |
| E1, E2, E3 order | holds in the generated code: an indexed place evaluates its base, then the index, then the assigned value. The bounds check of `base[i] = e` runs after `e`, on the base and the index already evaluated. The initialization, ownership, handle and lock checks walk the operands in this order (`Ast.operands`) and judge each when its operation runs (#2256) | code generation; `linux_user/index_base_order`; Alcotest group `operand-order` |
| E4 reserved arguments | partly: consuming the owner, guard or witness that an earlier argument depends on is rejected, and so is a write or a second exclusive borrow of a place that may overlap: `put(&v, set(&v, 6))` | `lib/ir_borrow.ml`; the rest #2135, #2136 |
| S1 no plain globals | enforced in every program that the `takibi` command compiles, with no flag to turn it off: a mutable global whose class is `none`, or a `scratch` one without `owned_by`, is refused unless every use of it is inside `unsafe`. One kernel global has that form, `address_space_backing_root0`, and a build check refuses another. The compiler's own unit tests meet it too, except those that test/plain_global_tests.tsv names, a list that only shrinks and is emptied with the syntax edition (#1009) | #2551 |
| S2 permission of each authority | not enforced: all give `&mut` | #2135; notation open |
| S3 reused slots | enforced for the fields of a slot ([INIT_LIST.md](INIT_LIST.md)). Its padding is not followed | `lib/ir_init.ml`; Alcotest group `slot-init` |
| S4 no duplicates | enforced after the mint. A second mint of the same authority needs `unsafe`, whose author shows that no other exists | `lib/ir_mint.ml`; Alcotest group `mint` |
| no data race, in the region library itself | enforced for the slot words of a pool, which `region_unpin` and `region_retire` change without the pool's lock: every access is an acquire load, a release store or a compare-exchange, and the accessor that gives a plain pointer takes a header index only (`{0..<3}`). With 32-bit words a slot's generation is a word of its own with plain accesses: it is written only under the lock, to a Free slot, and read under the lock, under a pin or with the machine stopped (`kernel/models/PoolGeneration.tla`). The first-chunk word is published with a release store, for the walk that takes no lock. The pool itself is lent shared (#2137), so its two words, the first chunk and the last generation, are written by atomic stores only, under the lock. `region_pool_lock_contended_hint` still reads the lock word plainly, as a count's hint that decides nothing | trusted; #2229, #953, #2421 |
| P1, P2 per-CPU by value | enforced: a borrow of a plain field is rejected, in every form and inside `unsafe`; a cell is lent with `&` and not after its block. What a guard gives is not looked at (P3) | `lib/ir_per_cpu.ml`, `lib/ir_borrow.ml`; Alcotest group `per-cpu-borrow` |
| P4 fields shared with a handler | enforced: an access that is not known to be masked is refused when an interrupt function reaches another access of the field and one of the two writes. What is behind the proof `PreemptCountZero` is not counted. Both kernels have 326 accesses to plain fields and none is refused (`--facts percpu.tsv`). Section 6 lists what is trusted | `lib/ir_per_cpu.ml`; Alcotest group `per-cpu-interrupt` |
| P5 fields shared with an `nmi` function | enforced: an access by other code is refused, masked or not, when a function that declares `nmi` reaches another access of the field and one of the two writes. Section 6 lists what is trusted | `lib/ir_per_cpu.ml`; Alcotest group `per-cpu-interrupt` |
| D1 `io` only for registers | an `io` type protects nothing, so S1 refuses the global where S1 is enforced | #2138 |
| D2 to D5 and D7 hand-over | enforced for `dma_fixed` records and device protocols. Whether a completion is real is trusted. Writes: a table or ring in a `device access write` state has no plain write, and the compiler emits the order; that the element is not in use by the device is trusted. Reads: a snapshot without a declared order does not compile, and the compiler emits the order; that the declared field is the one written last, and that `unordered` is true, is trusted | trusted |
| D6 page-table entries | trusted code | trusted |
| F1, F2 facts and writes | enforced for ranges, nonzero divisors, slice minimum lengths, `i < s.len` facts, lock identities of an indexed place and scratch selectors: a name whose address the function takes, or a mutable global, keeps none of them. A `borrow mut` call has neither an `&` nor an assignment, so it also ends the lock identities that read the owner it is lent. The rule is per function and by name, not by the borrow | #2136 |
| F3 facts under a guard | a range, nonzero or variant fact about a guarded place is not kept at all; one about a copy is about the copy. References, slices and what was proved about their bounds, `Place::Empty`, a result tied to the guard by its signature (`-> V[l] @ l`), scratch data of an ended slot and the answer of `region_probe_held` end with the guard. So does an owner or witness that a function makes under a lent guard, unless its type is declared `outlives_guard`, and a function that ends a guard it receives may not use such an owner or witness parameter afterwards. A witness that a function returns beside a guard ends with that guard once the caller takes the two apart; other forms of that result are refused (#2831). Trusted: that declaration, and that a function which is lent a guard does not give the lock up inside | `lib/ir_borrow.ml` |
| F4 globals and cells | enforced: neither gives a fact | - |
| uninitialized reads of locals | enforced, also through `&T` and a cast to `*T` | - |
| `unsafe` for a reference or a slice made through a raw pointer | enforced | - |
| `unsafe` for a write through `*T` or `*io T` | enforced | - |
| `unsafe` for a read through `*T` or `*io T` | enforced | `lib/ir_raw_read.ml`; Alcotest group `raw-read` |
| `unsafe` for a call of an `extern fn` | enforced | - |
| `unsafe` for making an authority | enforced for the types that the compiler derives (SPEC.md, "Making an authority"). Not seen: a value that only stands beside an `unsafe` as a witness, and an address that reaches one through a function that takes a number. Generated code is not asked | `lib/ir_mint.ml`; Alcotest group `mint`; `--facts mints.tsv` |
| `unsafe fn` | enforced for each direct call and each call through a value. Which functions of the kernel must be one is a judgment that the compiler does not make; the functions of the kernel that take a raw pointer or a bare address were read and judged once, except those that take literal text; a bare address has no type that could show one that was missed | Alcotest group `unsafe-fn`; `scripts/check_raw_parameters.py` for a new raw pointer parameter; #2137 |
| `unsafe` for built-ins that depend on their arguments | enforced. That a built-in without a condition is safe for every argument is reviewed, not checked | `lib/builtin_safety.ml`; Alcotest group `unsafe-fn` |

The common IR (#2133) must be able to express every row of the operation
table, and the reference interpreter (#2134) checks programs against this
document. If the interpreter shows that an accepted program breaks a rule,
either the program is a compiler defect or this document is wrong. Correct the
document first when it is.

## 11. Questions

Settled while writing:

| Question | Answer |
| --- | --- |
| How far may per-CPU contents be borrowed? | Only cells, with `&` (section 6) |
| What if a call lends a place and also reads it? | Reads are fine, everything else is rejected (E4) |
| When does a local `&mut` end? | At its last use (B3). Takibi runs no code at the end of a scope, so nothing hidden can use a borrow later |
| When does a DMA buffer change hands? | When its token is consumed (D2, D3) |

Open:

- **The notation for a guard of a lock in another record than the data.** A guard of a lock in the
  same record is `guards(S.lock)` at its type. That each field is declared,
  and that pipes and sockets are split, is decided (#2135). A field beside its
  lock is declared `guarded_by(lock)`; until its record uses that, the field is
  the programmer's duty.
