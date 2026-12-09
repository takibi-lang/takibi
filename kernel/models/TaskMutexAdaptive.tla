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
   whatever the owner's state (no progress on one CPU). *)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    NCPU,
    \* @type: Bool;
    PUBLISH_HINT,
    \* @type: Bool;
    SPIN_BLIND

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
    preempted

vars == <<owner, st, cpuOf, wph, oph, named, hint, preempted>>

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

\* The scheduler places a Ready task on a free CPU.
Dispatch(t) ==
    /\ st[t] = "ready"
    /\ \E c \in Cpus:
        /\ FreeCpu(c)
        /\ cpuOf' = [cpuOf EXCEPT ![t] = c]
    /\ st' = [st EXCEPT ![t] = "run"]
    /\ UNCHANGED <<owner, wph, oph, named, hint, preempted>>

\* The holder is preempted once while it still holds the lock.
PreemptOwner ==
    /\ ~preempted
    /\ oph = "held"
    /\ st["o"] = "run"
    /\ st' = [st EXCEPT !["o"] = "ready"]
    /\ cpuOf' = [cpuOf EXCEPT !["o"] = 0]
    /\ preempted' = TRUE
    /\ UNCHANGED <<owner, wph, oph, named, hint>>

\* task_mutex_try: compare-and-swap the owner into a free word.
Try ==
    /\ WRuns
    /\ wph = "try"
    /\ owner' = IF owner = "none" THEN "w" ELSE owner
    /\ wph' = IF owner = "none" THEN "acquired" ELSE "spin"
    /\ UNCHANGED <<st, cpuOf, oph, named, hint, preempted>>

\* One spin iteration ends: the word became free, or the owner it names is
\* not running, so the waiter stops spinning. While the owner runs, the
\* fixed spin takes no step (it keeps re-reading). The blind control keeps
\* spinning until the word is free.
SpinExit ==
    /\ WRuns
    /\ wph = "spin"
    /\ IF SPIN_BLIND THEN owner = "none" ELSE ~OwnerRunning
    /\ wph' = IF owner = "none" THEN "try" ELSE "register"
    /\ UNCHANGED <<owner, st, cpuOf, oph, named, hint, preempted>>

\* Register the exact lock key, then publish the hint with a release store.
Register ==
    /\ WRuns
    /\ wph = "register"
    /\ named' = TRUE
    /\ hint' = IF PUBLISH_HINT THEN TRUE ELSE hint
    /\ wph' = "retry"
    /\ UNCHANGED <<owner, st, cpuOf, oph, preempted>>

\* The acquire retry after publication.
Retry ==
    /\ WRuns
    /\ wph = "retry"
    /\ owner' = IF owner = "none" THEN "w" ELSE owner
    /\ wph' = IF owner = "none" THEN "acquired" ELSE "park"
    /\ UNCHANGED <<st, cpuOf, oph, named, hint, preempted>>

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
    /\ UNCHANGED <<owner, oph, named, hint, preempted>>

Acquired ==
    /\ WRuns
    /\ wph = "acquired"
    /\ named' = FALSE
    /\ wph' = "done"
    /\ UNCHANGED <<owner, st, cpuOf, oph, hint, preempted>>

\* The release stores a free word before it reads the hint.
Unlock ==
    /\ st["o"] = "run"
    /\ oph = "held"
    /\ owner' = "none"
    /\ oph' = "check"
    /\ UNCHANGED <<st, cpuOf, wph, named, hint, preempted>>

\* A claimed hint wakes the registered waiter.
CheckHint ==
    /\ oph = "check"
    /\ oph' = "done"
    /\ hint' = FALSE
    /\ named' = IF hint THEN FALSE ELSE named
    /\ IF hint /\ st["w"] = "blocked"
          THEN /\ st' = [st EXCEPT !["w"] = "ready"]
               /\ wph' = "try"
          ELSE UNCHANGED <<st, wph>>
    /\ UNCHANGED <<owner, cpuOf, preempted>>

\* The owner's syscall returns and it leaves its CPU.
OwnerExit ==
    /\ oph = "done"
    /\ st["o"] = "run"
    /\ st' = [st EXCEPT !["o"] = "exited"]
    /\ cpuOf' = [cpuOf EXCEPT !["o"] = 0]
    /\ UNCHANGED <<owner, wph, oph, named, hint, preempted>>

Next ==
    \/ \E t \in Tasks: Dispatch(t)
    \/ PreemptOwner
    \/ Try \/ SpinExit \/ Register \/ Retry \/ Park \/ Acquired
    \/ Unlock \/ CheckHint \/ OwnerExit
    \* A spinning waiter keeps re-reading the word, and a finished run
    \* stays finished: stuttering steps, so Apalache's deadlock check does
    \* not report either as a dead end.
    \/ (wph = "spin" /\ owner # "none" /\ UNCHANGED vars)
    \/ (wph = "done" /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

NoLostWakeup == st["w"] = "blocked" => (owner # "none" \/ oph = "check")
Safety == NoLostWakeup
WaiterProgresses == <>(wph = "done")

\* Apalache uses Boolean-valued initializers for each configuration.
CInitFixed == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
CInitFixed2 == NCPU = 2 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = FALSE
CInitNoHint == NCPU = 1 /\ PUBLISH_HINT = FALSE /\ SPIN_BLIND = FALSE
CInitBlindSpin == NCPU = 1 /\ PUBLISH_HINT = TRUE /\ SPIN_BLIND = TRUE

=============================================================================
