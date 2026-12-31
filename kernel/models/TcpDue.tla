------------------------------- MODULE TcpDue -------------------------------
(***************************************************************************)
(* GitHub issue #1957: the time at which the TCP pump must run though      *)
(* nobody asks (kernel/net/tcp.tkb, tcp_due_at; kernel/net/tcp_pump.tkb,   *)
(* tcp_serve_due).                                                         *)
(*                                                                         *)
(* CONNS connections, each with a time of its own (due, 0 for none). The   *)
(* pump alone writes the one word that the tick compares (soonest). It     *)
(* sets the word to 0, reads each connection's time in turn, and stores    *)
(* the earliest. A holder writes its connection's time when it lets go,    *)
(* then reads the word: when that is 0 or later than its own time, it      *)
(* notes work, and the pump looks once more. Between the two halves of     *)
(* each side is a full barrier, so the steps are interleaved here.         *)
(*                                                                         *)
(* NothingForgotten: when the pump is done and no holder is between its    *)
(* two steps, every connection that has a time is covered: by the word, or *)
(* by work that is noted.                                                  *)
(*                                                                         *)
(* Control: keepold, the pump leaves the old word in place while it looks. *)
(* A holder that finds it earlier than its own time notes nothing, and the *)
(* pump then puts a later time, or none, in its place.                     *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Set(Int);
    CONNS,
    \* @type: Int;
    HOLDS,
    \* @type: Bool;
    CLEARS

VARIABLES
    \* @type: Int -> Int;
    due,
    \* @type: Int -> Str;
    holder,     \* "idle" or "looks", after it wrote its time
    \* @type: Int;
    holds,
    \* @type: Int;
    soonest,
    \* @type: Bool;
    work,
    \* @type: Str;
    pump,       \* "idle", "walk"
    \* @type: Set(Int);
    left,       \* connections that the walk has still to read
    \* @type: Int;
    earliest

vars == <<due, holder, holds, soonest, work, pump, left, earliest>>

Earlier(a, b) == IF a = 0 THEN b ELSE IF b = 0 \/ a < b THEN a ELSE b

Init ==
    /\ due = [c \in CONNS |-> 0]
    /\ holder = [c \in CONNS |-> "idle"]
    /\ holds = 0 /\ soonest = 0 /\ work = FALSE
    /\ pump = "idle" /\ left = {} /\ earliest = 0

\* tcp_connection_release_due: the time, and then the lock.
HolderWrites(c) ==
    /\ holder[c] = "idle" /\ holds < HOLDS
    /\ holds' = holds + 1
    /\ \E t \in 0..2 : due' = [due EXCEPT ![c] = t]
    /\ holder' = [holder EXCEPT ![c] = "looks"]
    /\ UNCHANGED <<soonest, work, pump, left, earliest>>

\* tcp_connection_release.
HolderLooks(c) ==
    /\ holder[c] = "looks"
    /\ holder' = [holder EXCEPT ![c] = "idle"]
    /\ work' = (work \/ (due[c] # 0 /\ (soonest = 0 \/ due[c] < soonest)))
    /\ UNCHANGED <<due, holds, soonest, pump, left, earliest>>

\* The pump comes for noted work, or for a time that has passed.
PumpStarts ==
    /\ pump = "idle" /\ (work \/ soonest # 0)
    /\ pump' = "walk" /\ work' = FALSE
    /\ soonest' = (IF CLEARS THEN 0 ELSE soonest)
    /\ left' = CONNS /\ earliest' = 0
    /\ UNCHANGED <<due, holder, holds>>

PumpReads(c) ==
    /\ pump = "walk" /\ c \in left
    /\ left' = left \ {c}
    /\ earliest' = Earlier(earliest, due[c])
    /\ UNCHANGED <<due, holder, holds, soonest, work, pump>>

PumpStores ==
    /\ pump = "walk" /\ left = {}
    /\ pump' = "idle" /\ soonest' = earliest
    /\ UNCHANGED <<due, holder, holds, work, left, earliest>>

Next ==
    \/ PumpStarts \/ PumpStores
    \/ \E c \in CONNS : HolderWrites(c) \/ HolderLooks(c) \/ PumpReads(c)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ due \in [CONNS -> 0..2] /\ holder \in [CONNS -> {"idle", "looks"}]
    /\ holds \in 0..HOLDS /\ soonest \in 0..2 /\ earliest \in 0..2
    /\ work \in BOOLEAN /\ pump \in {"idle", "walk"} /\ left \subseteq CONNS

NothingForgotten ==
    (pump = "idle" /\ work = FALSE) =>
        \A c \in CONNS : (due[c] # 0 /\ holder[c] = "idle") =>
            (soonest # 0 /\ soonest <= due[c])
Safety == TypeOK /\ NothingForgotten

CInitFixed == CONNS = {1, 2} /\ HOLDS = 4 /\ CLEARS = TRUE
CInitKeepOld == CONNS = {1, 2} /\ HOLDS = 4 /\ CLEARS = FALSE
=============================================================================
