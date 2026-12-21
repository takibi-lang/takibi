------------------------------ MODULE WaitQueue ------------------------------
(***************************************************************************)
(* GitHub issue #1957 option (B), slice 1: the wait-queue primitive of    *)
(* kernel/lib/wait_queue.tkb and the register -> recheck -> sleep -> wake *)
(* order a poller follows with it (Linux include/linux/wait.h,            *)
(* fs/select.c: poll_wait, do_poll, pollwake, poll_schedule_timeout).     *)
(*                                                                         *)
(* One waiter polls one record. A round: Register adds the waiter's entry *)
(* to the record's head under the record lock and clears the waiter's     *)
(* triggered flag (poll_initwait); Check asks the condition (the fd's     *)
(* poll mask); Sleep publishes Blocked under the run lock unless a wake   *)
(* already set triggered, in which case it checks again (do_poll's loop  *)
(* after poll_schedule_timeout); a woken waiter checks again too. A ready *)
(* check ends the round: the waiter consumes the condition and Finish     *)
(* removes its entry (poll_freewait), discharging the linear              *)
(* WaitQueueRegistration. ROUNDS rounds.                                   *)
(*                                                                         *)
(* A source makes the condition true (Event) and later walks the head     *)
(* (Walk, wait_queue_wake_from with the scheduler's wake): for an entry,  *)
(* a Blocked waiter becomes runnable, a Running one gets triggered. The   *)
(* event and its walk are two actions: a pipe changes its buffer under    *)
(* its lock and wakes after. Another reader may consume the condition     *)
(* first (Steal), so a woken waiter can find nothing and sleep again on   *)
(* the same registration.                                                 *)
(*                                                                         *)
(* NoLostWakeup: the waiter is never Blocked while the condition holds    *)
(* and no walk is still owed.                                              *)
(*                                                                         *)
(* Control: norecheck (RECHECK = FALSE) sleeps straight after Register    *)
(* without asking the condition, so an event whose walk ran before the    *)
(* entry existed is never seen: the planted wake-before-register lost     *)
(* wakeup.                                                                 *)
(* Not modelled: several waiters or records (each entry is woken          *)
(* independently, so one waiter and one head carry the window), a head    *)
(* that is full (the waiter then keeps the per-tick rerun), timeouts and  *)
(* signals (they end a sleep early, never late).                          *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    EVENTS,      \* events a source makes, in all
    \* @type: Int;
    ROUNDS,      \* poll rounds the waiter makes
    \* @type: Bool;
    RECHECK      \* the waiter checks the condition after it registers

VARIABLES
    \* @type: Bool;
    cond,        \* the polled condition (data in a pipe, say)
    \* @type: Int;
    events,      \* events made so far
    \* @type: Int;
    owed,        \* walks owed by events already made
    \* @type: Bool;
    stolen,      \* the other reader has consumed once (bound)
    \* @type: Bool;
    registered,  \* the waiter's entry is in the head
    \* @type: Bool;
    triggered,   \* a walk found the waiter Running since it registered
    \* @type: Str;
    wpc,
    \* @type: Int;
    round

vars == <<cond, events, owed, stolen, registered, triggered, wpc, round>>

Init ==
    /\ cond = FALSE /\ events = 0 /\ owed = 0 /\ stolen = FALSE
    /\ registered = FALSE /\ triggered = FALSE
    /\ wpc = "register" /\ round = 1

\* wait_queue_add under the record lock; poll_initwait clears triggered.
Register ==
    /\ wpc = "register"
    /\ registered' = TRUE
    /\ triggered' = FALSE
    /\ wpc' = IF RECHECK THEN "check" ELSE "sleep"
    /\ UNCHANGED <<cond, events, owed, stolen, round>>

\* The poll mask, read under the record lock.
Check ==
    /\ wpc = "check"
    /\ wpc' = IF cond THEN "ready" ELSE "sleep"
    /\ UNCHANGED <<cond, events, owed, stolen, registered, triggered, round>>

\* Under the run lock: a wake already taken reruns the check; otherwise
\* Blocked. triggered is consumed here, as poll_schedule_timeout does.
Sleep ==
    /\ wpc = "sleep"
    /\ IF triggered
          THEN /\ triggered' = FALSE /\ wpc' = "check"
          ELSE /\ wpc' = "blocked" /\ UNCHANGED triggered
    /\ UNCHANGED <<cond, events, owed, stolen, registered, round>>

\* The ready descriptor is read (the condition consumed) and the entry is
\* removed: wait_queue_remove takes the linear registration.
Finish ==
    /\ wpc = "ready"
    /\ cond' = FALSE
    /\ registered' = FALSE
    /\ IF round < ROUNDS
          THEN /\ wpc' = "register" /\ round' = round + 1
          ELSE /\ wpc' = "done" /\ UNCHANGED round
    /\ UNCHANGED <<events, owed, stolen, triggered>>

\* A source makes the condition true under its own lock; its walk is owed.
Event ==
    /\ events < EVENTS
    /\ cond = FALSE
    /\ cond' = TRUE
    /\ events' = events + 1
    /\ owed' = owed + 1
    /\ UNCHANGED <<stolen, registered, triggered, wpc, round>>

\* The walk: under the record lock, each entry; under the run lock, Blocked
\* becomes runnable (and checks again), Running gets triggered.
Walk ==
    /\ owed > 0
    /\ owed' = owed - 1
    /\ IF registered /\ wpc = "blocked"
          THEN /\ wpc' = "check" /\ UNCHANGED triggered
          ELSE /\ triggered' = (triggered \/ registered) /\ UNCHANGED wpc
    /\ UNCHANGED <<cond, events, stolen, registered, round>>

\* Another reader consumes the condition first.
Steal ==
    /\ cond /\ ~stolen
    /\ cond' = FALSE /\ stolen' = TRUE
    /\ UNCHANGED <<events, owed, registered, triggered, wpc, round>>

\* Every event made and walked: nothing acts again. The waiter has finished,
\* or sleeps with nothing owed and the condition false, which is a correct
\* wait (NoLostWakeup says the condition is false), not a deadlock.
Quiet ==
    /\ events = EVENTS /\ owed = 0
    /\ wpc \in {"done", "blocked"}
    /\ UNCHANGED vars

Next == Register \/ Check \/ Sleep \/ Finish \/ Event \/ Walk \/ Steal \/ Quiet

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ cond \in BOOLEAN /\ stolen \in BOOLEAN
    /\ registered \in BOOLEAN /\ triggered \in BOOLEAN
    /\ events \in 0 .. EVENTS /\ owed \in 0 .. EVENTS
    /\ round \in 1 .. ROUNDS
    /\ wpc \in {"register", "check", "sleep", "blocked", "ready", "done"}

\* Blocked beside a true condition with no walk left to wake it.
NoLostWakeup ==
    ~(wpc = "blocked" /\ cond /\ owed = 0)

\* A sleeper is always one the head can reach.
BlockedRegistered ==
    wpc = "blocked" => registered

Safety == TypeOK /\ NoLostWakeup /\ BlockedRegistered

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(recheck) == EVENTS = 3 /\ ROUNDS = 2 /\ RECHECK = recheck

CInitFixed == CInitBase(TRUE)
CInitNoRecheck == CInitBase(FALSE)

=============================================================================
