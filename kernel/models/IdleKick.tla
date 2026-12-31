------------------------------- MODULE IdleKick -------------------------------
(***************************************************************************)
(* GitHub issue #2321: an idle core waits for an interrupt, and whoever    *)
(* makes a process Ready sends one core that waits an interrupt            *)
(* (kernel/kernel/process.tkb, process_idle_kick).                         *)
(*                                                                         *)
(* Each core goes round the idle loop: look at the Ready queues and take   *)
(* a process, or mask its interrupts, look again and wait (wfi). A wfi     *)
(* ends for an interrupt that is pending behind the mask, and the          *)
(* interrupt is taken when the mask opens. The run lock makes each look,   *)
(* and each wake with its kick, one step.                                  *)
(*                                                                         *)
(* A core that runs a process keeps the first one that it wakes: whoever   *)
(* writes to a pipe, unlocks or forks mostly waits next, and takes it      *)
(* then (process_wake_spreads). It kicks for one that it may not run, and  *)
(* for each when it has a Ready process already. A wake can come from an   *)
(* interrupt handler on a core in the loop too. That one kicks nobody: the *)
(* core looks again before it waits. All processes may run on every core   *)
(* here; the kernel asks the mask of each. The tick is left out, since it  *)
(* hides every fault here: it ends each wait after 1/64 s.                 *)
(*                                                                         *)
(* NoSleepBeside: no core waits, with nothing pending, beside more Ready   *)
(* processes than one for each running core that keeps one, unless another *)
(* core is on its way to look.                                             *)
(*                                                                         *)
(* Controls, each without one part:                                        *)
(*   nokick   a wake kicks nobody, as before the issue                     *)
(*   nolook   the core waits on its first look alone                       *)
(*   nomask   interrupts are open between the last look and the wfi        *)
(*   nochain  a core that takes a process does not ask whether another is  *)
(*            left for one that waits                                      *)
(*   keepsall a running core keeps every process that it wakes             *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    \* @type: Set(Int);
    CORES,
    \* @type: Int;
    MAXWAKES,
    \* @type: Bool;
    KICKS,
    \* @type: Bool;
    LOOKS_AGAIN,
    \* @type: Bool;
    MASKS,
    \* @type: Bool;
    CHAINS,
    \* @type: Bool;
    KEEPS_ONE

VARIABLES
    \* @type: Int -> Str;
    pc,         \* "look", "last", "armed", "wfi", "open", "run"
    \* @type: Int -> Bool;
    waiting,    \* process_queues.idle_waiting
    \* @type: Int -> Bool;
    pending,    \* an interrupt at the core
    \* @type: Int -> Bool;
    keeps,      \* a running core has woken one that it keeps
    \* @type: Int;
    ready,      \* Ready processes
    \* @type: Int;
    wakes

vars == <<pc, waiting, pending, keeps, ready, wakes>>

Init ==
    /\ pc = [c \in CORES |-> "look"]
    /\ waiting = [c \in CORES |-> FALSE]
    /\ pending = [c \in CORES |-> FALSE]
    /\ keeps = [c \in CORES |-> FALSE]
    /\ ready = 0 /\ wakes = 0

\* kernel_process_secondary_start, and process_idle_leave when it takes one.
LookFinds(c) ==
    /\ pc[c] = "look" /\ ready > 0
    /\ ready' = ready - 1
    /\ keeps' = IF ready = 1 THEN [o \in CORES |-> FALSE] ELSE keeps
    /\ pc' = [pc EXCEPT ![c] = "run"]
    /\ LET others == {o \in CORES : waiting[o] /\ o # c} IN
       IF CHAINS /\ ready > 1 /\ others # {}
       THEN \E o \in others :
                /\ waiting' = [waiting EXCEPT ![c] = FALSE, ![o] = FALSE]
                /\ pending' = [pending EXCEPT ![o] = TRUE]
       ELSE /\ waiting' = [waiting EXCEPT ![c] = FALSE]
            /\ UNCHANGED pending
    /\ UNCHANGED wakes

LookFindsNone(c) ==
    /\ pc[c] = "look" /\ ready = 0
    /\ waiting' = [waiting EXCEPT ![c] = FALSE]
    /\ pc' = [pc EXCEPT ![c] = "last"]
    /\ UNCHANGED <<pending, keeps, ready, wakes>>

\* kernel_process_idle_wait_begin.
LastLook(c) ==
    /\ pc[c] = "last"
    /\ IF LOOKS_AGAIN /\ ready > 0
       THEN pc' = [pc EXCEPT ![c] = "open"] /\ UNCHANGED waiting
       ELSE /\ pc' = [pc EXCEPT ![c] = "armed"]
            /\ waiting' = [waiting EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<pending, keeps, ready, wakes>>

Wfi(c) ==
    /\ pc[c] = "armed"
    /\ pc' = [pc EXCEPT ![c] = "wfi"]
    /\ UNCHANGED <<waiting, pending, keeps, ready, wakes>>

WfiEnds(c) ==
    /\ pc[c] = "wfi" /\ pending[c]
    /\ pc' = [pc EXCEPT ![c] = "open"]
    /\ UNCHANGED <<waiting, pending, keeps, ready, wakes>>

\* The mask opens, and what is pending is taken.
Open(c) ==
    /\ pc[c] = "open"
    /\ pending' = [pending EXCEPT ![c] = FALSE]
    /\ pc' = [pc EXCEPT ![c] = "look"]
    /\ UNCHANGED <<waiting, keeps, ready, wakes>>

\* An interrupt taken anywhere else in the loop.
Taken(c) ==
    /\ pending[c]
    /\ pc[c] \in ({"look", "run"} \cup IF MASKS THEN {} ELSE {"last", "armed"})
    /\ pending' = [pending EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<pc, waiting, keeps, ready, wakes>>

Kick ==
    LET others == {o \in CORES : waiting[o]} IN
    IF KICKS /\ others # {}
    THEN \E o \in others :
             /\ waiting' = [waiting EXCEPT ![o] = FALSE]
             /\ pending' = [pending EXCEPT ![o] = TRUE]
    ELSE UNCHANGED <<waiting, pending>>

\* A core that is not idle wakes a process that it may not run.
WakeElsewhere ==
    /\ wakes < MAXWAKES
    /\ wakes' = wakes + 1 /\ ready' = ready + 1
    /\ Kick
    /\ UNCHANGED <<pc, keeps>>

\* And one that it may run.
WakeKept(c) ==
    /\ wakes < MAXWAKES
    /\ pc[c] = "run"
    /\ wakes' = wakes + 1 /\ ready' = ready + 1
    /\ IF ready = 0 \/ ~KEEPS_ONE
       THEN /\ keeps' = [keeps EXCEPT ![c] = TRUE]
            /\ UNCHANGED <<waiting, pending>>
       ELSE Kick /\ UNCHANGED keeps
    /\ UNCHANGED pc

\* An interrupt handler on a core in the loop wakes a process.
WakeHere(c) ==
    /\ wakes < MAXWAKES
    /\ pc[c] = "look"
    /\ wakes' = wakes + 1 /\ ready' = ready + 1
    /\ UNCHANGED <<pc, waiting, pending, keeps>>

\* What a core runs blocks or ends.
Leaves(c) ==
    /\ pc[c] = "run"
    /\ pc' = [pc EXCEPT ![c] = "look"]
    /\ keeps' = [keeps EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<waiting, pending, ready, wakes>>

Next ==
    \/ WakeElsewhere
    \/ \E c \in CORES :
          \/ LookFinds(c) \/ LookFindsNone(c) \/ LastLook(c) \/ Wfi(c)
          \/ WfiEnds(c) \/ Open(c) \/ Taken(c) \/ WakeHere(c)
          \/ WakeKept(c) \/ Leaves(c)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ pc \in [CORES -> {"look", "last", "armed", "wfi", "open", "run"}]
    /\ waiting \in [CORES -> BOOLEAN] /\ pending \in [CORES -> BOOLEAN]
    /\ keeps \in [CORES -> BOOLEAN]
    /\ ready \in 0..MAXWAKES /\ wakes \in 0..MAXWAKES

NoSleepBeside ==
    ~(/\ ready > Cardinality({c \in CORES : pc[c] = "run" /\ keeps[c]})
      /\ \E c \in CORES : pc[c] = "wfi" /\ ~pending[c]
      /\ \A c \in CORES : pc[c] = "run" \/ (pc[c] = "wfi" /\ ~pending[c]))
Safety == TypeOK /\ NoSleepBeside

CInitFixed ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = TRUE /\ LOOKS_AGAIN = TRUE /\ MASKS = TRUE /\ CHAINS = TRUE
    /\ KEEPS_ONE = TRUE
CInitNoKick ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = FALSE /\ LOOKS_AGAIN = TRUE /\ MASKS = TRUE /\ CHAINS = TRUE
    /\ KEEPS_ONE = TRUE
CInitNoLook ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = TRUE /\ LOOKS_AGAIN = FALSE /\ MASKS = TRUE /\ CHAINS = TRUE
    /\ KEEPS_ONE = TRUE
CInitNoMask ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = TRUE /\ LOOKS_AGAIN = TRUE /\ MASKS = FALSE /\ CHAINS = TRUE
    /\ KEEPS_ONE = TRUE
CInitNoChain ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = TRUE /\ LOOKS_AGAIN = TRUE /\ MASKS = TRUE /\ CHAINS = FALSE
    /\ KEEPS_ONE = TRUE
CInitKeepsAll ==
    /\ CORES = {0, 1, 2} /\ MAXWAKES = 4
    /\ KICKS = TRUE /\ LOOKS_AGAIN = TRUE /\ MASKS = TRUE /\ CHAINS = TRUE
    /\ KEEPS_ONE = FALSE
=============================================================================
