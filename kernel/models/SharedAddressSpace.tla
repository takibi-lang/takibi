------------------------- MODULE SharedAddressSpace -------------------------
(***************************************************************************)
(* GitHub issue #2372: one page of an address space that two threads use   *)
(* at once, each on its own CPU. Each may touch the page, write it, unmap  *)
(* it and map it again, in any order. The descriptor starts copy-on-write, *)
(* and its frame has a second user, another address space after a fork.    *)
(*                                                                         *)
(* The maps lock (address_space_hold) covers the table of maps and the     *)
(* descriptors. A user access takes no lock: it goes by what its CPU has   *)
(* in its TLB, and faults when that does not allow it. A page that comes   *)
(* from a file is read before the lock is taken, so what the fault saw may *)
(* be gone by then; an anonymous page is the same with fewer               *)
(* interleavings. Changing a descriptor that is in use clears it, then     *)
(* invalidates every TLB, then stores the new one (mmu_pte_replace).       *)
(*                                                                         *)
(* What holds:                                                             *)
(*   TlbOk         no TLB names a frame that nothing owns: a stale access  *)
(*                 would reach a frame that someone else got since.        *)
(*   MappedOk      a descriptor belongs to a map that is there.            *)
(*   LastWriteOk   the page holds the last value a thread wrote, or zero   *)
(*                 when nothing was written since it was mapped.           *)
(*   NoLeak        with no operation under way, a frame has as many users  *)
(*                 as there are descriptors for it.                        *)
(*                                                                         *)
(* Controls: nolock runs the same steps without the lock, and two copies   *)
(* of one page lose a write. norecheck installs the page a fault prepared  *)
(* without looking again. freefirst gives the frame back before the TLBs   *)
(* are invalidated.                                                        *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    LOCKED,      \* a change of the maps takes the lock
    \* @type: Bool;
    RECHECK,     \* the install looks at the map and the descriptor again
    \* @type: Bool;
    TLBI_FIRST   \* the TLBs are invalidated before the frame is given back

Threads == {1, 2}
Frames == 1 .. 3
MAXW == 3        \* writes, in all (finite state)

VARIABLES
    \* @type: Bool;
    map,         \* the table of maps has the page
    \* @type: Int;
    pte,         \* the frame the descriptor names; 0 when it is empty
    \* @type: Bool;
    cow,         \* the descriptor is read-only because its frame is shared
    \* @type: Int -> Int;
    refs,        \* the users of a frame; 0 when it is free
    \* @type: Int -> Int;
    data,        \* what a frame holds
    \* @type: Int -> Int;
    tlb,         \* per CPU, the frame its TLB names; 0 when it has none
    \* @type: Int -> Bool;
    tlbw,        \* per CPU, whether that entry allows a write
    \* @type: Int;
    lock,        \* the thread that holds the maps lock; 0 when it is free
    \* @type: Int -> Str;
    pc,
    \* @type: Int -> Int;
    fresh,       \* per thread, the frame it prepared
    \* @type: Int -> Int;
    old,         \* per thread, the frame it took the descriptor from
    \* @type: Int;
    writes,      \* how many values were written (ghost)
    \* @type: Int;
    expect       \* the value the page has to hold (ghost)

vars == <<map, pte, cow, refs, data, tlb, tlbw, lock, pc, fresh, old, writes, expect>>
page == <<map, pte, cow>>
\* @type: <<Int -> Int, Int -> Int>>;
mem == <<refs, data>>
tlbs == <<tlb, tlbw>>
\* @type: <<Int, Int>>;
ghost == <<writes, expect>>
\* @type: <<Int -> Int, Int -> Int>>;
own == <<fresh, old>>

Init ==
    /\ map = TRUE /\ pte = 1 /\ cow = TRUE
    /\ refs = [f \in Frames |-> IF f = 1 THEN 2 ELSE 0]
    /\ data = [f \in Frames |-> 0]
    /\ tlb = [t \in Threads |-> 0] /\ tlbw = [t \in Threads |-> FALSE]
    /\ lock = 0
    /\ pc = [t \in Threads |-> "idle"]
    /\ fresh = [t \in Threads |-> 0] /\ old = [t \in Threads |-> 0]
    /\ writes = 0 /\ expect = 0

Go(t, to) == pc' = [pc EXCEPT ![t] = to]

CanTake == LOCKED => lock = 0
Take(t) == lock' = IF LOCKED THEN t ELSE lock
Drop == lock' = IF LOCKED THEN 0 ELSE lock

----------------------------------------------------------------------------
(* The access, by the thread or by the kernel's copy for it.               *)

\* The CPU walks the table when its TLB has nothing for the page.
Walk(t) ==
    /\ tlb[t] = 0 /\ pte # 0
    /\ tlb' = [tlb EXCEPT ![t] = pte]
    /\ tlbw' = [tlbw EXCEPT ![t] = ~cow]
    /\ UNCHANGED <<page, mem, lock, pc, own, ghost>>

Write(t) ==
    /\ pc[t] = "idle" /\ tlb[t] # 0 /\ tlbw[t] /\ writes < MAXW
    /\ writes' = writes + 1
    /\ data' = [data EXCEPT ![tlb[t]] = writes + 1]
    \* A write that goes by a descriptor already cleared is one the unmap
    \* came after; the page it was in is gone.
    /\ expect' = IF pte = tlb[t] THEN writes + 1 ELSE expect
    /\ UNCHANGED <<page, refs, tlbs, lock, pc, own>>

\* A page that is not there: its content is prepared with no lock held.
FaultMissing(t) ==
    /\ pc[t] = "idle" /\ pte = 0 /\ map
    /\ \E f \in Frames :
        /\ refs[f] = 0
        /\ refs' = [refs EXCEPT ![f] = 1]
        /\ data' = [data EXCEPT ![f] = 0]
        /\ fresh' = [fresh EXCEPT ![t] = f]
    /\ Go(t, "install")
    /\ UNCHANGED <<page, tlbs, lock, old, ghost>>

\* One hold of the lock. The page goes back when it is not wanted any more.
Install(t) ==
    /\ pc[t] = "install" /\ CanTake
    /\ IF RECHECK => (map /\ pte = 0)
          THEN /\ pte' = fresh[t] /\ cow' = FALSE /\ UNCHANGED refs
          ELSE /\ refs' = [refs EXCEPT ![fresh[t]] = 0] /\ UNCHANGED <<pte, cow>>
    /\ fresh' = [fresh EXCEPT ![t] = 0]
    /\ Go(t, "idle")
    /\ UNCHANGED <<map, data, tlbs, lock, old, ghost>>

----------------------------------------------------------------------------
(* A write to a copy-on-write page: the lock from the look at the          *)
(* descriptor to the release of the old frame.                             *)

CowCopy(t) ==
    /\ pc[t] = "idle" /\ CanTake /\ pte # 0 /\ cow
    /\ Take(t)
    /\ \E f \in Frames :
        /\ refs[f] = 0
        /\ refs' = [refs EXCEPT ![f] = 1]
        /\ data' = [data EXCEPT ![f] = data[pte]]
        /\ fresh' = [fresh EXCEPT ![t] = f]
    /\ old' = [old EXCEPT ![t] = pte]
    /\ Go(t, "cowbreak")
    /\ UNCHANGED <<page, tlbs, ghost>>

CowBreak(t) ==
    /\ pc[t] = "cowbreak"
    /\ pte' = 0
    /\ Go(t, "cowtlbi")
    /\ UNCHANGED <<map, cow, mem, tlbs, lock, own, ghost>>

CowInvalidate(t) ==
    /\ pc[t] = "cowtlbi"
    /\ tlb' = [u \in Threads |-> 0]
    /\ Go(t, "cowmake")
    /\ UNCHANGED <<page, mem, tlbw, lock, own, ghost>>

CowMake(t) ==
    /\ pc[t] = "cowmake"
    /\ pte' = fresh[t] /\ cow' = FALSE
    /\ refs' = [refs EXCEPT ![old[t]] = @ - 1]
    /\ fresh' = [fresh EXCEPT ![t] = 0] /\ old' = [old EXCEPT ![t] = 0]
    /\ Drop
    /\ Go(t, "idle")
    /\ UNCHANGED <<map, data, tlbs, ghost>>

----------------------------------------------------------------------------
(* munmap: the map, the descriptor, the TLBs, the frame.                   *)

UnmapClear(t) ==
    /\ pc[t] = "idle" /\ CanTake /\ map
    /\ Take(t)
    /\ map' = FALSE /\ pte' = 0 /\ cow' = FALSE
    /\ old' = [old EXCEPT ![t] = pte]
    /\ expect' = 0
    /\ Go(t, IF TLBI_FIRST THEN "untlbi" ELSE "unfree")
    /\ UNCHANGED <<mem, tlbs, fresh, writes>>

UnmapInvalidate(t) ==
    /\ pc[t] = "untlbi"
    /\ tlb' = [u \in Threads |-> 0]
    /\ Go(t, IF TLBI_FIRST THEN "unfree" ELSE "undone")
    /\ UNCHANGED <<page, mem, tlbw, lock, own, ghost>>

UnmapFree(t) ==
    /\ pc[t] = "unfree"
    /\ refs' = IF old[t] = 0 THEN refs ELSE [refs EXCEPT ![old[t]] = @ - 1]
    /\ old' = [old EXCEPT ![t] = 0]
    /\ Go(t, IF TLBI_FIRST THEN "undone" ELSE "untlbi")
    /\ UNCHANGED <<page, data, tlbs, lock, fresh, ghost>>

UnmapDone(t) ==
    /\ pc[t] = "undone"
    /\ Drop
    /\ Go(t, "idle")
    /\ UNCHANGED <<page, mem, tlbs, own, ghost>>

\* mmap of the page again, one hold.
MapAgain(t) ==
    /\ pc[t] = "idle" /\ CanTake /\ ~map
    /\ map' = TRUE
    /\ UNCHANGED <<pte, cow, mem, tlbs, lock, pc, own, ghost>>

Next ==
    \E t \in Threads :
        \/ Walk(t) \/ Write(t) \/ FaultMissing(t) \/ Install(t)
        \/ CowCopy(t) \/ CowBreak(t) \/ CowInvalidate(t) \/ CowMake(t)
        \/ UnmapClear(t) \/ UnmapInvalidate(t) \/ UnmapFree(t) \/ UnmapDone(t)
        \/ MapAgain(t)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ pte \in 0 .. 3 /\ lock \in 0 .. 2
    /\ \A f \in Frames : refs[f] \in 0 .. 3 /\ data[f] \in 0 .. MAXW
    /\ \A t \in Threads : tlb[t] \in 0 .. 3 /\ fresh[t] \in 0 .. 3 /\ old[t] \in 0 .. 3
    /\ writes \in 0 .. MAXW /\ expect \in 0 .. MAXW

TlbOk == \A t \in Threads : tlb[t] # 0 => refs[tlb[t]] > 0

MappedOk == pte # 0 => map

LastWriteOk == pte # 0 => data[pte] = expect

NoLeak ==
    (\A t \in Threads : pc[t] = "idle") =>
        \A f \in Frames :
            refs[f] = (IF pte = f THEN 1 ELSE 0) + (IF f = 1 THEN 1 ELSE 0)

Safety == TypeOK /\ TlbOk /\ MappedOk /\ LastWriteOk /\ NoLeak

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(locked, recheck, tlbifirst) ==
    LOCKED = locked /\ RECHECK = recheck /\ TLBI_FIRST = tlbifirst

CInitFixed == CInitBase(TRUE, TRUE, TRUE)
CInitNoLock == CInitBase(FALSE, TRUE, TRUE)
CInitNoRecheck == CInitBase(TRUE, FALSE, TRUE)
CInitFreeFirst == CInitBase(TRUE, TRUE, FALSE)

=============================================================================
