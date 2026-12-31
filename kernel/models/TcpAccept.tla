----------------------------- MODULE TcpAccept -----------------------------
(***************************************************************************)
(* A TCP listener, its backlog and its accept queue, with delayed and lost *)
(* segments (GitHub issues #876, #1371, #1399, #1945, #1953, #1954, and    *)
(* #1957's one receive path).                                              *)
(*                                                                         *)
(* A SYN makes a child connection that the listener counts, unless it has  *)
(* as many as its backlog admits (tcp_listener_admit). The child answers   *)
(* SYN-ACK and sends it again RETRIES times; past that it ends and leaves   *)
(* the listener. The peer's final ACK, or a data segment, which carries    *)
(* it, completes the child (tcp_child_complete), and accept(2) takes it.   *)
(* Only the pump receives, so one action takes one segment.                *)
(*                                                                         *)
(* Two peers ask one listener that admits one child. P1 goes on with its   *)
(* handshake; P2 sends SYNs and never answers. The network delays every    *)
(* segment and, with NETLOSS, may lose any.                                *)
(*                                                                         *)
(* NoForgottenPeer (#876): a segment of a peer that counts itself connected *)
(* is taken by its child or answered by a reset, never dropped in silence. *)
(* forget (RESETNOBODY = FALSE) is the kernel that had no reset for it.    *)
(* DeliveredAckCompletes (#1371): an ACK that reaches the machine while    *)
(* the child waits for it completes it. busydrop (KEEP = FALSE) drops a    *)
(* segment for a connection whose lock is held (#1399), which breaks it.   *)
(* CountExact (#1961): the listener's count is the children that it has.   *)
(* uncounted (LEAVES = FALSE) does not give back the place of a child that *)
(* ended by itself. BacklogHolds (#1954): never more than it admits.       *)
(* completedonly (COUNTHALF = FALSE) counts completed children only.       *)
(* PollMeansQueued (#1945): POLLIN means that accept would not wait.       *)
(* earlypoll (EARLYPOLL = TRUE) reports it for a half-open child.          *)
(* NoLeak (#1953): a listener that has stopped leaves no child that nobody *)
(* will close. leak (TAKEQUEUE = FALSE) does not close them.               *)
(* PeerAnswered (liveness, without NETLOSS): a connected peer is accepted  *)
(* or reset in the end, or its child waits for accept. busydroplive shows  *)
(* the dropped ACK that nothing draws again.                               *)
(*                                                                         *)
(* kernel/models/README.md maps the actions.                               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    \* @type: Bool;
    RESETNOBODY,
    \* @type: Bool;
    KEEP,
    \* @type: Bool;
    LEAVES,
    \* @type: Bool;
    COUNTHALF,
    \* @type: Bool;
    EARLYPOLL,
    \* @type: Bool;
    TAKEQUEUE,
    \* @type: Bool;
    NETLOSS

\* TCP_SYN_ACK_RETRIES is 5; the shape does not depend on the number.
RETRIES == 2
MAXSYN == 2
MAXBUSY == 1
\* listen(fd, 0).
ADMITS == 1

Peers == {"P1", "P2"}

VARIABLES
    \* @type: Str;
    lsn,      \* "Listen" | "Closing" (asked, not yet seen by the pump) | "Closed"
    \* @type: Int;
    count,    \* the listener's `children`
    \* @type: Str -> Str;
    child,    \* "None" | "SynRcvd" | "Queued" | "Accepted"
    \* @type: Str -> Bool;
    closing,  \* the child was asked to close with its listener
    \* @type: Str -> Int;
    retries,
    \* @type: Str -> Str;
    peer,     \* "Closed" | "SynSent" | "Connected" | "Reset"
    \* @type: Str -> Int;
    syns,
    \* @type: Set(<<Str, Str>>);
    toL,      \* segments on the way to the listener's machine
    \* @type: Set(<<Str, Str>>);
    toP,
    \* @type: Bool;
    silent,   \* a connected peer's segment was dropped with no answer
    \* @type: Bool;
    missed,   \* an ACK came for a waiting child and did not complete it
    \* @type: Int;
    busy

vars == <<lsn, count, child, closing, retries, peer, syns, toL, toP, silent,
          missed, busy>>

Init ==
    /\ lsn = "Listen" /\ count = 0
    /\ child = [p \in Peers |-> "None"]
    /\ closing = [p \in Peers |-> FALSE]
    /\ retries = [p \in Peers |-> 0]
    /\ peer = [p \in Peers |-> "Closed"]
    /\ syns = [p \in Peers |-> 0]
    /\ toL = {} /\ toP = {}
    /\ silent = FALSE /\ missed = FALSE /\ busy = 0

Half == {p \in Peers : child[p] = "SynRcvd"}
Queued == {p \in Peers : child[p] = "Queued"}

----------------------------------------------------------------------------
\* The peers.

\* connect()'s SYN, and its repetitions.
\* @type: (Str) => Bool;
PeerSyn(p) ==
    /\ peer[p] \in {"Closed", "SynSent"} /\ syns[p] < MAXSYN
    /\ peer' = [peer EXCEPT ![p] = "SynSent"]
    /\ syns' = [syns EXCEPT ![p] = @ + 1]
    /\ toL' = toL \cup {<<p, "SYN">>}
    /\ UNCHANGED <<lsn, count, child, closing, retries, toP, silent, missed, busy>>

\* A SYN-ACK connects P1, which answers it, every time. P2 says nothing.
PeerSynAck ==
    /\ <<"P1", "SYNACK">> \in toP
    /\ toP' = toP \ {<<"P1", "SYNACK">>}
    /\ IF peer["P1"] \in {"SynSent", "Connected"}
          THEN /\ peer' = [peer EXCEPT !["P1"] = "Connected"]
               /\ toL' = toL \cup {<<"P1", "ACK">>}
          ELSE UNCHANGED <<peer, toL>>
    /\ UNCHANGED <<lsn, count, child, closing, retries, syns, silent, missed, busy>>

\* @type: (Str) => Bool;
PeerReset(p) ==
    /\ <<p, "RST">> \in toP
    /\ toP' = toP \ {<<p, "RST">>}
    /\ peer' = [peer EXCEPT ![p] = "Reset"]
    /\ UNCHANGED <<lsn, count, child, closing, retries, syns, toL, silent, missed, busy>>

----------------------------------------------------------------------------
\* The pump.

\* The child of p completes.
\* @type: (Str) => Bool;
Complete(p) == child' = [child EXCEPT ![p] = "Queued"]

\* The reset for a segment that nobody takes.
\* @type: (Str) => Bool;
AnswerNobody(p) ==
    /\ toP' = IF RESETNOBODY THEN toP \cup {<<p, "RST">>} ELSE toP
    /\ silent' = (silent \/ (~RESETNOBODY /\ peer[p] = "Connected"))

Admitted ==
    /\ lsn = "Listen"
    /\ (IF COUNTHALF THEN count ELSE Cardinality(Queued)) < ADMITS

\* tcp_frame_input. A SYN for a child that waits asks for the SYN-ACK again.
\* @type: (Str, Str) => Bool;
Input(p, s) ==
    /\ <<p, s>> \in toL
    /\ toL' = toL \ {<<p, s>>}
    /\ IF child[p] # "None"
          THEN /\ IF s = "ACK" /\ child[p] = "SynRcvd"
                     THEN Complete(p)
                     ELSE UNCHANGED child
               /\ toP' = IF s = "SYN" /\ child[p] = "SynRcvd"
                            THEN toP \cup {<<p, "SYNACK">>} ELSE toP
               /\ UNCHANGED <<count, retries, silent>>
          ELSE IF s = "SYN" /\ lsn # "Closed"
          THEN /\ IF Admitted
                     THEN /\ child' = [child EXCEPT ![p] = "SynRcvd"]
                          /\ count' = count + 1
                          /\ retries' = [retries EXCEPT ![p] = 0]
                          /\ toP' = toP \cup {<<p, "SYNACK">>}
                     \* The backlog is full: the peer sends it again.
                     ELSE UNCHANGED <<child, count, retries, toP>>
               /\ UNCHANGED silent
          ELSE /\ AnswerNobody(p)
               /\ UNCHANGED <<child, count, retries>>
    /\ UNCHANGED <<lsn, closing, peer, syns, missed, busy>>

\* #1399: the segment's connection is held. The pump keeps the segment, which
\* changes nothing here (TcpBacklog.tla); without KEEP it is gone.
\* @type: (Str, Str) => Bool;
BusyDrop(p, s) ==
    /\ ~KEEP /\ busy < MAXBUSY
    /\ <<p, s>> \in toL /\ child[p] # "None"
    /\ toL' = toL \ {<<p, s>>}
    /\ busy' = busy + 1
    /\ missed' = (missed \/ (s = "ACK" /\ child[p] = "SynRcvd"))
    /\ UNCHANGED <<lsn, count, child, closing, retries, peer, syns, toP, silent>>

\* The retransmission time of a child that waits for the ACK.
\* @type: (Str) => Bool;
Retry(p) ==
    /\ child[p] = "SynRcvd"
    /\ IF retries[p] < RETRIES
          THEN /\ retries' = [retries EXCEPT ![p] = @ + 1]
               /\ toP' = toP \cup {<<p, "SYNACK">>}
               /\ UNCHANGED <<child, count>>
          ELSE /\ child' = [child EXCEPT ![p] = "None"]
               /\ count' = IF LEAVES THEN count - 1 ELSE count
               /\ UNCHANGED <<retries, toP>>
    /\ UNCHANGED <<lsn, closing, peer, syns, toL, silent, missed, busy>>

\* accept(2): the listener is held, so it takes one at a time.
\* @type: (Str) => Bool;
Accept(p) ==
    /\ lsn = "Listen" /\ child[p] = "Queued"
    /\ child' = [child EXCEPT ![p] = "Accepted"]
    /\ count' = count - 1
    /\ UNCHANGED <<lsn, closing, retries, peer, syns, toL, toP, silent, missed, busy>>

\* shutdown(SHUT_RD) or the last close asks (tcp_connection_close_ask); ...
Stop ==
    /\ lsn = "Listen"
    /\ lsn' = "Closing"
    /\ UNCHANGED <<count, child, closing, retries, peer, syns, toL, toP, silent, missed, busy>>

\* ... the pump closes the listener and asks for each child in the same step
\* (tcp_connection_abandon, tcp_listener_children_close). Only the pump makes
\* children, so none comes in between.
StopSeen ==
    /\ lsn = "Closing"
    /\ lsn' = "Closed"
    /\ closing' = [p \in Peers |-> TAKEQUEUE /\ child[p] \in {"SynRcvd", "Queued"}]
    /\ UNCHANGED <<count, child, retries, peer, syns, toL, toP, silent, missed, busy>>

\* A child that nobody accepted ends, a completed one with a reset.
\* @type: (Str) => Bool;
CloseChild(p) ==
    /\ closing[p]
    /\ closing' = [closing EXCEPT ![p] = FALSE]
    /\ IF child[p] \in {"SynRcvd", "Queued"}
          THEN /\ child' = [child EXCEPT ![p] = "None"]
               /\ count' = count - 1
               /\ toP' = IF child[p] = "Queued" THEN toP \cup {<<p, "RST">>} ELSE toP
          ELSE UNCHANGED <<child, count, toP>>
    /\ UNCHANGED <<lsn, retries, peer, syns, toL, silent, missed, busy>>

----------------------------------------------------------------------------
\* The network loses a segment.
\* @type: (Str, Str) => Bool;
LoseToL(p, s) ==
    /\ NETLOSS /\ <<p, s>> \in toL
    /\ toL' = toL \ {<<p, s>>}
    /\ UNCHANGED <<lsn, count, child, closing, retries, peer, syns, toP, silent, missed, busy>>

\* @type: (Str, Str) => Bool;
LoseToP(p, s) ==
    /\ NETLOSS /\ <<p, s>> \in toP
    /\ toP' = toP \ {<<p, s>>}
    /\ UNCHANGED <<lsn, count, child, closing, retries, peer, syns, toL, silent, missed, busy>>

Next ==
    \/ PeerSynAck \/ Stop \/ StopSeen
    \/ \E p \in Peers :
          \/ PeerSyn(p) \/ PeerReset(p) \/ Retry(p) \/ Accept(p) \/ CloseChild(p)
          \/ \E s \in {"SYN", "ACK"} : Input(p, s) \/ BusyDrop(p, s) \/ LoseToL(p, s)
          \/ \E s \in {"SYNACK", "RST"} : LoseToP(p, s)

Fairness ==
    /\ WF_vars(PeerSynAck) /\ WF_vars(StopSeen)
    /\ \A p \in Peers :
          /\ WF_vars(PeerReset(p)) /\ WF_vars(Retry(p)) /\ WF_vars(Accept(p))
          /\ WF_vars(CloseChild(p))
          /\ \A s \in {"SYN", "ACK"} : WF_vars(Input(p, s))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
TypeOK ==
    /\ lsn \in {"Listen", "Closing", "Closed"} /\ count \in 0 .. 4
    /\ \A p \in Peers :
          /\ child[p] \in {"None", "SynRcvd", "Queued", "Accepted"}
          /\ closing[p] \in BOOLEAN /\ retries[p] \in 0 .. RETRIES
          /\ peer[p] \in {"Closed", "SynSent", "Connected", "Reset"}
          /\ syns[p] \in 0 .. MAXSYN
    /\ silent \in BOOLEAN /\ missed \in BOOLEAN /\ busy \in 0 .. MAXBUSY

NoForgottenPeer == ~silent
DeliveredAckCompletes == ~missed
CountExact == count = Cardinality(Half) + Cardinality(Queued)
BacklogHolds == Cardinality(Half) + Cardinality(Queued) <= ADMITS

PollIn == IF EARLYPOLL THEN count > 0 ELSE Queued # {}
PollMeansQueued == PollIn => \E p \in Peers : child[p] = "Queued"

NoLeak ==
    lsn = "Closed" => \A p \in Peers : child[p] \in {"SynRcvd", "Queued"} => closing[p]

Safety == TypeOK /\ NoForgottenPeer /\ DeliveredAckCompletes /\ CountExact
    /\ BacklogHolds /\ PollMeansQueued /\ NoLeak

\* TLC only.
PeerAnswered ==
    (peer["P1"] = "Connected") ~> (child["P1"] = "Accepted" \/ peer["P1"] = "Reset")

----------------------------------------------------------------------------
(* Constant initializers for Apalache (TLC reads the .cfg files instead). *)

\* @type: (Bool, Bool, Bool, Bool, Bool, Bool, Bool) => Bool;
CInit(resetnobody, keep, leaves, counthalf, earlypoll, takequeue, netloss) ==
    /\ RESETNOBODY = resetnobody /\ KEEP = keep /\ LEAVES = leaves
    /\ COUNTHALF = counthalf /\ EARLYPOLL = earlypoll
    /\ TAKEQUEUE = takequeue /\ NETLOSS = netloss
CInitFixed == CInit(TRUE, TRUE, TRUE, TRUE, FALSE, TRUE, TRUE)
CInitLive == CInit(TRUE, TRUE, TRUE, TRUE, FALSE, TRUE, FALSE)
CInitForget == CInit(FALSE, TRUE, TRUE, TRUE, FALSE, TRUE, TRUE)
CInitBusyDrop == CInit(TRUE, FALSE, TRUE, TRUE, FALSE, TRUE, TRUE)
CInitBusyDropLive == CInit(TRUE, FALSE, TRUE, TRUE, FALSE, TRUE, FALSE)
CInitUncounted == CInit(TRUE, TRUE, FALSE, TRUE, FALSE, TRUE, TRUE)
CInitCompletedOnly == CInit(TRUE, TRUE, TRUE, FALSE, FALSE, TRUE, TRUE)
CInitEarlyPoll == CInit(TRUE, TRUE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitLeak == CInit(TRUE, TRUE, TRUE, TRUE, FALSE, FALSE, TRUE)

=============================================================================
