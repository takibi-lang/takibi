--------------------------- MODULE TlbShootdown ----------------------------
(***************************************************************************)
(* GitHub issue #2738: a remote TLB flush that the other CPUs serve in an  *)
(* interrupt, as AMD64 does it, under `cli` masking (maintainer decision   *)
(* on GitHub issue #2703). A CPU asks every other CPU and waits for each   *)
(* to acknowledge. A CPU serves a request only while its interrupts are    *)
(* open, so a CPU that waits for a lock with interrupts masked never       *)
(* answers, and the holder of that lock may be the one waiting for it.     *)
(* arm64 broadcasts the invalidation in hardware and has no such wait.     *)
(*                                                                         *)
(* Three CPUs. Each runs one operation:                                    *)
(*   a user page fault that copies a page: the hardware enters it masked,  *)
(*     it takes the maps lock, breaks the descriptor, flushes, makes the   *)
(*     new one and frees the old frame;                                    *)
(*   another taker of the maps lock, entered masked (a signal frame        *)
(*     written after a switch, stack growth);                              *)
(*   the release of a kernel stack: the run lock (which also stands for    *)
(*     the spare-stack lock; both mask), the unmap, and the flush;         *)
(*   a taker of the run lock that flushes nothing.                         *)
(* A CPU loads a translation into its TLB at any time.                     *)
(*                                                                         *)
(* What holds:                                                             *)
(*   no deadlock: every started operation ends.                            *)
(*   TlbOk    no TLB names a user frame that was given back.               *)
(*   StackOk  once the stack is given back, no TLB names it.               *)
(*                                                                         *)
(* Controls, each one step away from fixed: maskedfault keeps the fault    *)
(* masked (arm64 before #2738, copied to x86); maskedtaker keeps the other *)
(* maps-lock takers masked; flushlocked sends the stack's flush under the  *)
(* run lock; lockhandler has the flush handler take the maps lock;         *)
(* earlyfree gives the frame back before the acknowledgements.             *)
(*                                                                         *)
(* Left out: the world stop, the local flush's instruction order, and a    *)
(* switch of the task in the middle of an operation.                       *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    FAULT_OPENS,    \* the fault opens interrupts before the maps lock
    \* @type: Bool;
    TAKER_OPENS,    \* the other takers of the maps lock run open
    \* @type: Bool;
    FLUSH_UNLOCKED, \* the stack's flush is sent after the run lock is dropped
    \* @type: Bool;
    HANDLER_FREE,   \* the flush handler takes no lock
    \* @type: Bool;
    ACK_FIRST       \* the frame is given back after every acknowledgement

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
    \* @type: Str;
    stack,          \* "mapped", "unmapped" or "freed"
    \* @type: Int -> Bool;
    stlb            \* per CPU, whether its TLB names the stack

vars == <<pc, masked, left, maps, run, owe, pte, frames, freed, tlb, stack, stlb>>
page == <<pte, frames, freed>>
\* @type: <<Str, Int -> Bool>>;
kstack == <<stack, stlb>>

Init ==
    /\ pc = [c \in CPUs |-> "idle"]
    /\ masked = [c \in CPUs |-> FALSE]
    /\ left = [c \in CPUs |-> OPS]
    /\ maps = 0 /\ run = 0
    /\ owe = [c \in CPUs |-> {}]
    /\ pte = 1 /\ frames = 1 /\ freed = {}
    /\ tlb = [c \in CPUs |-> 0]
    /\ stack = "mapped"
    /\ stlb = [c \in CPUs |-> FALSE]

Go(c, to) == pc' = [pc EXCEPT ![c] = to]
Mask(c, on) == masked' = [masked EXCEPT ![c] = on]
\* An operation starts where interrupts are open, and the entry masks.
Start(c, to) ==
    /\ pc[c] = "idle" /\ left[c] > 0
    /\ left' = [left EXCEPT ![c] = @ - 1]
    /\ Mask(c, TRUE)
    /\ Go(c, to)

----------------------------------------------------------------------------
(* The TLB and the flush.                                                  *)

Walk(c) ==
    /\ tlb[c] = 0 /\ pte # 0
    /\ tlb' = [tlb EXCEPT ![c] = pte]
    /\ UNCHANGED <<pc, masked, left, maps, run, owe, page, kstack>>

WalkStack(c) ==
    /\ stlb[c] = FALSE /\ stack = "mapped"
    /\ stlb' = [stlb EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<pc, masked, left, maps, run, owe, page, tlb, stack>>

\* The interrupt at CPU t: a whole flush and the acknowledgement. A handler
\* that takes the maps lock can run only while it is free.
Serve(t) ==
    /\ ~masked[t]
    /\ \E s \in CPUs :
        /\ t \in owe[s]
        /\ HANDLER_FREE \/ maps = 0
        /\ owe' = [owe EXCEPT ![s] = @ \ {t}]
    /\ tlb' = [tlb EXCEPT ![t] = 0]
    /\ stlb' = [stlb EXCEPT ![t] = FALSE]
    /\ UNCHANGED <<pc, masked, left, maps, run, page, stack>>

----------------------------------------------------------------------------
(* The user page fault.                                                    *)

FaultEnter(c) ==
    /\ Start(c, "fopen")
    /\ UNCHANGED <<maps, run, owe, page, tlb, kstack>>

FaultOpen(c) ==
    /\ pc[c] = "fopen"
    /\ Mask(c, ~FAULT_OPENS)
    /\ Go(c, "ftake")
    /\ UNCHANGED <<left, maps, run, owe, page, tlb, kstack>>

FaultTake(c) ==
    /\ pc[c] = "ftake" /\ maps = 0
    /\ maps' = c
    /\ Go(c, "fbreak")
    /\ UNCHANGED <<masked, left, run, owe, page, tlb, kstack>>

\* Break, flush, make: the local flush and the requests are one step.
FaultFlush(c) ==
    /\ pc[c] = "fbreak"
    /\ pte' = 0
    /\ tlb' = [tlb EXCEPT ![c] = 0]
    /\ stlb' = [stlb EXCEPT ![c] = FALSE]
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ freed' = IF ACK_FIRST THEN freed ELSE freed \union {pte}
    /\ Go(c, "fwait")
    /\ UNCHANGED <<masked, left, maps, run, frames, stack>>

FaultDone(c) ==
    /\ pc[c] = "fwait" /\ owe[c] = {}
    /\ frames' = frames + 1
    /\ pte' = frames + 1
    \* The frame that the break took is the newest one made before this.
    /\ freed' = freed \union {frames}
    /\ maps' = 0
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")
    /\ UNCHANGED <<left, run, owe, tlb, kstack>>

----------------------------------------------------------------------------
(* Another taker of the maps lock.                                         *)

TakerEnter(c) ==
    /\ Start(c, "mopen")
    /\ UNCHANGED <<maps, run, owe, page, tlb, kstack>>

TakerOpen(c) ==
    /\ pc[c] = "mopen"
    /\ Mask(c, ~TAKER_OPENS)
    /\ Go(c, "mtake")
    /\ UNCHANGED <<left, maps, run, owe, page, tlb, kstack>>

TakerTake(c) ==
    /\ pc[c] = "mtake" /\ maps = 0
    /\ maps' = c
    /\ Go(c, "mhold")
    /\ UNCHANGED <<masked, left, run, owe, page, tlb, kstack>>

TakerDone(c) ==
    /\ pc[c] = "mhold"
    /\ maps' = 0
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")
    /\ UNCHANGED <<left, run, owe, page, tlb, kstack>>

----------------------------------------------------------------------------
(* The release of the kernel stack, once.                                  *)

ReleaseEnter(c) ==
    /\ stack = "mapped"
    /\ Start(c, "rtake")
    /\ UNCHANGED <<maps, run, owe, page, tlb, kstack>>

ReleaseUnmap(c) ==
    /\ pc[c] = "rtake" /\ run = 0 /\ stack = "mapped"
    /\ stack' = "unmapped"
    /\ run' = IF FLUSH_UNLOCKED THEN 0 ELSE c
    /\ Mask(c, ~FLUSH_UNLOCKED)
    /\ Go(c, "rflush")
    /\ UNCHANGED <<left, maps, owe, page, tlb, stlb>>

\* Another CPU released it first; this one has nothing to do.
ReleaseGone(c) ==
    /\ pc[c] = "rtake" /\ run = 0 /\ stack # "mapped"
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")
    /\ UNCHANGED <<left, maps, run, owe, page, tlb, kstack>>

ReleaseFlush(c) ==
    /\ pc[c] = "rflush"
    /\ tlb' = [tlb EXCEPT ![c] = 0]
    /\ stlb' = [stlb EXCEPT ![c] = FALSE]
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ Go(c, "rwait")
    /\ UNCHANGED <<masked, left, maps, run, page, stack>>

ReleaseDone(c) ==
    /\ pc[c] = "rwait" /\ owe[c] = {}
    /\ stack' = "freed"
    /\ run' = IF run = c THEN 0 ELSE run
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")
    /\ UNCHANGED <<left, maps, owe, page, tlb, stlb>>

----------------------------------------------------------------------------
(* A wake or a schedule: the run lock, and no flush.                       *)

RunEnter(c) ==
    /\ Start(c, "ttake")
    /\ UNCHANGED <<maps, run, owe, page, tlb, kstack>>

RunTake(c) ==
    /\ pc[c] = "ttake" /\ run = 0
    /\ run' = c
    /\ Go(c, "thold")
    /\ UNCHANGED <<masked, left, maps, owe, page, tlb, kstack>>

RunDone(c) ==
    /\ pc[c] = "thold"
    /\ run' = 0
    /\ Mask(c, FALSE)
    /\ Go(c, "idle")
    /\ UNCHANGED <<left, maps, owe, page, tlb, kstack>>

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
        \/ Walk(c) \/ WalkStack(c) \/ Serve(c)
        \/ FaultEnter(c) \/ FaultOpen(c) \/ FaultTake(c) \/ FaultFlush(c)
        \/ FaultDone(c)
        \/ TakerEnter(c) \/ TakerOpen(c) \/ TakerTake(c) \/ TakerDone(c)
        \/ ReleaseEnter(c) \/ ReleaseUnmap(c) \/ ReleaseGone(c)
        \/ ReleaseFlush(c) \/ ReleaseDone(c)
        \/ RunEnter(c) \/ RunTake(c) \/ RunDone(c)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ maps \in 0 .. 3 /\ run \in 0 .. 3
    /\ frames \in 1 .. MAXGEN /\ pte \in 0 .. MAXGEN
    /\ stack \in {"mapped", "unmapped", "freed"}
    /\ \A c \in CPUs :
        /\ left[c] \in 0 .. OPS /\ tlb[c] \in 0 .. MAXGEN
        /\ owe[c] \subseteq CPUs

TlbOk == \A c \in CPUs : tlb[c] # 0 => tlb[c] \notin freed

StackOk == stack = "freed" => \A c \in CPUs : ~stlb[c]

Safety == TypeOK /\ TlbOk /\ StackOk

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(fault, taker, unlocked, handler, ack) ==
    /\ FAULT_OPENS = fault /\ TAKER_OPENS = taker /\ FLUSH_UNLOCKED = unlocked
    /\ HANDLER_FREE = handler /\ ACK_FIRST = ack

CInitFixed == CInitBase(TRUE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedFault == CInitBase(FALSE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedTaker == CInitBase(TRUE, FALSE, TRUE, TRUE, TRUE)
CInitFlushLocked == CInitBase(TRUE, TRUE, FALSE, TRUE, TRUE)
CInitLockHandler == CInitBase(TRUE, TRUE, TRUE, FALSE, TRUE)
CInitEarlyFree == CInitBase(TRUE, TRUE, TRUE, TRUE, FALSE)

=============================================================================
