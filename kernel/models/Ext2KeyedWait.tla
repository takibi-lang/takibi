--------------------------- MODULE Ext2KeyedWait ---------------------------
(* Two waiters race one physical unlock and its exact-key wake. *)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    CLEAR_EARLY

Waiters == {"a", "b"}

VARIABLES
    \* @type: Bool;
    held,
    \* @type: Bool;
    wakeDue,
    \* @type: Str -> Str;
    phase,
    \* @type: Str -> Bool;
    named

vars == <<held, wakeDue, phase, named>>

Init ==
    /\ held = TRUE
    /\ wakeDue = FALSE
    /\ phase = [p \in Waiters |-> "new"]
    /\ named = [p \in Waiters |-> FALSE]

\* An uncontended first try needs no scheduler registration. A Busy result
\* must register and try again before it can publish Blocked.
FastTry(p) ==
    /\ phase[p] = "new"
    /\ phase' = [phase EXCEPT ![p] = IF held THEN "retry" ELSE "done"]
    /\ UNCHANGED <<held, wakeDue, named>>

Register(p) ==
    /\ phase[p] = "retry"
    /\ phase' = [phase EXCEPT ![p] = "try"]
    /\ named' = [named EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<held, wakeDue>>

TryAcquire(p) ==
    /\ phase[p] = "try"
    /\ phase' = [phase EXCEPT ![p] = IF held THEN "busy" ELSE "acquired"]
    /\ UNCHANGED <<held, wakeDue, named>>

ClearAcquired(p) ==
    /\ phase[p] = "acquired"
    /\ phase' = [phase EXCEPT ![p] = "done"]
    /\ named' = [named EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<held, wakeDue>>

PublishBlocked(p) ==
    /\ phase[p] = "busy"
    /\ phase' = [phase EXCEPT ![p] = IF named[p] THEN "blocked" ELSE "retry"]
    /\ UNCHANGED <<held, wakeDue, named>>

Unlock ==
    /\ held
    /\ held' = FALSE
    /\ wakeDue' = TRUE
    /\ UNCHANGED <<phase, named>>

Notify ==
    /\ wakeDue
    /\ wakeDue' = FALSE
    /\ UNCHANGED held
    /\ phase' = [p \in Waiters |->
         IF named[p] /\ phase[p] = "blocked" THEN "retry" ELSE phase[p]]
    /\ named' = [p \in Waiters |->
         named[p] /\ ~CLEAR_EARLY /\ phase[p] # "blocked"]

Next ==
    \/ Unlock
    \/ Notify
    \/ \E p \in Waiters: FastTry(p) \/ Register(p) \/ TryAcquire(p) \/ ClearAcquired(p) \/ PublishBlocked(p)

Spec == Init /\ [][Next]_vars
NoLostWakeup == (held \/ wakeDue) \/ \A p \in Waiters: phase[p] # "blocked"

\* Apalache uses Boolean-valued initializers for each configuration.
CInitFixed == CLEAR_EARLY = TRUE
CInitNoEarly == CLEAR_EARLY = FALSE

=============================================================================
