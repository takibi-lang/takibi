--------------------------- MODULE TaskMutexAdaptive ---------------------------
(* GitHub issue #638 R2 (maintainer D8 = D, D22): the adaptive TaskMutex.
   A waiter spins only while the lock word's owner is running on a CPU;
   otherwise it registers, publishes the wake hint, retries once and parks.
   One owner and one waiter share NCPU CPUs. The owner holds the lock at
   the start and may be preempted once while holding it, which is the case
   adaptive spinning exists for: on one CPU a waiter that spins for a
   preempted owner keeps that owner off the only CPU forever.

   Properties: NoLostWakeup (a parked waiter always has a holder or an
   outstanding release check to wake it) and WaiterProgresses (under weak
   fairness the waiter acquires the lock). Controls: nohint drops the
   hint publication (a lost wakeup), blindspin spins until the word is free
   whatever the owner's state (no progress on one CPU).

   Pending maintainer choices E1 and E2 (after D22) are modelled as modes so
   the model is ready for either answer. FLAG_WORD is E1 (a): the wake hint
   is a WAITERS bit in the lock word itself. Registration sets it with a
   compare-and-swap on the still-held word, and the release is one swap of
   the free word that returns the old bit, so the claim is part of the
   unlock. Controls: flagnobit never sets the bit, and flagstore releases
   with a plain store that drops the bit before anyone reads it. Both lose
   the wakeup. PARK_CAN_FAIL is E2 (a): a park that finds no ordinary stack
   drops its registration and falls back to a spin until the word is free.
   That spin keeps the preempt count at zero, so the waiter can be preempted
   and the owner runs again.

   GitHub issue #1586 (maintainer D40): any process context sleeps, so a
   holder may hold two TaskMutexes. NESTED gives the owner a second lock A,
   released before the waiter's lock. Waiters register under the holder's
   owner tag, not the lock, so A's release wakes the waiter of the other
   lock too; it must retry and find its lock still held. Control
   enteronwake takes such a wake as the lock (MutualExclusion breaks). *)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    NCPU,
    \* @type: Bool;
    PUBLISH_HINT,
    \* @type: Bool;
    SPIN_BLIND,
    \* @type: Bool;
    FLAG_WORD,
    \* @type: Bool;
    PLAIN_RELEASE,
    \* @type: Bool;
    PARK_CAN_FAIL,
    \* @type: Bool;
    NESTED,
    \* @type: Bool;
    ENTER_ON_WAKE

Tasks == {"o", "w"}
Cpus == 1..NCPU

VARIABLES
    \* @type: Str;
    owner,
    \* @type: Str -> Str;
    st,
    \* @type: Str -> Int;
    cpuOf,
    \* @type: Str;
    wph,
    \* @type: Str;
    oph,
    \* @type: Bool;
    named,
    \* @type: Bool;
    hint,
    \* @type: Bool;
    preempted,
    \* @type: Bool;
    claimed,
    \* @type: Bool;
    aHeld

vars == <<owner, st, cpuOf, wph, oph, named, hint, preempted, claimed, aHeld>>

FreeCpu(c) == \A t \in Tasks: cpuOf[t] # c
OwnerRunning == owner # "none" /\ st[owner] = "run"
WRuns == st["w"] = "run"

Init ==
    /\ owner = "o"
    /\ st = [t \in Tasks |-> IF t = "o" THEN "run" ELSE "ready"]
    /\ cpuOf = [t \in Tasks |-> IF t = "o" THEN 1 ELSE 0]
    /\ wph = "try"
    /\ oph = "held"
    /\ named = FALSE
    /\ hint = FALSE
    /\ preempted = FALSE
    /\ claimed = FALSE
    /\ aHeld = NESTED

\* The scheduler places a Ready task on a free CPU.
Dispatch(t) ==
    /\ st[t] = "ready"
    /\ \E c \in Cpus:
        /\ FreeCpu(c)
        /\ cpuOf' = [cpuOf EXCEPT ![t] = c]
    /\ st' = [st EXCEPT ![t] = "run"]
    /\ UNCHANGED <<owner, wph, oph, named, hint, preempted, claimed, aHeld>>

\* The holder is preempted once while it still holds the lock.
PreemptOwner ==
    /\ ~preempted
    /\ oph = "held"
    /\ st["o"] = "run"
    /\ st' = [st EXCEPT !["o"] = "ready"]
    /\ cpuOf' = [cpuOf EXCEPT !["o"] = 0]
    /\ preempted' = TRUE
    /\ UNCHANGED <<owner, wph, oph, named, hint, claimed, aHeld>>

\* task_mutex_try: compare-and-swap the owner into a free word.
Try ==
    /\ WRuns
    /\ wph = "try"
    /\ owner' = IF owner = "none" THEN "w" ELSE owner
    /\ wph' = IF owner = "none" THEN "acquired" ELSE "spin"
    /\ UNCHANGED <<st, cpuOf, oph, named, hint, preempted, claimed, aHeld>>

\* One spin iteration ends: the word became free, or the owner it names is
\* not running, so the waiter stops spinning. While the owner runs, the
\* fixed spin takes no step (it keeps re-reading). The blind control keeps
\* spinning until the word is free.
SpinExit ==
    /\ WRuns
    /\ wph = "spin"
    /\ IF SPIN_BLIND THEN owner = "none" ELSE ~OwnerRunning
    /\ wph' = IF owner = "none" THEN "try" ELSE "register"
    /\ UNCHANGED <<owner, st, cpuOf, oph, named, hint, preempted, claimed, aHeld>>

\* Register the exact lock key, then publish the hint with a release store.
\* In the flag-word mode the bit is set by a compare-and-swap on the held
\* word; a word found free sends the waiter back to its first try.
Register ==
    /\ WRuns
    /\ wph = "register"
    /\ IF FLAG_WORD /\ owner = "none"
          THEN /\ wph' = "try"
               /\ UNCHANGED <<named, hint>>
          ELSE /\ named' = TRUE
               /\ hint' = IF PUBLISH_HINT THEN TRUE ELSE hint
               /\ wph' = "retry"
    /\ UNCHANGED <<owner, st, cpuOf, oph, preempted, claimed, aHeld>>

\* The acquire retry after publication.
Retry ==
    /\ WRuns
    /\ wph = "retry"
    /\ owner' = IF owner = "none" THEN "w" ELSE owner
    /\ wph' = IF owner = "none" THEN "acquired" ELSE "park"
    /\ UNCHANGED <<st, cpuOf, oph, named, hint, preempted, claimed, aHeld>>

\* The scheduler rechecks the registration under the run lock before
\* publishing Blocked; a wake that already took the name means try again.
Park ==
    /\ WRuns
    /\ wph = "park"
    /\ IF named
          THEN /\ st' = [st EXCEPT !["w"] = "blocked"]
               /\ cpuOf' = [cpuOf EXCEPT !["w"] = 0]
               /\ wph' = "blocked"
          ELSE /\ wph' = "try"
               /\ UNCHANGED <<st, cpuOf>>
    /\ UNCHANGED <<owner, oph, named, hint, preempted, claimed, aHeld>>

\* E2 (a): the park found no ordinary stack. The registration is dropped
\* (a hint left behind only costs a spurious wake) and the waiter spins.
ParkFails ==
    /\ PARK_CAN_FAIL
    /\ WRuns
    /\ wph = "park"
    /\ named
    /\ named' = FALSE
    /\ wph' = "fallback"
    /\ UNCHANGED <<owner, st, cpuOf, oph, hint, preempted, claimed, aHeld>>

\* The fallback spin ends when the word is free.
FallbackExit ==
    /\ WRuns
    /\ wph = "fallback"
    /\ owner = "none"
    /\ wph' = "try"
    /\ UNCHANGED <<owner, st, cpuOf, oph, named, hint, preempted, claimed, aHeld>>

\* The fallback spin runs with the preempt count at zero.
PreemptWaiter ==
    /\ wph = "fallback"
    /\ st["w"] = "run"
    /\ st' = [st EXCEPT !["w"] = "ready"]
    /\ cpuOf' = [cpuOf EXCEPT !["w"] = 0]
    /\ UNCHANGED <<owner, wph, oph, named, hint, preempted, claimed, aHeld>>

Acquired ==
    /\ WRuns
    /\ wph = "acquired"
    /\ named' = FALSE
    /\ wph' = "done"
    /\ UNCHANGED <<owner, st, cpuOf, oph, hint, preempted, claimed, aHeld>>

\* The release stores a free word before it reads the hint. In the
\* flag-word mode it swaps in the free word and claims the bit the swap
\* returns; the planted plain store clears the bit unread.
Unlock ==
    /\ st["o"] = "run"
    /\ oph = "held"
    /\ ~aHeld
    /\ owner' = "none"
    /\ oph' = "check"
    /\ IF FLAG_WORD
          THEN /\ hint' = FALSE
               /\ claimed' = (hint /\ ~PLAIN_RELEASE)
          ELSE UNCHANGED <<hint, claimed>>
    /\ UNCHANGED <<st, cpuOf, wph, named, preempted, aHeld>>

\* #1586: the owner releases its other lock A first. Its waiters are
\* registered under the same owner tag, so the wake reaches a waiter of the
\* lock still held; that waiter must retry, not enter. (A's own release
\* and check are one step here: A has no waiter of its own.)
UnlockOther ==
    /\ aHeld
    /\ st["o"] = "run"
    /\ oph = "held"
    /\ aHeld' = FALSE
    /\ named' = IF named THEN FALSE ELSE named
    /\ IF named /\ st["w"] = "blocked"
          THEN /\ st' = [st EXCEPT !["w"] = "ready"]
               /\ wph' = IF ENTER_ON_WAKE THEN "acquired" ELSE "try"
          ELSE UNCHANGED <<st, wph>>
    /\ UNCHANGED <<owner, cpuOf, oph, hint, preempted, claimed>>

\* A claimed hint wakes the registered waiter.
Claim == IF FLAG_WORD THEN claimed ELSE hint

CheckHint ==
    /\ oph = "check"
    /\ oph' = "done"
    /\ hint' = IF FLAG_WORD THEN hint ELSE FALSE
    /\ claimed' = FALSE
    /\ named' = IF Claim THEN FALSE ELSE named
    /\ IF Claim /\ st["w"] = "blocked"
          THEN /\ st' = [st EXCEPT !["w"] = "ready"]
               /\ wph' = "try"
          ELSE UNCHANGED <<st, wph>>
    /\ UNCHANGED <<owner, cpuOf, preempted, aHeld>>

\* The owner's syscall returns and it leaves its CPU.
OwnerExit ==
    /\ oph = "done"
    /\ st["o"] = "run"
    /\ st' = [st EXCEPT !["o"] = "exited"]
    /\ cpuOf' = [cpuOf EXCEPT !["o"] = 0]
    /\ UNCHANGED <<owner, wph, oph, named, hint, preempted, claimed, aHeld>>

Next ==
    \/ \E t \in Tasks: Dispatch(t)
    \/ PreemptOwner
    \/ Try \/ SpinExit \/ Register \/ Retry \/ Park \/ Acquired
    \/ ParkFails \/ FallbackExit \/ PreemptWaiter
    \/ UnlockOther \/ Unlock \/ CheckHint \/ OwnerExit
    \* A spinning waiter keeps re-reading the word, and a finished run
    \* stays finished: stuttering steps, so Apalache's deadlock check does
    \* not report either as a dead end.
    \/ (wph = "spin" /\ owner # "none" /\ UNCHANGED vars)
    \/ (wph = "fallback" /\ owner # "none" /\ UNCHANGED vars)
    \/ (wph = "done" /\ UNCHANGED vars)

\* A Ready owner is dispatched whenever a CPU keeps coming free, and a
\* fallback spinner that keeps getting its CPU back eventually sees the free
\* word: preemption is a timer, not a step taken at every instant.
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
            /\ SF_vars(Dispatch("o")) /\ SF_vars(FallbackExit)

NoLostWakeup == st["w"] = "blocked" => (owner # "none" \/ oph = "check")
\* The waiter is inside only with the lock word naming it.
MutualExclusion == wph \in {"acquired", "done"} => owner = "w"
Safety == NoLostWakeup /\ MutualExclusion
WaiterProgresses == <>(wph = "done")

\* Apalache uses Boolean-valued initializers for each configuration.
CInitFixed == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = FALSE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFixed2 == NCPU = 2 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = FALSE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitNoHint == NCPU = 1 /\ PUBLISH_HINT = FALSE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = FALSE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitBlindSpin == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = TRUE
    /\ FLAG_WORD = FALSE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFlag == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFlag2 == NCPU = 2 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFallback == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = FALSE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = TRUE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFlagFallback == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = TRUE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFlagNoBit == NCPU = 1 /\ PUBLISH_HINT = FALSE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitFlagStore == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = TRUE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = FALSE /\ ENTER_ON_WAKE = FALSE
CInitNested == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = TRUE
    /\ NESTED = TRUE /\ ENTER_ON_WAKE = FALSE
\* Two CPUs without the fallback: the spec's fairness covers the fallback
\* spin only on one CPU, as flag2 and flagfallback already split it.
CInitNested2 == NCPU = 2 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = TRUE /\ ENTER_ON_WAKE = FALSE
CInitEnterOnWake == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
    /\ FLAG_WORD = TRUE /\ PLAIN_RELEASE = FALSE /\ PARK_CAN_FAIL = FALSE
    /\ NESTED = TRUE /\ ENTER_ON_WAKE = TRUE

=============================================================================
