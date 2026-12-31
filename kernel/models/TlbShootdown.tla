--------------------------- MODULE TlbShootdown ----------------------------
(***************************************************************************)
(* GitHub issue #2738: a remote TLB flush that the other CPUs serve in an  *)
(* interrupt, as AMD64 does it, under `cli` masking (maintainer decision   *)
(* on GitHub issue #2703). A CPU asks every other CPU and waits for each   *)
(* to acknowledge. A CPU serves a request only while its interrupts are    *)
(* open, so two waits with interrupts masked can wait for each other: a    *)
(* lock waiter for the holder that wants its answer, or two senders for    *)
(* each other. arm64 broadcasts the invalidation in hardware.              *)
(*                                                                         *)
(* Three CPUs. Each runs one operation, a known place of the issue:        *)
(*   fault    a user page fault that copies a page. The hardware enters it *)
(*            masked; it takes the maps lock, breaks the descriptor,       *)
(*            flushes, makes the new one and frees the old frame.          *)
(*   deliver  a signal delivered at a return to user, which the return     *)
(*            hook enters masked. It takes the maps lock to read user      *)
(*            memory or to write the frame, and the write may copy a page; *)
(*            before #2738 it did so masked.                               *)
(*   grow     the stack growth for a signal frame on the system call path, *)
(*            which runs open and, before #2738, masked itself around the  *)
(*            maps lock.                                                   *)
(*   release  the release of a kernel stack: the run lock (which also      *)
(*            stands for the spare-stack lock; both mask), the unmap and   *)
(*            the flush. Its caller was entered masked.                    *)
(*   reap     the teardown of a dead process's address space, at a switch  *)
(*            completion, which is entered masked.                         *)
(*   sched    a taker of the run lock that flushes nothing.                *)
(*                                                                         *)
(* A TLB may name a mapping from the start, and a CPU loads a new user     *)
(* frame at any time.                                                      *)
(*                                                                         *)
(* What holds:                                                             *)
(*   no deadlock: every started operation ends.                            *)
(*   TlbOk    no TLB names a user frame that was given back.               *)
(*   StackOk  no TLB names a stack that was given back. A stack's address  *)
(*            is its pages', so this is also why the address is not used   *)
(*            again too early.                                             *)
(*   RootOk   no TLB names a page of a dead address space given back.      *)
(*                                                                         *)
(* `fixed` is the form each place takes, and `localreap` is the other form *)
(* of the reap. Each control is one step away from them: the place as it   *)
(* was or is, or a premise of its form that does not hold. maskedfault is  *)
(* the fault before #2738.                                                 *)
(*                                                                         *)
(* Left out: the world stop, the local flush's instruction order, how      *)
(* requests are queued, and a switch of the task in the middle of an       *)
(* operation.                                                              *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    FAULT_OPENS,     \* the fault opens interrupts before the maps lock
    \* @type: Bool;
    DELIVER_OPENS,   \* the delivery opens them before the maps lock
    \* @type: Bool;
    GROW_MASKS,      \* the growth masks around the maps lock
    \* @type: Bool;
    FLUSH_LOCKED,    \* the stack's flush is sent under the run lock
    \* @type: Bool;
    RELEASER_OPENS,  \* the stack's flush is sent with interrupts open
    \* @type: Bool;
    REAP_OPENS,      \* the reap's flush is sent with interrupts open
    \* @type: Bool;
    REAP_LOCAL,      \* the reap asks nobody: no CPU has the root loaded
    \* @type: Bool;
    ROOT_LOADED,     \* another CPU still has the dead root loaded
    \* @type: Bool;
    HANDLER_FREE,    \* the flush handler takes no lock
    \* @type: Bool;
    FRAME_AFTER_ACK, \* a user frame is given back after every answer
    \* @type: Bool;
    STACK_AFTER_ACK  \* a kernel stack is given back after every answer

CPUs == {1, 2, 3}
OPS == 1            \* operations of one CPU (finite state)
MAXGEN == 4         \* user frames: the first and one per possible copy

VARIABLES
    \* @type: Int -> Str;
    pc,
    \* @type: Int -> Bool;
    masked,         \* interrupts masked at this CPU
    \* @type: Int -> Int;
    left,           \* operations this CPU may still start
    \* @type: Int;
    maps,           \* the CPU that holds the maps lock; 0 when it is free
    \* @type: Int;
    run,            \* the CPU that holds the run lock; 0 when it is free
    \* @type: Int -> Set(Int);
    owe,            \* per sender, the CPUs that have not answered
    \* @type: Int;
    pte,            \* the user frame the descriptor names; 0 while broken
    \* @type: Int;
    frames,         \* the newest user frame
    \* @type: Set(Int);
    freed,          \* user frames given back
    \* @type: Int -> Int;
    tlb,            \* per CPU, the user frame its TLB names; 0 when none
    \* @type: Set(Int);
    stacks,         \* the CPUs whose released stack was given back
    \* @type: Int -> Set(Int);
    stlb,           \* per CPU, the stacks its TLB names
    \* @type: Set(Int);
    roots,          \* the CPUs whose reaped root was given back
    \* @type: Int -> Set(Int);
    rtlb            \* per CPU, the dead roots its TLB names

vars == <<pc, masked, left, maps, run, owe, pte, frames, freed, tlb, stacks,
          stlb, roots, rtlb>>
page == <<pte, frames, freed>>
\* @type: <<Set(Int), Set(Int)>>;
given == <<stacks, roots>>
\* @type: <<Int -> Int, Int -> Set(Int), Int -> Set(Int)>>;
tlbs == <<tlb, stlb, rtlb>>

Init ==
    /\ pc = [c \in CPUs |-> "idle"]
    /\ masked = [c \in CPUs |-> FALSE]
    /\ left = [c \in CPUs |-> OPS]
    /\ maps = 0 /\ run = 0
    /\ owe = [c \in CPUs |-> {}]
    /\ pte = 1 /\ frames = 1 /\ freed = {}
    /\ tlb = [c \in CPUs |-> 1]
    /\ stacks = {}
    /\ stlb = [c \in CPUs |-> CPUs]
    /\ roots = {}
    /\ rtlb = [c \in CPUs |-> IF ROOT_LOADED THEN CPUs \ {c} ELSE {}]

Go(c, to) == pc' = [pc EXCEPT ![c] = to]
Mask(c, on) == masked' = [masked EXCEPT ![c] = on]
\* An operation starts where interrupts are open; `entry` is what its entry
\* leaves.
Start(c, to, entry) ==
    /\ pc[c] = "idle" /\ left[c] > 0
    /\ left' = [left EXCEPT ![c] = @ - 1]
    /\ Mask(c, entry)
    /\ Go(c, to)
    /\ UNCHANGED <<maps, run, owe, page, given, tlbs>>
Done(c) ==
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")

----------------------------------------------------------------------------
(* The TLB and the flush.                                                  *)

Walk(c) ==
    /\ tlb[c] = 0 /\ pte # 0
    /\ tlb' = [tlb EXCEPT ![c] = pte]
    /\ UNCHANGED <<pc, masked, left, maps, run, owe, page, given, stlb, rtlb>>

\* A whole flush of one CPU's TLB.
Flush(c) ==
    /\ tlb' = [tlb EXCEPT ![c] = 0]
    /\ stlb' = [stlb EXCEPT ![c] = {}]
    /\ rtlb' = [rtlb EXCEPT ![c] = {}]

\* The interrupt at CPU t: a whole flush and the acknowledgement. A handler
\* that takes the maps lock can run only while it is free.
Serve(t) ==
    /\ ~masked[t]
    /\ \E s \in CPUs :
        /\ t \in owe[s]
        /\ HANDLER_FREE \/ maps = 0
        /\ owe' = [owe EXCEPT ![s] = @ \ {t}]
    /\ Flush(t)
    /\ UNCHANGED <<pc, masked, left, maps, run, page, given>>

----------------------------------------------------------------------------
(* The user page fault, and the copy that a delivery may make too: both    *)
(* hold the maps lock.                                                     *)

FaultEnter(c) == Start(c, "fopen", TRUE)

FaultOpen(c) ==
    /\ pc[c] = "fopen"
    /\ Mask(c, ~FAULT_OPENS)
    /\ Go(c, "ftake")
    /\ UNCHANGED <<left, maps, run, owe, page, given, tlbs>>

FaultTake(c) ==
    /\ pc[c] = "ftake" /\ maps = 0
    /\ maps' = c
    /\ Go(c, "copy")
    /\ UNCHANGED <<masked, left, run, owe, page, given, tlbs>>

\* Break, flush, make: the local flush and the requests are one step.
CopyFlush(c) ==
    /\ pc[c] = "copy"
    /\ pte' = 0
    /\ Flush(c)
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ freed' = IF FRAME_AFTER_ACK THEN freed ELSE freed \union {pte}
    /\ Go(c, "cwait")
    /\ UNCHANGED <<masked, left, maps, run, frames, given>>

CopyDone(c) ==
    /\ pc[c] = "cwait" /\ owe[c] = {}
    /\ frames' = frames + 1
    /\ pte' = frames + 1
    \* The frame that the break took is the newest one made before this.
    /\ freed' = freed \union {frames}
    /\ maps' = 0
    /\ Done(c)
    /\ UNCHANGED <<left, run, owe, given, tlbs>>

----------------------------------------------------------------------------
(* A signal delivered at a return to user.                                 *)

DeliverEnter(c) == Start(c, "dopen", TRUE)

DeliverOpen(c) ==
    /\ pc[c] = "dopen"
    /\ Mask(c, ~DELIVER_OPENS)
    /\ Go(c, "dtake")
    /\ UNCHANGED <<left, maps, run, owe, page, given, tlbs>>

DeliverTake(c) ==
    /\ pc[c] = "dtake" /\ maps = 0
    /\ maps' = c
    /\ Go(c, "dhold")
    /\ UNCHANGED <<masked, left, run, owe, page, given, tlbs>>

\* The write meets a page that is shared, and copies it.
DeliverCopies(c) ==
    /\ pc[c] = "dhold"
    /\ Go(c, "copy")
    /\ UNCHANGED <<masked, left, maps, run, owe, page, given, tlbs>>

\* A read, or a page that was absent: nothing to flush.
DeliverDone(c) ==
    /\ pc[c] = "dhold"
    /\ maps' = 0
    /\ Done(c)
    /\ UNCHANGED <<left, run, owe, page, given, tlbs>>

----------------------------------------------------------------------------
(* The stack growth for a signal frame on the system call path.            *)

GrowEnter(c) == Start(c, "gmask", FALSE)

GrowMask(c) ==
    /\ pc[c] = "gmask"
    /\ Mask(c, GROW_MASKS)
    /\ Go(c, "gtake")
    /\ UNCHANGED <<left, maps, run, owe, page, given, tlbs>>

GrowTake(c) ==
    /\ pc[c] = "gtake" /\ maps = 0
    /\ maps' = c
    /\ Go(c, "ghold")
    /\ UNCHANGED <<masked, left, run, owe, page, given, tlbs>>

GrowDone(c) ==
    /\ pc[c] = "ghold"
    /\ maps' = 0
    /\ Done(c)
    /\ UNCHANGED <<left, run, owe, page, given, tlbs>>

----------------------------------------------------------------------------
(* The release of a kernel stack. A CPU releases its own.                  *)

ReleaseEnter(c) == Start(c, "rtake", TRUE)

ReleaseUnmap(c) ==
    /\ pc[c] = "rtake" /\ run = 0
    /\ run' = IF FLUSH_LOCKED THEN c ELSE 0
    /\ Mask(c, FLUSH_LOCKED \/ ~RELEASER_OPENS)
    /\ Go(c, "rflush")
    /\ UNCHANGED <<left, maps, owe, page, given, tlbs>>

ReleaseFlush(c) ==
    /\ pc[c] = "rflush"
    /\ Flush(c)
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ stacks' = IF STACK_AFTER_ACK THEN stacks ELSE stacks \union {c}
    /\ Go(c, "rwait")
    /\ UNCHANGED <<masked, left, maps, run, page, roots>>

ReleaseDone(c) ==
    /\ pc[c] = "rwait" /\ owe[c] = {}
    /\ stacks' = stacks \union {c}
    /\ run' = IF run = c THEN 0 ELSE run
    /\ Done(c)
    /\ UNCHANGED <<left, maps, owe, page, roots, tlbs>>

----------------------------------------------------------------------------
(* The teardown of a dead address space. A CPU reaps one of its own.       *)

ReapEnter(c) == Start(c, "popen", TRUE)

\* Nobody has the root loaded, so clearing it leaves nothing to flush.
ReapLocal(c) ==
    /\ REAP_LOCAL /\ pc[c] = "popen"
    /\ Flush(c)
    /\ roots' = roots \union {c}
    /\ Done(c)
    /\ UNCHANGED <<left, maps, run, owe, page, stacks>>

ReapOpen(c) ==
    /\ ~REAP_LOCAL /\ pc[c] = "popen"
    /\ Mask(c, ~REAP_OPENS)
    /\ Go(c, "pflush")
    /\ UNCHANGED <<left, maps, run, owe, page, given, tlbs>>

ReapFlush(c) ==
    /\ pc[c] = "pflush"
    /\ Flush(c)
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ Go(c, "pwait")
    /\ UNCHANGED <<masked, left, maps, run, page, given>>

ReapDone(c) ==
    /\ pc[c] = "pwait" /\ owe[c] = {}
    /\ roots' = roots \union {c}
    /\ Done(c)
    /\ UNCHANGED <<left, maps, run, owe, page, stacks, tlbs>>

----------------------------------------------------------------------------
(* A wake or a schedule: the run lock, and no flush.                       *)

RunEnter(c) == Start(c, "ttake", TRUE)

RunTake(c) ==
    /\ pc[c] = "ttake" /\ run = 0
    /\ run' = c
    /\ Go(c, "thold")
    /\ UNCHANGED <<masked, left, maps, owe, page, given, tlbs>>

RunDone(c) ==
    /\ pc[c] = "thold"
    /\ run' = 0
    /\ Done(c)
    /\ UNCHANGED <<left, maps, owe, page, given, tlbs>>

----------------------------------------------------------------------------

\* Every operation ended. Without this the last state would read as a
\* deadlock; with it, a deadlock is a state where somebody is still in the
\* middle of one.
Finished ==
    /\ \A c \in CPUs : pc[c] = "idle" /\ left[c] = 0
    /\ UNCHANGED vars

Next ==
    \/ Finished
    \/ \E c \in CPUs :
        \/ Walk(c) \/ Serve(c)
        \/ FaultEnter(c) \/ FaultOpen(c) \/ FaultTake(c)
        \/ CopyFlush(c) \/ CopyDone(c)
        \/ DeliverEnter(c) \/ DeliverOpen(c) \/ DeliverTake(c)
        \/ DeliverCopies(c) \/ DeliverDone(c)
        \/ GrowEnter(c) \/ GrowMask(c) \/ GrowTake(c) \/ GrowDone(c)
        \/ ReleaseEnter(c) \/ ReleaseUnmap(c) \/ ReleaseFlush(c)
        \/ ReleaseDone(c)
        \/ ReapEnter(c) \/ ReapLocal(c) \/ ReapOpen(c) \/ ReapFlush(c)
        \/ ReapDone(c)
        \/ RunEnter(c) \/ RunTake(c) \/ RunDone(c)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ maps \in 0 .. 3 /\ run \in 0 .. 3
    /\ frames \in 1 .. MAXGEN /\ pte \in 0 .. MAXGEN
    /\ stacks \subseteq CPUs /\ roots \subseteq CPUs
    /\ \A c \in CPUs :
        /\ left[c] \in 0 .. OPS /\ tlb[c] \in 0 .. MAXGEN
        /\ owe[c] \subseteq CPUs
        /\ stlb[c] \subseteq CPUs /\ rtlb[c] \subseteq CPUs

TlbOk == \A c \in CPUs : tlb[c] # 0 => tlb[c] \notin freed

StackOk == \A s \in stacks : \A c \in CPUs : s \notin stlb[c]

RootOk == \A r \in roots : \A c \in CPUs : r \notin rtlb[c]

Safety == TypeOK /\ TlbOk /\ StackOk /\ RootOk

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row.                   *)

\* The forms: every place open, the stack's flush outside the lock, the
\* reap's flush `reaplocal` or sent open.
CInitForm(reaplocal) ==
    /\ FAULT_OPENS = TRUE /\ DELIVER_OPENS = TRUE /\ GROW_MASKS = FALSE
    /\ FLUSH_LOCKED = FALSE /\ RELEASER_OPENS = TRUE
    /\ REAP_OPENS = TRUE /\ REAP_LOCAL = reaplocal
    /\ HANDLER_FREE = TRUE
    /\ FRAME_AFTER_ACK = TRUE /\ STACK_AFTER_ACK = TRUE

CInitFixed == CInitForm(FALSE) /\ ROOT_LOADED = TRUE
CInitLocalReap == CInitForm(TRUE) /\ ROOT_LOADED = FALSE
CInitLoadedRoot == CInitForm(TRUE) /\ ROOT_LOADED = TRUE

\* One place or one premise away from `fixed`.
CInitBase(fault, deliver, grow, locked, releaser, reap, handler, frame,
          stack) ==
    /\ FAULT_OPENS = fault /\ DELIVER_OPENS = deliver /\ GROW_MASKS = grow
    /\ FLUSH_LOCKED = locked /\ RELEASER_OPENS = releaser
    /\ REAP_OPENS = reap /\ REAP_LOCAL = FALSE /\ ROOT_LOADED = TRUE
    /\ HANDLER_FREE = handler
    /\ FRAME_AFTER_ACK = frame /\ STACK_AFTER_ACK = stack

CInitMaskedFault ==
    CInitBase(FALSE, TRUE, FALSE, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedDeliver ==
    CInitBase(TRUE, FALSE, FALSE, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedGrow ==
    CInitBase(TRUE, TRUE, TRUE, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitFlushLocked ==
    CInitBase(TRUE, TRUE, FALSE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedReleaser ==
    CInitBase(TRUE, TRUE, FALSE, FALSE, FALSE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedReap ==
    CInitBase(TRUE, TRUE, FALSE, FALSE, TRUE, FALSE, TRUE, TRUE, TRUE)
CInitLockHandler ==
    CInitBase(TRUE, TRUE, FALSE, FALSE, TRUE, TRUE, FALSE, TRUE, TRUE)
CInitEarlyFrame ==
    CInitBase(TRUE, TRUE, FALSE, FALSE, TRUE, TRUE, TRUE, FALSE, TRUE)
CInitEarlyStack ==
    CInitBase(TRUE, TRUE, FALSE, FALSE, TRUE, TRUE, TRUE, TRUE, FALSE)

=============================================================================
