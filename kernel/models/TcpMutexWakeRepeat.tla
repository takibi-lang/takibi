--------------------------- MODULE TcpMutexWakeRepeat ---------------------------
(* Two waiters can also acquire and release while older wake checks remain outstanding. *)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    CLEAR_EARLY,
    \* @type: Bool;
    PUBLISH_HINT

Waiters == {"a", "b"}

VARIABLES
    \* @type: Str;
    owner,
    \* @type: Bool;
    hint,
    \* @type: Int;
    checkDue,
    \* @type: Int;
    claimDue,
    \* @type: Int;
    wakeDue,
    \* @type: Str -> Str;
    phase,
    \* @type: Str -> Bool;
    named

vars == <<owner, hint, checkDue, claimDue, wakeDue, phase, named>>

Held == owner # "none"

Init ==
    /\ owner = "initial"
    /\ hint = FALSE
    /\ checkDue = 0
    /\ claimDue = 0
    /\ wakeDue = 0
    /\ phase = [p \in Waiters |-> "new"]
    /\ named = [p \in Waiters |-> FALSE]

\* An uncontended first try needs no scheduler registration. A Busy result
\* must register and try again before it can publish Blocked.
FastTry(p) ==
    /\ phase[p] = "new"
    /\ phase' = [phase EXCEPT ![p] = IF Held THEN "retry" ELSE "done"]
    /\ owner' = IF Held THEN owner ELSE p
    /\ UNCHANGED <<hint, checkDue, claimDue, wakeDue, named>>

Register(p) ==
    /\ phase[p] = "retry"
    /\ phase' = [phase EXCEPT ![p] = "registered"]
    /\ named' = [named EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<owner, hint, checkDue, claimDue, wakeDue>>

\* The release store precedes the second acquire attempt. The matching
\* AArch64 litmus checks the hardware ordering against the unlock/load pair.
PublishHint(p) ==
    /\ phase[p] = "registered"
    /\ phase' = [phase EXCEPT ![p] = "try"]
    /\ hint' = IF PUBLISH_HINT THEN TRUE ELSE hint
    /\ UNCHANGED <<owner, checkDue, claimDue, wakeDue, named>>

TryAcquire(p) ==
    /\ phase[p] = "try"
    /\ phase' = [phase EXCEPT ![p] = IF Held THEN "busy" ELSE "acquired"]
    /\ owner' = IF Held THEN owner ELSE p
    /\ UNCHANGED <<hint, checkDue, claimDue, wakeDue, named>>

ClearAcquired(p) ==
    /\ phase[p] = "acquired"
    /\ phase' = [phase EXCEPT ![p] = "done"]
    /\ named' = [named EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<owner, hint, checkDue, claimDue, wakeDue>>

PublishBlocked(p) ==
    /\ phase[p] = "busy"
    /\ phase' = [phase EXCEPT ![p] = IF named[p] THEN "blocked" ELSE "retry"]
    /\ UNCHANGED <<owner, hint, checkDue, claimDue, wakeDue, named>>

Unlock ==
    /\ Held
    /\ IF owner \in Waiters THEN phase[owner] = "done" ELSE owner = "initial"
    /\ owner' = "none"
    /\ checkDue' = checkDue + 1
    /\ UNCHANGED <<hint, claimDue, wakeDue, phase, named>>

CheckHint ==
    /\ checkDue > 0
    /\ checkDue' = checkDue - 1
    /\ claimDue' = IF hint THEN claimDue + 1 ELSE claimDue
    /\ UNCHANGED <<owner, hint, wakeDue, phase, named>>

ClaimHint ==
    /\ claimDue > 0
    /\ claimDue' = claimDue - 1
    /\ wakeDue' = IF hint THEN wakeDue + 1 ELSE wakeDue
    /\ hint' = FALSE
    /\ UNCHANGED <<owner, checkDue, phase, named>>

Notify ==
    /\ wakeDue > 0
    /\ wakeDue' = wakeDue - 1
    /\ UNCHANGED <<owner, hint, checkDue, claimDue>>
    /\ phase' = [p \in Waiters |->
         IF named[p] /\ phase[p] = "blocked" THEN "retry" ELSE phase[p]]
    /\ named' = [p \in Waiters |->
         named[p] /\ ~CLEAR_EARLY /\ phase[p] # "blocked"]

Next ==
    \/ Unlock
    \/ CheckHint
    \/ ClaimHint
    \/ Notify
    \/ \E p \in Waiters: FastTry(p) \/ Register(p) \/ PublishHint(p) \/ TryAcquire(p) \/ ClearAcquired(p) \/ PublishBlocked(p)

Spec == Init /\ [][Next]_vars
NoLostWakeup == (Held \/ checkDue > 0 \/ claimDue > 0 \/ wakeDue > 0) \/ \A p \in Waiters: phase[p] # "blocked"

\* Apalache uses Boolean-valued initializers for each configuration.
CInitFixed == (CLEAR_EARLY = TRUE) /\ (PUBLISH_HINT = TRUE)
CInitNoEarly == (CLEAR_EARLY = FALSE) /\ (PUBLISH_HINT = TRUE)
CInitNoHint == (CLEAR_EARLY = TRUE) /\ (PUBLISH_HINT = FALSE)

=============================================================================
