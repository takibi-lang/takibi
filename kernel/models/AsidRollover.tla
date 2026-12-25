-------------------------- MODULE AsidRollover ---------------------------
(* Address-space numbers (ASIDs) across a rollover (GitHub issue #2458).

   A core installs a process's address space under a number, and its TLB keeps
   entries tagged with that number after the core has left it. When the numbers
   run out, a rollover flushes every TLB and starts to give the numbers out
   again, while the other cores go on running under theirs.

   The kernel since #1738 stops no core for this. One hold of the ASID lock
   takes the number, records it as the one the core runs under, and installs it
   (Commit). A rollover inside that hold copies the recorded numbers of all
   cores, and the new generation passes over the copied ones.

   KEEP = "copy"   the kernel.
   KEEP = "none"   #1738: the numbers of running cores are given out again.
   KEEP = "live"   the record is read at each assignment and not copied: a core
                   that has left its number no longer protects the entries that
                   it made after the flush.
   ATCOMMIT        FALSE: the number is taken at the prepare, and a commit
                   that finds it void stops the kernel (#2026).
   ONEHOLD         FALSE: the number is taken in one hold and installed in
                   another, with room for a rollover in between.

   Two cores, four address spaces, three numbers: two can be kept back, so one
   is left. Generations are bounded by MAXGEN:
   3 for safety, so that a core can run through two rollovers, and 2 for
   liveness (variant ends). The barriers of the flush and of
   the TTBR write are not modelled. The hardware may translate for the current
   root at any time, so the model takes the worst case: a core has an entry for
   its root from the install on, and again right after a flush.
   Bounded evidence, not a proof. *)
EXTENDS Integers, FiniteSets
CONSTANTS
    \* @type: Str;
    KEEP,
    \* @type: Bool;
    ATCOMMIT,
    \* @type: Bool;
    ONEHOLD,
    \* @type: Int;
    MAXGEN
VARIABLES
    \* @type: Int;
    gen,
    \* @type: Int;
    next,
    \* @type: Int -> Int;
    number,    \* per space: its number of this generation, 0 for none (the
               \* kernel keeps an old one beside its stamp and never uses it)
    \* @type: Int -> Int;
    running,   \* per core: the number of its last install
    \* @type: Set(Int);
    kept,      \* the numbers this generation passes over
    \* @type: Int -> Int;
    space,     \* per core: the space in its root register, under running[c];
               \* 0 for the kernel's own
    \* @type: Int -> Set(<<Int, Int>>);
    tlb,       \* per core: <<number, space>> entries
    \* @type: Int -> Int;
    target,    \* per core: the space it is switching to, 0 for none
    \* @type: Int -> Int;
    chosen,    \* per core: the number taken and not yet installed, 0 for none
    \* @type: Bool;
    stopped    \* the kernel gave up

vars == <<gen, next, number, running, kept, space, tlb, target, chosen,
          stopped>>
Cores == 1..2
Spaces == 1..4
Last == 3

Init ==
    /\ gen = 1 /\ next = Last  \* near the end of a generation, to keep it small
    /\ number = [s \in Spaces |-> 0]
    /\ running = [c \in Cores |-> 0] /\ kept = {}
    /\ space = [c \in Cores |-> 0]
    /\ tlb = [c \in Cores |-> {}]
    /\ target = [c \in Cores |-> 0] /\ chosen = [c \in Cores |-> 0]
    /\ stopped = FALSE

Recorded == {running[c] : c \in Cores} \ {0}
\* The numbers an assignment passes over, in the current generation.
Passed == IF KEEP = "live" THEN Recorded ELSE kept
\* @type: (Int, Set(Int)) => Set(Int);
Free(from, without) == {n \in 1..Last : n >= from /\ n \notin without}
\* @type: Set(Int) => Int;
Least(set) == CHOOSE n \in set : \A m \in set : n <= m

\* What a flush of every core leaves: what each core walks again at once.
\* @type: Int => Set(<<Int, Int>>);
Refilled(c) == IF space[c] = 0 THEN {} ELSE {<<running[c], space[c]>>}

\* asid_install_begin: space s has a current number afterwards. A rollover
\* flushes every core and is part of the same hold.
Take(s) ==
    IF number[s] # 0
    THEN UNCHANGED <<gen, next, number, kept>>
    ELSE IF Free(next, Passed) # {}
    THEN LET n == Least(Free(next, Passed)) IN
         /\ number' = [number EXCEPT ![s] = n]
         /\ next' = n + 1
         /\ UNCHANGED <<gen, kept>>
    ELSE LET back == IF KEEP = "none" THEN {} ELSE Recorded
             n == Least(Free(1, back)) IN
         /\ gen < MAXGEN
         /\ gen' = gen + 1
         /\ kept' = back
         /\ number' = [t \in Spaces |-> IF t = s THEN n ELSE 0]
         /\ next' = n + 1

\* A step that installs nothing.
NoInstall == tlb' = [d \in Cores |-> IF gen' # gen THEN Refilled(d) ELSE tlb[d]]
\* @type: (Int, Int) => Bool;
Install(c, n) ==
    /\ tlb' = [d \in Cores |->
                 (IF gen' # gen THEN Refilled(d) ELSE tlb[d])
                     \cup (IF d = c THEN {<<n, target[c]>>} ELSE {})]
    /\ space' = [space EXCEPT ![c] = target[c]]
    /\ running' = [running EXCEPT ![c] = n]
    /\ target' = [target EXCEPT ![c] = 0]
    /\ chosen' = [chosen EXCEPT ![c] = 0]

\* A core reserves a space that no core runs or has reserved.
Prepare(c, s) ==
    /\ ~stopped
    /\ target[c] = 0
    /\ \A o \in Cores : space[o] # s /\ target[o] # s
    /\ target' = [target EXCEPT ![c] = s]
    /\ IF ATCOMMIT THEN UNCHANGED <<gen, next, number, kept>>
                   ELSE Take(s)
    /\ NoInstall
    /\ UNCHANGED <<running, space, chosen, stopped>>

\* Take the number, record it and write the root register, in one hold.
Commit(c) ==
    /\ ~stopped /\ target[c] # 0
    /\ ATCOMMIT /\ ONEHOLD
    /\ Take(target[c])
    /\ Install(c, number'[target[c]])
    /\ UNCHANGED stopped

\* The prepare took the number (ATCOMMIT FALSE).
CommitChecked(c) ==
    /\ ~stopped /\ target[c] # 0
    /\ ~ATCOMMIT
    /\ UNCHANGED <<gen, next, number, kept>>
    /\ IF number[target[c]] # 0
       THEN Install(c, number[target[c]]) /\ UNCHANGED stopped
       ELSE /\ stopped' = TRUE
            /\ UNCHANGED <<running, space, tlb, target, chosen>>

\* Two holds (ONEHOLD FALSE).
Choose(c) ==
    /\ ~stopped /\ target[c] # 0 /\ chosen[c] = 0
    /\ ATCOMMIT /\ ~ONEHOLD
    /\ Take(target[c])
    /\ NoInstall
    /\ chosen' = [chosen EXCEPT ![c] = number'[target[c]]]
    /\ UNCHANGED <<running, space, target, stopped>>
InstallChosen(c) ==
    /\ ~stopped /\ chosen[c] # 0
    /\ UNCHANGED <<gen, next, number, kept, stopped>>
    /\ Install(c, chosen[c])

\* The core goes idle on the kernel's root; the record stays.
Leave(c) ==
    /\ ~stopped /\ space[c] # 0 /\ target[c] = 0
    /\ space' = [space EXCEPT ![c] = 0]
    /\ UNCHANGED <<gen, next, number, running, kept, tlb, target, chosen,
                   stopped>>

Next ==
    \E c \in Cores :
        \/ \E s \in Spaces : Prepare(c, s)
        \/ Commit(c) \/ CommitChecked(c) \/ Choose(c) \/ InstallChosen(c)
        \/ Leave(c)
Spec == Init /\ [][Next]_vars /\ \A c \in Cores : WF_vars(Commit(c))

TypeOK ==
    /\ gen \in 1..MAXGEN /\ next \in 1..(Last + 1)
    /\ number \in [Spaces -> 0..Last]
    /\ running \in [Cores -> 0..Last] /\ kept \subseteq 1..Last
    /\ space \in [Cores -> 0..4] /\ chosen \in [Cores -> 0..Last]
    /\ target \in [Cores -> 0..4]
\* A core never uses an entry that another address space left behind.
OwnTranslations ==
    \A c \in Cores : \A e \in tlb[c] :
        (space[c] # 0 /\ e[1] = running[c]) => e[2] = space[c]
\* Two cores never run two address spaces under one number.
OwnNumbers ==
    \A c, d \in Cores :
        (c # d /\ space[c] # 0 /\ space[d] # 0) => running[c] # running[d]
NoStop == ~stopped
Safety == TypeOK /\ OwnTranslations /\ OwnNumbers /\ NoStop
\* Every switch ends, unless the bound on generations is reached.
SwitchEnds == \A c \in Cores : (target[c] # 0) ~> (target[c] = 0 \/ gen = MAXGEN)

CInitFixed == KEEP = "copy" /\ ATCOMMIT = TRUE /\ ONEHOLD = TRUE /\ MAXGEN = 3
CInitEnds == KEEP = "copy" /\ ATCOMMIT = TRUE /\ ONEHOLD = TRUE /\ MAXGEN = 2
CInitNoKeep == KEEP = "none" /\ ATCOMMIT = TRUE /\ ONEHOLD = TRUE /\ MAXGEN = 3
CInitLiveKeep == KEEP = "live" /\ ATCOMMIT = TRUE /\ ONEHOLD = TRUE /\ MAXGEN = 3
CInitAtPrepare == KEEP = "copy" /\ ATCOMMIT = FALSE /\ ONEHOLD = TRUE /\ MAXGEN = 3
CInitTwoHolds == KEEP = "copy" /\ ATCOMMIT = TRUE /\ ONEHOLD = FALSE /\ MAXGEN = 3
=============================================================================
