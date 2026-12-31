------------------------------ MODULE EpollWait ------------------------------
(***************************************************************************)
(* GitHub issue #2381: a wait on an epoll instance (kernel/kernel/epoll.tkb *)
(* and the syscall_epoll functions), which is two wait queues in a row:    *)
(* a record's, where the instance has an entry that stays between the      *)
(* calls, and the instance's own, where the waiter has one for the call.  *)
(* Linux's ep_poll_callback and ep_poll (fs/eventpoll.c).                  *)
(*                                                                         *)
(* One waiter, one instance, one record. A pass of the waiter looks at     *)
(* the item, registers on the instance, looks again and sleeps. A look is *)
(* two steps: make sure of the entry on the record (Watch), then read the *)
(* record's state (Look). A change of the record (Event) owes a walk of   *)
(* its queue (WalkRecord), which, for the instance's entry, owes a walk of *)
(* the instance's (WalkInstance): a Blocked waiter runs, a Running one     *)
(* gets triggered. Another thread adds the item with epoll_ctl (Add) at    *)
(* any time, the condition true already or not, and then walks the        *)
(* instance's queue too. A reported condition is consumed by the caller,  *)
(* or left: level-triggered, it is then reported again.                   *)
(*                                                                         *)
(* NoLostWakeup: the waiter is never Blocked while the item's condition    *)
(* holds and no walk is owed.                                              *)
(*                                                                         *)
(* Controls: lookfirst (WATCHFIRST = FALSE) reads the state before it      *)
(* makes sure of the entry, so a change in between is seen by neither;    *)
(* norecheck (RECHECK = FALSE) sleeps straight after registering on the    *)
(* instance; nonotify (NOTIFY = FALSE) adds an item that is ready without *)
(* a walk.                                                                 *)
(*                                                                         *)
(* Not modelled: several items or waiters (each entry is walked on its     *)
(* own); a full queue and the terminal, which has none (every tick wakes  *)
(* the sleeper); signals and the deadline (the sleep is ppoll's:          *)
(* WaitQueue.tla); the close (Linux's too says nothing of a wait on a     *)
(* descriptor that is closed meanwhile).                                   *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    EVENTS,      \* changes that make the condition true, in all
    \* @type: Int;
    ROUNDS,      \* waits that the caller makes
    \* @type: Bool;
    WATCHFIRST,  \* a look makes sure of the entry before it reads the state
    \* @type: Bool;
    RECHECK,     \* the waiter looks again after it registers
    \* @type: Bool;
    NOTIFY       \* epoll_ctl walks the instance's queue

VARIABLES
    \* @type: Bool;
    cond,        \* the record's state is one that the item asks for
    \* @type: Int;
    events,
    \* @type: Int;
    owedRecord,  \* walks of the record's queue owed by its changes
    \* @type: Int;
    owedInstance,\* walks of the instance's queue owed
    \* @type: Bool;
    item,        \* epoll_ctl added the item
    \* @type: Bool;
    watch,       \* the instance's entry is on the record's queue
    \* @type: Bool;
    waiting,     \* the waiter's entry is on the instance's queue
    \* @type: Bool;
    triggered,   \* a walk found the waiter Running since the pass began
    \* @type: Str;
    wpc,
    \* @type: Bool;
    second,      \* the pass has registered: this is its second look
    \* @type: Bool;
    seen,        \* what the look read
    \* @type: Int;
    round

vars == <<cond, events, owedRecord, owedInstance, item, watch, waiting,
          triggered, wpc, second, seen, round>>

LookStart == IF WATCHFIRST THEN "watch" ELSE "look"

Init ==
    /\ cond = FALSE /\ events = 0 /\ owedRecord = 0 /\ owedInstance = 0
    /\ item = FALSE /\ watch = FALSE /\ waiting = FALSE /\ triggered = FALSE
    /\ wpc = "begin" /\ second = FALSE /\ seen = FALSE /\ round = 1

\* A pass: no walk has found this waiter yet.
Begin ==
    /\ wpc = "begin"
    /\ triggered' = FALSE /\ second' = FALSE /\ seen' = FALSE
    /\ wpc' = LookStart
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, watch,
                   waiting, round>>

\* The item's entry on the record's queue, under the record's lock.
Watch ==
    /\ wpc = "watch"
    /\ watch' = (watch \/ item)
    /\ wpc' = IF WATCHFIRST THEN "look" ELSE "decide"
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, waiting,
                   triggered, second, seen, round>>

\* The record's state; an item that the instance has no entry for yet, since
\* it was added after Watch, is not looked at.
Look ==
    /\ wpc = "look"
    /\ seen' = (item /\ cond /\ (watch \/ ~WATCHFIRST))
    /\ wpc' = IF WATCHFIRST THEN "decide" ELSE "watch"
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, watch,
                   waiting, triggered, second, round>>

Decide ==
    /\ wpc = "decide"
    /\ wpc' = IF seen THEN "ready"
              ELSE IF second THEN "sleep"
              ELSE "register"
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, watch,
                   waiting, triggered, second, seen, round>>

\* The waiter's entry on the instance's queue.
Register ==
    /\ wpc = "register"
    /\ waiting' = TRUE /\ second' = TRUE
    /\ wpc' = IF RECHECK THEN LookStart ELSE "sleep"
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, watch,
                   triggered, seen, round>>

\* Under the run lock: Blocked unless a walk has found the waiter Running.
Sleep ==
    /\ wpc = "sleep"
    /\ IF triggered
          THEN /\ wpc' = "begin" /\ waiting' = FALSE
          ELSE /\ wpc' = "blocked" /\ UNCHANGED waiting
    /\ UNCHANGED <<cond, events, owedRecord, owedInstance, item, watch,
                   triggered, second, seen, round>>

\* The call reports the item, and the caller reads what is there or does not.
Report ==
    /\ wpc = "ready"
    /\ waiting' = FALSE
    /\ cond' \in {cond, FALSE}
    /\ IF round < ROUNDS
          THEN /\ wpc' = "begin" /\ round' = round + 1
          ELSE /\ wpc' = "done" /\ UNCHANGED round
    /\ UNCHANGED <<events, owedRecord, owedInstance, item, watch, triggered,
                   second, seen>>

Event ==
    /\ events < EVENTS /\ cond = FALSE
    /\ cond' = TRUE
    /\ events' = events + 1
    /\ owedRecord' = owedRecord + 1
    /\ UNCHANGED <<owedInstance, item, watch, waiting, triggered, wpc, second,
                   seen, round>>

WalkRecord ==
    /\ owedRecord > 0
    /\ owedRecord' = owedRecord - 1
    /\ owedInstance' = IF watch THEN owedInstance + 1 ELSE owedInstance
    /\ UNCHANGED <<cond, events, item, watch, waiting, triggered, wpc, second,
                   seen, round>>

WalkInstance ==
    /\ owedInstance > 0
    /\ owedInstance' = owedInstance - 1
    /\ IF waiting /\ wpc = "blocked"
          THEN /\ wpc' = "begin" /\ waiting' = FALSE /\ UNCHANGED triggered
          ELSE /\ triggered' = (triggered \/ waiting)
               /\ UNCHANGED <<wpc, waiting>>
    /\ UNCHANGED <<cond, events, owedRecord, item, watch, second, seen, round>>

Add ==
    /\ item = FALSE
    /\ item' = TRUE
    /\ owedInstance' = IF NOTIFY THEN owedInstance + 1 ELSE owedInstance
    /\ UNCHANGED <<cond, events, owedRecord, watch, waiting, triggered, wpc,
                   second, seen, round>>

\* Nothing acts again: the waiter has finished, or sleeps, which is a correct
\* wait when NoLostWakeup holds.
Quiet ==
    /\ (events = EVENTS \/ cond) /\ owedRecord = 0 /\ owedInstance = 0 /\ item
    /\ wpc \in {"done", "blocked"}
    /\ UNCHANGED vars

Next == Begin \/ Watch \/ Look \/ Decide \/ Register \/ Sleep \/ Report
        \/ Event \/ WalkRecord \/ WalkInstance \/ Add \/ Quiet

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ cond \in BOOLEAN /\ item \in BOOLEAN /\ watch \in BOOLEAN
    /\ waiting \in BOOLEAN /\ triggered \in BOOLEAN /\ second \in BOOLEAN
    /\ seen \in BOOLEAN
    /\ events \in 0 .. EVENTS /\ owedRecord \in 0 .. EVENTS
    /\ owedInstance \in 0 .. EVENTS + 1
    /\ round \in 1 .. ROUNDS
    /\ wpc \in {"begin", "watch", "look", "decide", "register", "sleep",
               "blocked", "ready", "done"}

\* Blocked beside a ready item with no walk left to wake it.
NoLostWakeup ==
    ~(wpc = "blocked" /\ item /\ cond /\ owedRecord = 0 /\ owedInstance = 0)

\* A sleeper is one that the instance's queue can reach.
BlockedRegistered ==
    wpc = "blocked" => waiting

Safety == TypeOK /\ NoLostWakeup /\ BlockedRegistered

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(watchfirst, recheck, notify) ==
    EVENTS = 2 /\ ROUNDS = 2 /\ WATCHFIRST = watchfirst /\ RECHECK = recheck
    /\ NOTIFY = notify

CInitFixed == CInitBase(TRUE, TRUE, TRUE)
CInitLookFirst == CInitBase(FALSE, TRUE, TRUE)
CInitNoRecheck == CInitBase(TRUE, FALSE, TRUE)
CInitNoNotify == CInitBase(TRUE, TRUE, FALSE)

=============================================================================
