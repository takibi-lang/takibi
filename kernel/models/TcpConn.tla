------------------------------ MODULE TcpConn ------------------------------
(***************************************************************************)
(* GitHub issue #1957: one TCP connection from SYN to the last ACK, both   *)
(* ends being kernel/net/tcp_pump.tkb (tcp_segment_input, tcp_output).     *)
(* Over 127.0.0.1 both ends are in this kernel.                            *)
(*                                                                         *)
(* A connects, B listens. A writes DATAA segments and B writes DATAB, each *)
(* of one unit of sequence space, as a SYN and a FIN are. The program at   *)
(* each end writes all it has, reads all that the other writes, and closes *)
(* at any moment after that, so the two may close at the same time. The    *)
(* receive buffer holds WINDOW units. Segments may overtake each other,    *)
(* LOSSES of them are lost, and the retransmission timer fires when nothing *)
(* is on the way and, EXTRA times, earlier than that.                      *)
(*                                                                         *)
(* InOrder: a reader gets the units in order, each once.                   *)
(* EofComplete: it finds the end only after all of them.                   *)
(* NoError: nobody gets an error or a reset, since nobody closes early.    *)
(* NoOverrun: a sender never sends more than its peer said it has room for. *)
(* BothEnd (liveness): both programs end and both records are freed.       *)
(*                                                                         *)
(* Controls: noprobe, a writer that waits for a window with nothing        *)
(* outstanding does not ask for it, so a lost window update stops both     *)
(* ends; finonce, a FIN is not sent again; nowindow, the sender does not   *)
(* look at the window; gapfin, a FIN is taken though data before it is     *)
(* missing; ackspent, a segment that is sent again, or a probe, counts as  *)
(* the ACK that is owed, though the peer may not look at it: two ends that *)
(* each wait for the other's window then ask for ever; oldwindow, an ACK in *)
(* a segment older than the last moves una but leaves the window, which     *)
(* counts from una and then ends beyond the peer's room.                   *)
(*                                                                         *)
(* Not modelled: the values of the timers and the give-up after them (the  *)
(* bound on losses stands for a peer that answers), a second connection    *)
(* with the same ports, resets by a program that closes with unread data,  *)
(* and who runs the steps (TcpBacklog.tla).                                *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    DATAA,
    \* @type: Int;
    DATAB,
    \* @type: Int;
    WINDOW,
    \* @type: Int;
    LOSSES,
    \* @type: Int;
    EXTRA,
    \* @type: Bool;
    PROBE,
    \* @type: Bool;
    FINAGAIN,
    \* @type: Bool;
    LOOKWINDOW,
    \* @type: Bool;
    GAPCHECK,
    \* @type: Bool;
    KEEPOWED,
    \* @type: Bool;
    ACKWINDOW

(*
  @typeAlias: seg = { to: Str, syn: Bool, fin: Bool, rst: Bool, ack: Int,
                      seq: Int, len: Int, win: Int };
  @typeAlias: tcb = { st: Str, una: Int, nxt: Int, wnd: Int, wl1: Int, wl2: Int,
                      rcv: Int, redge: Int, ring: Int, peerfin: Bool,
                      finq: Bool, orphan: Bool, acknow: Bool, error: Bool };
*)
TcpConnAliases == TRUE

VARIABLES
    \* @type: Str -> $tcb;
    t,
    \* @type: Set($seg);
    net,
    \* @type: Str -> Int;
    wrote,
    \* @type: Str -> Int;
    got,
    \* @type: Str -> Bool;
    eof,
    \* @type: Bool;
    disorder,   \* a unit was stored that is not the next one
    \* @type: Bool;
    overrun,    \* a unit came that the buffer has no room for
    \* @type: Int;
    losses,
    \* @type: Int;
    extra

vars == <<t, net, wrote, got, eof, disorder, overrun, losses, extra>>

Ends == {"A", "B"}
\* @type: (Str) => Str;
Peer(e) == IF e = "A" THEN "B" ELSE "A"
\* @type: (Str) => Int;
Data(e) == IF e = "A" THEN DATAA ELSE DATAB

\* No ACK flag: only A's first SYN has none.
NOACK == -1

\* @type: (Str) => $tcb;
Fresh(state) ==
    [st |-> state, una |-> 0, nxt |-> 0, wnd |-> 0, wl1 |-> 0, wl2 |-> 0,
     rcv |-> 0, redge |-> 0, ring |-> 0, peerfin |-> FALSE, finq |-> FALSE,
     orphan |-> FALSE, acknow |-> FALSE, error |-> FALSE]

Init ==
    /\ t = [e \in Ends |-> Fresh(IF e = "A" THEN "Start" ELSE "Listen")]
    /\ net = {}
    /\ wrote = [e \in Ends |-> 0] /\ got = [e \in Ends |-> 0]
    /\ eof = [e \in Ends |-> FALSE]
    /\ disorder = FALSE /\ overrun = FALSE
    /\ losses = 0 /\ extra = 0

\* What is stored and not read, plus what was read, is what has come.
\* @type: ($tcb) => $tcb;
Offered(c) ==
    LET grown == c.rcv + (WINDOW - c.ring) IN
    [c EXCEPT !.redge = IF grown > @ THEN grown ELSE @, !.acknow = FALSE]

\* The same for one that lies before what the peer has: the peer may drop it,
\* or not look at its window, so an ACK that is owed stays owed.
\* @type: ($tcb) => $tcb;
Again(c) == [Offered(c) EXCEPT !.acknow = KEEPOWED /\ c.acknow]

\* A segment that end e, being c, sends now (tcp_header_of).
\* @type: (Str, $tcb, Int, Int, Bool, Bool) => $seg;
Segment(e, c, seq, len, syn, fin) ==
    [to |-> Peer(e), syn |-> syn, fin |-> fin, rst |-> FALSE,
     ack |-> IF c.st = "SynSent" THEN NOACK ELSE c.rcv,
     seq |-> seq, len |-> len, win |-> Offered(c).redge - c.rcv]

\* @type: (Str, $seg) => $seg;
ResetFor(e, s) ==
    [to |-> Peer(e), syn |-> FALSE, fin |-> FALSE, rst |-> TRUE, ack |-> 0,
     seq |-> IF s.ack = NOACK THEN 0 ELSE s.ack, len |-> 0, win |-> 0]

\* What is outstanding longest (tcp_resend_first).
\* @type: (Str, $tcb) => $seg;
First(e, c) ==
    IF c.una = 0 THEN Segment(e, c, 0, 0, TRUE, FALSE)
    ELSE IF c.finq /\ c.una = c.nxt - 1 THEN Segment(e, c, c.una, 0, FALSE, TRUE)
    ELSE Segment(e, c, c.una, 1, FALSE, FALSE)

----------------------------------------------------------------------------
\* The programs.

Connect ==
    /\ t["A"].st = "Start"
    /\ LET c == [t["A"] EXCEPT !.st = "SynSent", !.nxt = 1] IN
          /\ net' = net \cup {Segment("A", c, 0, 0, TRUE, FALSE)}
          /\ t' = [t EXCEPT !["A"] = Offered(c)]
    /\ UNCHANGED <<wrote, got, eof, disorder, overrun, losses, extra>>

\* @type: (Str) => Bool;
MayWrite(e) == t[e].st \in {"Established", "CloseWait"} /\ wrote[e] < Data(e) /\ ~t[e].orphan

\* @type: (Str) => Bool;
Room(e) == ~LOOKWINDOW \/ t[e].nxt - t[e].una < t[e].wnd

\* @type: (Str) => Bool;
Write(e) ==
    /\ MayWrite(e) /\ Room(e)
    /\ wrote' = [wrote EXCEPT ![e] = @ + 1]
    /\ LET c == t[e] IN
          /\ net' = net \cup {Segment(e, c, c.nxt, 1, FALSE, FALSE)}
          /\ t' = [t EXCEPT ![e] = [Offered(c) EXCEPT !.nxt = @ + 1]]
    /\ UNCHANGED <<got, eof, disorder, overrun, losses, extra>>

\* A read that makes room says so (tcp_window_grew).
\* @type: (Str) => Bool;
Read(e) ==
    /\ t[e].ring > 0
    /\ got' = [got EXCEPT ![e] = @ + 1]
    /\ t' = [t EXCEPT ![e].ring = @ - 1, ![e].acknow = TRUE]
    /\ UNCHANGED <<net, wrote, eof, disorder, overrun, losses, extra>>

\* @type: (Str) => Bool;
ReadEof(e) ==
    /\ t[e].ring = 0 /\ t[e].peerfin /\ ~eof[e] /\ ~t[e].orphan
    /\ eof' = [eof EXCEPT ![e] = TRUE]
    /\ UNCHANGED <<t, net, wrote, got, disorder, overrun, losses, extra>>

\* tcp_connection_abandon, tcp_connection_fin.
\* @type: (Str) => Bool;
Close(e) ==
    /\ t[e].st \in {"Established", "CloseWait"} /\ ~t[e].orphan
    /\ wrote[e] = Data(e) /\ got[e] = Data(Peer(e))
    /\ LET c == t[e] IN
          /\ net' = net \cup {Segment(e, c, c.nxt, 0, FALSE, TRUE)}
          /\ t' = [t EXCEPT ![e] =
                [Offered(c) EXCEPT !.nxt = @ + 1, !.finq = TRUE, !.orphan = TRUE,
                    !.st = IF c.st = "Established" THEN "FinWait1" ELSE "LastAck"]]
    /\ UNCHANGED <<wrote, got, eof, disorder, overrun, losses, extra>>

----------------------------------------------------------------------------
\* The timers and the ACK.

\* The timer fires when nothing is on the way, and now and then before.
Late == net = {}

\* @type: (Str) => Bool;
Resend(e) ==
    /\ t[e].st \notin {"Start", "Listen", "Closed"} /\ t[e].una < t[e].nxt
    /\ Late \/ extra < EXTRA
    /\ extra' = IF Late THEN extra ELSE extra + 1
    /\ (FINAGAIN \/ ~First(e, t[e]).fin)
    /\ net' = net \cup {First(e, t[e])}
    /\ t' = [t EXCEPT ![e] = Again(@)]
    /\ UNCHANGED <<wrote, got, eof, disorder, overrun, losses>>

\* A segment that lies before the peer's window: it answers with the window.
\* @type: (Str) => Bool;
Probe(e) ==
    /\ PROBE /\ Late
    /\ MayWrite(e) /\ ~Room(e) /\ t[e].una = t[e].nxt
    /\ net' = net \cup {Segment(e, t[e], t[e].una - 1, 0, FALSE, FALSE)}
    /\ t' = [t EXCEPT ![e] = Again(@)]
    /\ UNCHANGED <<wrote, got, eof, disorder, overrun, losses, extra>>

\* @type: (Str) => Bool;
SendAck(e) ==
    /\ t[e].acknow /\ t[e].st \notin {"Start", "Listen", "Closed"}
    /\ net' = net \cup {Segment(e, t[e], t[e].nxt, 0, FALSE, FALSE)}
    /\ t' = [t EXCEPT ![e] = Offered(@)]
    /\ UNCHANGED <<wrote, got, eof, disorder, overrun, losses, extra>>

\* 60 s: longer than any segment lives.
\* @type: (Str) => Bool;
TimeWaitEnd(e) ==
    /\ t[e].st = "TimeWait" /\ Late
    /\ t' = [t EXCEPT ![e].st = "Closed"]
    /\ UNCHANGED <<net, wrote, got, eof, disorder, overrun, losses, extra>>

----------------------------------------------------------------------------
\* tcp_segment_input, one segment of the wire.

\* tcp_connection_end.
\* @type: ($tcb, Bool) => $tcb;
Ended(c, wrong) ==
    [c EXCEPT !.st = "Closed", !.acknow = FALSE,
              !.error = @ \/ (wrong /\ ~c.peerfin /\ ~c.orphan)]

\* tcp_peer_window. The window counts from una, as the kernel's does.
\* @type: ($tcb, $seg, Bool) => $tcb;
Windowed(c, s, counts) ==
    IF counts \/ c.wl1 < s.seq \/ (c.wl1 = s.seq /\ s.ack >= c.wl2)
       THEN [c EXCEPT !.wnd = s.win, !.wl1 = s.seq, !.wl2 = s.ack]
       ELSE c

\* tcp_ack_input.
\* @type: ($tcb, $seg) => $tcb;
Acked(c, s) ==
    LET a == Windowed(IF c.una < s.ack THEN [c EXCEPT !.una = s.ack] ELSE c, s,
                      ACKWINDOW /\ c.una < s.ack) IN
    IF a.finq /\ a.una = a.nxt
       THEN [a EXCEPT !.st = IF @ = "FinWait1" THEN "FinWait2"
                             ELSE IF @ = "Closing" THEN "TimeWait"
                             ELSE IF @ = "LastAck" THEN "Closed" ELSE @]
       ELSE a

\* tcp_data_input, for a segment with a unit or a FIN.
\* @type: ($seg, $tcb) => Bool;
Takes(s, c) ==
    /\ c.st \in {"Established", "FinWait1", "FinWait2"}
    /\ (~GAPCHECK /\ s.fin) \/ s.seq <= c.rcv
    /\ s.seq + s.len > c.rcv \/ (s.fin /\ s.seq + s.len >= c.rcv) \/ (~GAPCHECK /\ s.fin)

\* @type: ($tcb, $seg) => $tcb;
DataIn(c, s) ==
    IF ~Takes(s, c) THEN [c EXCEPT !.acknow = TRUE]
    ELSE IF s.len = 1
       THEN IF c.ring < WINDOW
               THEN [c EXCEPT !.ring = @ + 1, !.rcv = @ + 1, !.acknow = TRUE]
               ELSE [c EXCEPT !.acknow = TRUE]
       ELSE [c EXCEPT !.rcv = s.seq + 1, !.peerfin = TRUE, !.acknow = TRUE,
                !.st = IF @ = "Established" THEN "CloseWait"
                       ELSE IF @ = "FinWait1" THEN "Closing" ELSE "TimeWait"]

\* The record after segment s, for one that has none of the early answers.
\* @type: ($tcb, $seg) => $tcb;
Input(c, s) ==
    LET open == IF c.st = "SynRcvd"
                   THEN Windowed([c EXCEPT !.st = "Established"], s, TRUE) ELSE c
        a == Acked(open, s) IN
    IF s.len = 0 /\ ~s.fin THEN a ELSE DataIn(a, s)

\* @type: (Str, $seg) => Bool;
Receive(e, s) ==
    /\ s \in net /\ s.to = e
    /\ LET c == t[e]
           rest == net \ {s}
           end == s.seq + s.len + (IF s.fin THEN 1 ELSE 0) + (IF s.syn THEN 1 ELSE 0)
           Say(c2) == t' = [t EXCEPT ![e] = c2] /\ net' = rest
           Where == Say([c EXCEPT !.acknow = TRUE])
           Refuse == /\ net' = rest \cup (IF s.rst THEN {} ELSE {ResetFor(e, s)})
                     /\ UNCHANGED t
       IN
       /\ \/ /\ c.st \in {"Closed", "Start"} /\ Refuse
          \/ /\ c.st = "Listen"
             /\ IF s.syn /\ s.ack = NOACK
                   THEN LET n == Windowed([Fresh("SynRcvd") EXCEPT !.nxt = 1,
                                              !.rcv = 1, !.redge = 1],
                                          [s EXCEPT !.ack = 0], TRUE) IN
                        /\ t' = [t EXCEPT ![e] = Offered(n)]
                        /\ net' = rest \cup {Segment(e, n, 0, 0, TRUE, FALSE)}
                   ELSE Refuse
          \/ /\ c.st = "SynSent"
             /\ IF s.ack # c.nxt THEN Refuse
                ELSE IF s.rst THEN Say(Ended(c, TRUE))
                ELSE IF ~s.syn THEN Say(c)
                ELSE Say(Windowed([c EXCEPT !.rcv = 1, !.redge = 1, !.una = 1,
                                      !.st = "Established", !.acknow = TRUE], s, TRUE))
          \/ /\ c.st \notin {"Closed", "Start", "Listen", "SynSent"}
             /\ IF end < c.rcv \/ c.redge < s.seq
                   THEN IF s.rst THEN Say(c) ELSE Where
                ELSE IF s.rst THEN IF s.seq # c.rcv THEN Where ELSE Say(Ended(c, TRUE))
                ELSE IF s.syn THEN
                   IF c.st = "SynRcvd"
                      THEN t' = [t EXCEPT ![e] = Offered(c)] /\ net' = rest \cup {First(e, c)}
                      ELSE Where
                ELSE IF s.ack > c.nxt THEN IF c.st = "SynRcvd" THEN Refuse ELSE Where
                ELSE IF c.st = "SynRcvd" /\ s.ack # c.nxt THEN Refuse
                ELSE Say(Input(c, s))
       /\ LET stored == t'[e].ring > c.ring IN
          /\ disorder' = (disorder \/ (stored /\ s.seq # got[e] + c.ring + 1))
          /\ overrun' = (overrun \/ (s.len = 1 /\ s.seq = c.rcv /\ ~stored
                                     /\ c.st \in {"Established", "FinWait1", "FinWait2"}))
    /\ UNCHANGED <<wrote, got, eof, losses, extra>>

\* @type: ($seg) => Bool;
Lose(s) ==
    /\ s \in net /\ losses < LOSSES
    /\ net' = net \ {s} /\ losses' = losses + 1
    /\ UNCHANGED <<t, wrote, got, eof, disorder, overrun, extra>>

Done == \A e \in Ends : t[e].st = "Closed"

Rest == Done /\ net = {} /\ UNCHANGED vars

Next ==
    \/ Connect \/ Rest
    \/ \E e \in Ends :
          \/ Write(e) \/ Read(e) \/ ReadEof(e) \/ Close(e)
          \/ Resend(e) \/ Probe(e) \/ SendAck(e) \/ TimeWaitEnd(e)
          \/ \E s \in net : Receive(e, s)
    \/ \E s \in net : Lose(s)

Fairness ==
    /\ WF_vars(Connect)
    /\ \A e \in Ends :
          /\ WF_vars(Write(e)) /\ WF_vars(Read(e)) /\ WF_vars(Close(e))
          /\ WF_vars(Resend(e)) /\ WF_vars(Probe(e)) /\ WF_vars(SendAck(e))
          /\ WF_vars(TimeWaitEnd(e))
          /\ WF_vars(\E s \in net : Receive(e, s))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
TypeOK ==
    /\ losses \in 0 .. LOSSES /\ extra \in 0 .. EXTRA
    /\ \A e \in Ends :
          /\ t[e].st \in {"Start", "Listen", "SynSent", "SynRcvd", "Established",
                          "FinWait1", "FinWait2", "Closing", "TimeWait",
                          "CloseWait", "LastAck", "Closed"}
          /\ t[e].una <= t[e].nxt /\ t[e].ring \in 0 .. WINDOW
          /\ wrote[e] \in 0 .. Data(e)

InOrder == ~disorder
EofComplete ==
    \A e \in Ends : t[e].peerfin => got[e] + t[e].ring = Data(Peer(e))
NoError == \A e \in Ends : ~t[e].error
NoOverrun == ~overrun

Safety == TypeOK /\ InOrder /\ EofComplete /\ NoError /\ NoOverrun

\* TLC only.
BothEnd == <>Done

----------------------------------------------------------------------------
(* Constant initializers for Apalache (TLC reads the .cfg files instead). *)

\* @type: (Bool, Bool, Bool, Bool, Bool, Bool) => Bool;
CInit(probe, finagain, lookwindow, gapcheck, keepowed, ackwindow) ==
    /\ DATAA = 2 /\ DATAB = 1 /\ WINDOW = 1 /\ LOSSES = 1 /\ EXTRA = 1
    /\ KEEPOWED = keepowed /\ ACKWINDOW = ackwindow
    /\ PROBE = probe /\ FINAGAIN = finagain /\ LOOKWINDOW = lookwindow
    /\ GAPCHECK = gapcheck
CInitFixed == CInit(TRUE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitLive ==
    /\ DATAA = 2 /\ DATAB = 0 /\ WINDOW = 1 /\ LOSSES = 1 /\ EXTRA = 0
    /\ PROBE = TRUE /\ FINAGAIN = TRUE /\ LOOKWINDOW = TRUE
    /\ GAPCHECK = TRUE /\ KEEPOWED = TRUE /\ ACKWINDOW = TRUE
CInitNoProbe == CInit(FALSE, TRUE, TRUE, TRUE, TRUE, TRUE)
CInitFinOnce == CInit(TRUE, FALSE, TRUE, TRUE, TRUE, TRUE)
CInitNoWindow == CInit(TRUE, TRUE, FALSE, TRUE, TRUE, TRUE)
CInitGapFin == CInit(TRUE, TRUE, TRUE, FALSE, TRUE, TRUE)
CInitAckSpent == CInit(TRUE, TRUE, TRUE, TRUE, FALSE, TRUE)
CInitOldWindow == CInit(TRUE, TRUE, TRUE, TRUE, TRUE, FALSE)

=============================================================================
