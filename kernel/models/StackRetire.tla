---------------------------- MODULE StackRetire ----------------------------
(***************************************************************************)
(* GitHub issue #2738: a kernel stack is put on a retiring list where      *)
(* interrupts are masked, and is unmapped, flushed and given back later,   *)
(* where they are open. The flush is one that the other CPUs serve in an   *)
(* interrupt, as AMD64 does it (TlbShootdown.tla).                         *)
(*                                                                         *)
(* An address is one place where a stack can be mapped. A generation is    *)
(* one set of pages mapped there, so a second generation at an address is  *)
(* the address used again.                                                 *)
(*                                                                         *)
(* A CPU does one of these at a time:                                      *)
(*   map     a new stack at a free address, under the lock of the stack    *)
(*           tables. That lock masks nothing.                              *)
(*   retire  a dead process's stack is listed, under the run lock, which   *)
(*           masks.                                                        *)
(*   drain   under the lock of the stack tables, a listed stack is taken,  *)
(*           unmapped, flushed everywhere and given back.                  *)
(* A TLB may walk a mapping at any time.                                   *)
(*                                                                         *)
(* What holds:                                                             *)
(*   no deadlock.                                                          *)
(*   NoStale  no TLB names pages that were given back.                     *)
(*   ReuseOk  a TLB never names an earlier stack at an address that has a  *)
(*            new one.                                                     *)
(*   RetiredIsFlushed  every listed stack is given back in the end.        *)
(*                                                                         *)
(* The fairness is that a listed stack is taken: some CPU reaches a drain  *)
(* point again and again (the idle loop, the return to user after an       *)
(* interrupt, the creation of a process). No type says that.               *)
(*                                                                         *)
(* Left out: the leaf table that a few stacks share, which is detached and *)
(* flushed under the same lock of the stack tables; the parked spare stack *)
(* that is used again with its mapping in place; the record that holds a   *)
(* listed stack, which is made under the run lock and so is never short.   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    GIVE_AFTER_ACK,     \* pages are given back after every answer
    \* @type: Bool;
    DRAIN_OPENS,        \* the drain sends its flush with interrupts open
    \* @type: Bool;
    DRAIN_UNDER_RUN,    \* the drain holds the run lock across its flush
    \* @type: Bool;
    MAPPER_OPENS,       \* a CPU waits for the stack tables' lock open
    \* @type: Bool;
    DRAINS              \* the kernel reaches a drain point

CPUs == {1, 2}
ADDRS == {1, 2}
MAXGEN == 4

VARIABLES
    \* @type: Int -> Str;
    pc,
    \* @type: Int -> Bool;
    masked,
    \* @type: Int -> Int;
    at,             \* per CPU, the address it works on
    \* @type: Int;
    run,            \* the CPU that holds the run lock; 0 when it is free
    \* @type: Int;
    tables,         \* the CPU that holds the stack tables' lock
    \* @type: Int -> Set(Int);
    owe,            \* per sender, the CPUs that have not answered
    \* @type: Int -> Str;
    state,          \* per address: free, live, listed or draining
    \* @type: Int -> Int;
    mapped,         \* per address, the generation mapped; 0 when none
    \* @type: Int -> Int;
    pages,          \* per address, the generation of its live stack
    \* @type: Int;
    gen,            \* the newest generation
    \* @type: Set(Int);
    freed,          \* generations given back
    \* @type: Int -> (Int -> Int);
    tlb             \* per CPU and address, the generation named; 0 none

vars == <<pc, masked, at, run, tables, owe, state, mapped, pages, gen, freed,
          tlb>>
mem == <<state, mapped, pages, gen, freed>>

Init ==
    /\ pc = [c \in CPUs |-> "idle"]
    /\ masked = [c \in CPUs |-> FALSE]
    /\ at = [c \in CPUs |-> 1]
    /\ run = 0 /\ tables = 0
    /\ owe = [c \in CPUs |-> {}]
    /\ state = [a \in ADDRS |-> "live"]
    /\ mapped = [a \in ADDRS |-> a]
    /\ pages = [a \in ADDRS |-> a]
    /\ gen = 2
    /\ freed = {}
    /\ tlb = [c \in CPUs |-> [a \in ADDRS |-> a]]

Go(c, to) == pc' = [pc EXCEPT ![c] = to]
Mask(c, on) == masked' = [masked EXCEPT ![c] = on]
Done(c) == Go(c, "idle") /\ Mask(c, FALSE)

----------------------------------------------------------------------------

Walk(c, a) ==
    /\ mapped[a] # 0 /\ tlb[c][a] = 0
    /\ tlb' = [tlb EXCEPT ![c][a] = mapped[a]]
    /\ UNCHANGED <<pc, masked, at, run, tables, owe, mem>>

Serve(t) ==
    /\ ~masked[t]
    /\ \E s \in CPUs :
        /\ t \in owe[s]
        /\ owe' = [owe EXCEPT ![s] = @ \ {t}]
    /\ tlb' = [tlb EXCEPT ![t] = [a \in ADDRS |-> 0]]
    /\ UNCHANGED <<pc, masked, at, run, tables, mem>>

----------------------------------------------------------------------------
(* A new stack.                                                            *)

MapWant(c, a) ==
    /\ pc[c] = "idle" /\ state[a] = "free" /\ gen < MAXGEN
    /\ at' = [at EXCEPT ![c] = a]
    /\ Go(c, "mwant")
    /\ Mask(c, ~MAPPER_OPENS)
    /\ UNCHANGED <<run, tables, owe, mem, tlb>>

MapDo(c) ==
    /\ pc[c] = "mwant" /\ tables = 0
    /\ IF state[at[c]] = "free" /\ gen < MAXGEN
       THEN /\ gen' = gen + 1
            /\ state' = [state EXCEPT ![at[c]] = "live"]
            /\ mapped' = [mapped EXCEPT ![at[c]] = gen + 1]
            /\ pages' = [pages EXCEPT ![at[c]] = gen + 1]
       ELSE UNCHANGED <<gen, state, mapped, pages>>
    /\ Done(c)
    /\ UNCHANGED <<at, run, tables, owe, freed, tlb>>

----------------------------------------------------------------------------
(* The reap: it lists the stack and no more.                               *)

RetireEnter(c, a) ==
    /\ pc[c] = "idle" /\ state[a] = "live"
    /\ at' = [at EXCEPT ![c] = a]
    /\ Go(c, "rwant")
    /\ Mask(c, TRUE)
    /\ UNCHANGED <<run, tables, owe, mem, tlb>>

RetireList(c) ==
    /\ pc[c] = "rwant" /\ run = 0
    /\ IF state[at[c]] = "live"
       THEN state' = [state EXCEPT ![at[c]] = "listed"]
       ELSE UNCHANGED state
    /\ Done(c)
    /\ UNCHANGED <<at, run, tables, owe, mapped, pages, gen, freed, tlb>>

----------------------------------------------------------------------------
(* The drain.                                                              *)

DrainWant(c) ==
    /\ DRAINS
    /\ pc[c] = "idle" /\ \E a \in ADDRS : state[a] = "listed"
    /\ Go(c, "dwant")
    /\ Mask(c, ~DRAIN_OPENS)
    /\ UNCHANGED <<at, run, tables, owe, mem, tlb>>

\* The lock of the stack tables, then one stack off the list under the run
\* lock. Another CPU may have taken the last one meanwhile.
DrainTake(c) ==
    /\ pc[c] = "dwant" /\ tables = 0 /\ run = 0
    /\ IF \E a \in ADDRS : state[a] = "listed"
       THEN \E a \in ADDRS :
                /\ state[a] = "listed"
                /\ at' = [at EXCEPT ![c] = a]
                /\ state' = [state EXCEPT ![a] = "draining"]
                /\ tables' = c
                /\ run' = IF DRAIN_UNDER_RUN THEN c ELSE 0
                /\ Go(c, "dlock")
                /\ UNCHANGED masked
       ELSE /\ Done(c)
            /\ UNCHANGED <<at, run, tables, state>>
    /\ UNCHANGED <<owe, mapped, pages, gen, freed, tlb>>

\* Unmap, the local flush and the requests are one step.
DrainUnmap(c) ==
    /\ pc[c] = "dlock"
    /\ mapped' = [mapped EXCEPT ![at[c]] = 0]
    /\ tlb' = [tlb EXCEPT ![c] = [a \in ADDRS |-> 0]]
    /\ owe' = [owe EXCEPT ![c] = CPUs \ {c}]
    /\ Go(c, "dwait")
    /\ UNCHANGED <<masked, at, run, tables, state, pages, gen, freed>>

DrainGive(c) ==
    /\ pc[c] = "dwait"
    /\ GIVE_AFTER_ACK => owe[c] = {}
    /\ freed' = freed \union {pages[at[c]]}
    /\ state' = [state EXCEPT ![at[c]] = "free"]
    /\ tables' = 0
    /\ run' = IF run = c THEN 0 ELSE run
    /\ Done(c)
    /\ UNCHANGED <<at, owe, mapped, pages, gen, tlb>>

----------------------------------------------------------------------------

\* Every operation ended and there is nothing more to do, so that the last
\* state does not read as a deadlock.
Finished ==
    /\ \A c \in CPUs : pc[c] = "idle"
    /\ \A a \in ADDRS :
        \/ (state[a] = "free" /\ gen = MAXGEN)
        \/ (state[a] = "listed" /\ ~DRAINS)
    /\ UNCHANGED vars

Next ==
    \/ Finished
    \/ \E c \in CPUs :
        \/ Serve(c) \/ MapDo(c) \/ RetireList(c)
        \/ DrainWant(c) \/ DrainTake(c)
        \/ DrainUnmap(c) \/ DrainGive(c)
        \/ \E a \in ADDRS :
            \/ Walk(c, a) \/ MapWant(c, a) \/ RetireEnter(c, a)

\* A listed stack is taken, what was started ends, and a CPU whose
\* interrupts are open serves. Nothing asks that a stack dies or is made.
Fairness ==
    /\ WF_vars(\E c \in CPUs : DrainWant(c))
    /\ \A c \in CPUs :
        /\ WF_vars(DrainTake(c))
        /\ WF_vars(Serve(c))
        /\ WF_vars(MapDo(c))
        /\ WF_vars(RetireList(c))
        /\ WF_vars(DrainUnmap(c))
        /\ WF_vars(DrainGive(c))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------

TypeOK ==
    /\ run \in 0 .. 2 /\ tables \in 0 .. 2
    /\ gen \in 2 .. MAXGEN
    /\ freed \subseteq 1 .. MAXGEN
    /\ \A a \in ADDRS :
        /\ state[a] \in {"free", "live", "listed", "draining"}
        /\ mapped[a] \in 0 .. MAXGEN /\ pages[a] \in 1 .. MAXGEN
    /\ \A c \in CPUs :
        /\ owe[c] \subseteq CPUs /\ at[c] \in ADDRS

NoStale == \A c \in CPUs, a \in ADDRS : tlb[c][a] # 0 => tlb[c][a] \notin freed

ReuseOk ==
    \A c \in CPUs, a \in ADDRS :
        (mapped[a] # 0 /\ tlb[c][a] # 0) => tlb[c][a] = mapped[a]

Safety == TypeOK /\ NoStale /\ ReuseOk

RetiredIsFlushed ==
    \A a \in ADDRS : (state[a] = "listed") ~> (state[a] = "free")

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row.                   *)

CInit(give, opens, underrun, mapper, drains) ==
    /\ GIVE_AFTER_ACK = give /\ DRAIN_OPENS = opens
    /\ DRAIN_UNDER_RUN = underrun /\ MAPPER_OPENS = mapper
    /\ DRAINS = drains

CInitFixed == CInit(TRUE, TRUE, FALSE, TRUE, TRUE)
CInitEarlyReuse == CInit(FALSE, TRUE, FALSE, TRUE, TRUE)
CInitMaskedDrain == CInit(TRUE, FALSE, FALSE, TRUE, TRUE)
CInitDrainLocked == CInit(TRUE, TRUE, TRUE, TRUE, TRUE)
CInitMaskedMapper == CInit(TRUE, TRUE, FALSE, FALSE, TRUE)
CInitNoDrain == CInit(TRUE, TRUE, FALSE, TRUE, FALSE)

=============================================================================
