----------------------------- MODULE TcpAccept -----------------------------
(***************************************************************************)
(* The TCP accept handshake with a delayed or lost peer ACK (GitHub issue  *)
(* #1371, after #876).                                                     *)
(*                                                                         *)
(* One listener (kernel_tcp_accept_step) and one peer. The peer sends a    *)
(* SYN, the listener answers SYN-ACK and retransmits it RETRIES times;     *)
(* past that it gives up and goes back to Listen. Since #876 it remembers  *)
(* the abandoned handshake (accept_syn_ack_retries = TCP_ACCEPT_ABANDONED) *)
(* and a late final ACK that matches it completes it. The network may     *)
(* delay any segment (it stays in flight while other steps run) or lose   *)
(* it. A segment for the listener is taken either by the accept step      *)
(* itself or by another receive waiter that holds RX                      *)
(* (tcp_route_received_segment), which completes a half-open handshake    *)
(* for the parked accept.                                                  *)
(*                                                                         *)
(* REMEMBER = FALSE is the kernel before #876: the give-up forgets the     *)
(* handshake, and TLC must find NoForgottenPeer violated. ROUTEABANDONED   *)
(* = FALSE is the route path that completes only SynRcvd: a late ACK      *)
(* another waiter takes while the handshake is abandoned is dropped, and   *)
(* TLC must find DeliveredAckCompletes violated.                           *)
(*                                                                         *)
(* GitHub issue #1399: another waiter that finds the listener's connection *)
(* Busy (another CPU holds its lock) drops the frame (BusyDrop). Before   *)
(* the give-up the next SYN-ACK retransmission draws the ACK again; after *)
(* it nothing does. ABANDONRETX = FALSE is the kernel as it is: with no    *)
(* network loss and one Busy drop, TLC must find AckReachesListener (the  *)
(* peer's connection completes) violated. ABANDONRETX = TRUE keeps         *)
(* retransmitting SYN-ACK after the give-up, as Linux's request socket    *)
(* does, while a new SYN may still take the listener.                     *)
(*                                                                         *)
(* GitHub issue #1945: the established connection goes on the listener's *)
(* accept queue (Enqueue, kernel_listener_service) and accept(2) takes it  *)
(* (Accept). ppoll reports POLLIN for the listener exactly when one is    *)
(* queued (PollMeansQueued). EARLYPOLL = TRUE is the kernel before #1945, *)
(* whose listener was always POLLIN (#1938 decision C): TLC must find      *)
(* PollMeansQueued violated.                                               *)
(*                                                                         *)
(* GitHub issue #1953: the listener stops (close of its last reference,  *)
(* or shutdown SHUT_RD) at any moment (Stop). With TAKEQUEUE the stop     *)
(* closes the queue to writers in one hold of the refcount lock (a last   *)
(* close leaves an orphan the next syscall reaps; the model folds that    *)
(* delay into Stop, since nothing can name the entries meanwhile): a      *)
(* accept(2) has not taken is freed ("Gone"), an established one with an  *)
(* RST to the peer, and the queue refuses Enqueue and Accept afterwards.  *)
(* TAKEQUEUE = FALSE is the kernel before #1953, whose close left the     *)
(* queued connections in the pool: TLC must find NoLeak violated.         *)
(*                                                                         *)
(* GitHub issue #1961: a second peer (P2) sends one SYN (Syn2) and never  *)
(* answers. hs names whose handshake the listener holds. With KEEPABANDON *)
(* an abandoned handshake takes only a SYN of its own peer, as Linux's     *)
(* request socket holds its queue slot until it expires: another peer's   *)
(* SYN finds no Listen handshake and is dropped (the backlog is full).    *)
(* KEEPABANDON = FALSE is the kernel before #1961, whose abandoned        *)
(* handshake took any SYN: TLC must find NoForgottenPeer violated.        *)
(*                                                                         *)
(* GitHub issue #2030: a SYN another waiter holds starts the handshake on  *)
(* the Listen handshake too. ROUTESYN = FALSE is the kernel before it,    *)
(* whose route path dropped the SYN, so a waiter that the tick woke ahead *)
(* of the acceptor took every retransmission: TLC must find               *)
(* DeliveredFrameActs violated.                                           *)
(*                                                                         *)
(* Each action is one acquire of a received frame, or one pass of the     *)
(* retransmission timer, in the kernel; kernel/models/README.md maps them. *)
(***************************************************************************)

EXTENDS Naturals

CONSTANT
    \* @type: Bool;
    REMEMBER,
    \* @type: Bool;
    ROUTEABANDONED,
    \* @type: Bool;
    ABANDONRETX,
    \* @type: Bool;
    NETLOSS,
    \* @type: Bool;
    EARLYPOLL,
    \* @type: Bool;
    TAKEQUEUE,
    \* @type: Bool;
    KEEPABANDON,
    \* @type: Bool;
    ROUTESYN

\* TCP_RETRY_LIMIT.
RETRIES == 2

VARIABLES
    \* @type: Str;
    lst,     \* listener: "Listen" | "SynRcvd" | "Abandoned" | "Established" | "Gone"
    \* @type: Int;
    retries, \* SYN-ACK retransmissions sent for this handshake
    \* @type: Str;
    peer,    \* "Closed" | "SynSent" | "Connected" | "Reset"
    \* @type: Set(Str);
    toL,     \* segments in flight to the listener: "SYN", "ACK"
    \* @type: Set(Str);
    toP,     \* segments in flight to the peer: "SYNACK"
    \* @type: Bool;
    dropped, \* a matching ACK, or a SYN the listener could take, reached a
             \* receiver and did nothing
    \* @type: Int;
    synsent, \* SYNs the peer has sent, bounded
    \* @type: Int;
    aretries, \* SYN-ACKs retransmitted after the give-up (#1399)
    \* @type: Int;
    busy,    \* frames another waiter dropped on a Busy connection, bounded
    \* @type: Str;
    q,       \* the accept queue entry: "None" | "Ready" | "Taken" | "Aborted" (#1945)
    \* @type: Str;
    lsn,     \* the listener object: "Listening" | "Stopped" (#1953)
    \* @type: Str;
    hs,      \* whose handshake the listener holds: "None" | "P1" | "P2" (#1961)
    \* @type: Bool;
    syn2     \* P2 has sent its one SYN (#1961)

vars == <<lst, retries, peer, toL, toP, dropped, synsent, aretries, busy, q, lsn, hs, syn2>>

MAXSYN == 2
\* Retransmissions after the give-up, and Busy drops: one each is enough to
\* show the loss and its recovery.
ARETRIES == 1
MAXBUSY == 1

\* A handshake the listener can still complete on the peer's ACK.
Completable == lst = "SynRcvd" \/ lst = "Abandoned"

\* #1961: may a SYN of peer p take the listener's handshake?
\* @type: (Str) => Bool;
TakesSyn(p) ==
    \/ lst = "Listen"
    \/ (lst = "Abandoned" /\ (hs = p \/ ~KEEPABANDON))

Init ==
    /\ lst = "Listen"
    /\ retries = 0
    /\ peer = "Closed"
    /\ toL = {}
    /\ toP = {}
    /\ dropped = FALSE
    /\ synsent = 0
    /\ aretries = 0
    /\ busy = 0
    /\ q = "None"
    /\ lsn = "Listening"
    /\ hs = "None"
    /\ syn2 = FALSE

----------------------------------------------------------------------------
(* The peer *)

\* connect(): the first SYN, or a retransmission while no SYN-ACK came.
PeerSyn ==
    /\ peer \in {"Closed", "SynSent"}
    /\ synsent < MAXSYN
    /\ peer' = "SynSent"
    /\ toL' = toL \union {"SYN"}
    /\ synsent' = synsent + 1
    /\ UNCHANGED <<lst, retries, toP, dropped, aretries, busy, q, lsn, hs, syn2>>

\* A SYN-ACK arrives: the peer is connected and sends the final ACK; a
\* duplicate SYN-ACK while connected is answered with the ACK again.
\* #1961: the second peer's one SYN.
PeerSyn2 ==
    /\ ~syn2
    /\ syn2' = TRUE
    /\ toL' = toL \union {"SYN2"}
    /\ UNCHANGED <<lst, retries, peer, toP, dropped, synsent, aretries, busy, q, lsn, hs>>

PeerSynAck ==
    /\ "SYNACK" \in toP
    /\ peer \in {"SynSent", "Connected"}
    /\ peer' = "Connected"
    /\ toP' = toP \ {"SYNACK"}
    /\ toL' = toL \union {"ACK"}
    /\ UNCHANGED <<lst, retries, dropped, synsent, aretries, busy, q, lsn, hs, syn2>>

----------------------------------------------------------------------------
(* The listener *)

\* A SYN of peer p starts the listener's handshake and is answered SYN-ACK
\* (tcp_listen_take_syn).
\* @type: (Str) => Bool;
StartsSyn(p) ==
    /\ lst' = "SynRcvd"
    /\ hs' = p
    /\ retries' = 0
    /\ aretries' = 0
    \* P2 never answers; its SYN-ACK is left out.
    /\ toP' = IF p = "P1" THEN toP \union {"SYNACK"} ELSE toP

\* @type: (Str) => Str;
PeerOf(s) == IF s = "SYN" THEN "P1" ELSE "P2"

\* The accept step acquires one frame for its port.
\* @type: (Str) => Bool;
StepRecv(s) ==
    /\ s \in toL
    /\ toL' = toL \ {s}
    /\ IF s \in {"SYN", "SYN2"}
         THEN IF TakesSyn(PeerOf(s))
                THEN StartsSyn(PeerOf(s))
                \* #1961: no Listen handshake (backlog full): dropped.
                ELSE UNCHANGED <<lst, retries, toP, aretries, hs>>
         ELSE IF Completable /\ hs = "P1"
                THEN /\ lst' = "Established"
                     /\ UNCHANGED <<retries, toP, aretries, hs>>
                ELSE UNCHANGED <<lst, retries, toP, aretries, hs>>
    /\ UNCHANGED <<peer, dropped, synsent, busy, q, lsn, syn2>>

\* Another receive waiter holds RX and routes the frame
\* (tcp_route_received_segment): it completes a half-open handshake, starts
\* one for a SYN the listener takes (#2030), and drops anything else for
\* this listener.
\* @type: (Str) => Bool;
OtherRecv(s) ==
    /\ s \in toL
    /\ toL' = toL \ {s}
    /\ IF ROUTESYN /\ s \in {"SYN", "SYN2"} /\ TakesSyn(PeerOf(s))
         THEN /\ StartsSyn(PeerOf(s))
              /\ UNCHANGED dropped
         ELSE IF s = "ACK" /\ hs = "P1" /\
                  (lst = "SynRcvd" \/ (ROUTEABANDONED /\ lst = "Abandoned"))
                THEN /\ lst' = "Established"
                     /\ UNCHANGED <<retries, toP, aretries, hs, dropped>>
                ELSE /\ dropped' =
                          (dropped \/
                           (s = "ACK" /\ Completable /\ hs = "P1") \/
                           (s \in {"SYN", "SYN2"} /\ TakesSyn(PeerOf(s))))
                     /\ UNCHANGED <<lst, retries, toP, aretries, hs>>
    /\ UNCHANGED <<peer, synsent, busy, q, lsn, syn2>>

\* The retransmission timer: another SYN-ACK, or past the limit, give up.
Retry ==
    /\ lst = "SynRcvd"
    /\ IF retries < RETRIES
         THEN /\ retries' = retries + 1
              /\ toP' = IF hs = "P1" THEN toP \union {"SYNACK"} ELSE toP
              /\ UNCHANGED lst
         ELSE /\ lst' = IF REMEMBER THEN "Abandoned" ELSE "Listen"
              /\ UNCHANGED <<retries, toP>>
    /\ UNCHANGED <<peer, toL, dropped, synsent, aretries, busy, q, lsn, hs, syn2>>

\* #1399: after the give-up, with ABANDONRETX, the timer keeps
\* retransmitting the remembered SYN-ACK a bounded number of times.
AbandonedRetry ==
    /\ ABANDONRETX
    /\ lst = "Abandoned"
    /\ aretries < ARETRIES
    \* Its backed-off period outlasts a round trip: it fires once the last
    \* exchange has settled (answered, dropped or lost). Without this, any
    \* bounded number of retransmissions loses to a slow enough peer, as
    \* Linux's does.
    /\ "SYNACK" \notin toP
    /\ "ACK" \notin toL
    /\ aretries' = aretries + 1
    /\ toP' = IF hs = "P1" THEN toP \union {"SYNACK"} ELSE toP
    /\ UNCHANGED <<lst, retries, peer, toL, dropped, synsent, busy, q, lsn, hs, syn2>>

\* #1399: another waiter finds the listener's connection Busy and drops the
\* frame (tcp_connection_try_take answers Busy).
\* @type: (Str) => Bool;
BusyDrop(s) ==
    /\ s \in toL
    /\ busy < MAXBUSY
    /\ toL' = toL \ {s}
    /\ busy' = busy + 1
    /\ UNCHANGED <<lst, retries, peer, toP, dropped, synsent, aretries, q, lsn, hs, syn2>>

----------------------------------------------------------------------------
(* The accept queue (#1945) *)

\* kernel_listener_service: the step that saw the handshake complete marks
\* the listener's entry Ready.
Enqueue ==
    /\ lst = "Established"
    /\ q = "None"
    \* #1953: unified_listener_set_entry refuses a stopped listener.
    /\ (TAKEQUEUE => lsn = "Listening")
    /\ q' = "Ready"
    /\ UNCHANGED <<lst, retries, peer, toL, toP, dropped, synsent, aretries, busy, lsn, hs, syn2>>

\* accept(2) takes the oldest Ready entry.
Accept ==
    /\ q = "Ready"
    /\ q' = "Taken"
    /\ UNCHANGED <<lst, retries, peer, toL, toP, dropped, synsent, aretries, busy, lsn, hs, syn2>>

\* #1953: close of the listener's last reference, or shutdown SHUT_RD
\* (unified_listener_stop / the last release, then listener_queue_abort).
\* With TAKEQUEUE everything accept(2) has not taken is freed, an
\* established connection after an RST to the peer.
Stop ==
    /\ lsn = "Listening"
    /\ lsn' = "Stopped"
    /\ IF TAKEQUEUE /\ q # "Taken"
         THEN /\ lst' = "Gone"
              /\ q' = IF q = "Ready" THEN "Aborted" ELSE q
              /\ peer' = IF lst = "Established" THEN "Reset" ELSE peer
         ELSE UNCHANGED <<lst, q, peer>>
    /\ UNCHANGED <<retries, toL, toP, dropped, synsent, aretries, busy, hs, syn2>>

\* syscall_poll_fd_ready's answer for the listener.
PollIn == IF EARLYPOLL THEN TRUE ELSE q = "Ready"

----------------------------------------------------------------------------
(* The network loses a segment in flight. *)

\* @type: (Str) => Bool;
LoseToL(s) ==
    /\ NETLOSS
    /\ s \in toL
    /\ toL' = toL \ {s}
    /\ UNCHANGED <<lst, retries, peer, toP, dropped, synsent, aretries, busy, q, lsn, hs, syn2>>

LoseToP ==
    /\ NETLOSS
    /\ "SYNACK" \in toP
    /\ toP' = toP \ {"SYNACK"}
    /\ UNCHANGED <<lst, retries, peer, toL, dropped, synsent, aretries, busy, q, lsn, hs, syn2>>

Next ==
    \/ PeerSyn
    \/ PeerSyn2
    \/ PeerSynAck
    \/ \E s \in {"SYN", "ACK", "SYN2"} :
           StepRecv(s) \/ OtherRecv(s) \/ LoseToL(s) \/ BusyDrop(s)
    \/ Retry
    \/ AbandonedRetry
    \/ LoseToP
    \/ Enqueue
    \/ Accept
    \/ Stop

\* The timers fire, frames in flight are taken, the peer answers. Losses
\* and Busy drops are not forced.
Fairness ==
    /\ WF_vars(Retry)
    /\ WF_vars(AbandonedRetry)
    /\ WF_vars(PeerSynAck)
    /\ WF_vars(PeerSyn)
    /\ WF_vars(Enqueue)
    /\ WF_vars(Accept)
    /\ \A s \in {"SYN", "ACK", "SYN2"} : WF_vars(StepRecv(s) \/ OtherRecv(s))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ lst \in {"Listen", "SynRcvd", "Abandoned", "Established", "Gone"}
    /\ retries \in 0..RETRIES
    /\ peer \in {"Closed", "SynSent", "Connected", "Reset"}
    /\ toL \subseteq {"SYN", "ACK", "SYN2"}
    /\ toP \subseteq {"SYNACK"}
    /\ dropped \in BOOLEAN
    /\ synsent \in 0..MAXSYN
    /\ aretries \in 0..ARETRIES
    /\ busy \in 0..MAXBUSY
    /\ q \in {"None", "Ready", "Taken", "Aborted"}
    /\ lsn \in {"Listening", "Stopped"}
    /\ hs \in {"None", "P1", "P2"}
    /\ syn2 \in BOOLEAN

\* #876: a peer that saw a SYN-ACK and counts itself connected is never
\* forgotten: the listener still holds its handshake, or has completed it.
\* #1961: its handshake, not another peer's.
NoForgottenPeer ==
    peer = "Connected" /\ lsn = "Listening" =>
        (hs = "P1" /\ lst \in {"SynRcvd", "Abandoned", "Established"})

\* #1371: a final ACK that reaches either receiver while the handshake can
\* still complete completes it. #2030: a SYN that reaches either receiver
\* while the listener takes it starts the handshake. Only the network, or a
\* Busy target, may lose one.
DeliveredFrameActs == ~dropped

\* #1399, liveness (TLC only), checked without network loss: a peer that
\* is connected is eventually the listener's established connection,
\* whatever one transient Busy drop took.
AckReachesListener ==
    (peer = "Connected") ~> (lst = "Established" \/ lsn = "Stopped")

\* #1945: ppoll's POLLIN on the listener means accept(2) would not wait:
\* an established connection is queued.
PollMeansQueued == PollIn => (q = "Ready" /\ lst = "Established")

\* #1945, liveness (TLC only): a connected peer is eventually accepted.
PeerAccepted == (peer = "Connected") ~> (q = "Taken" \/ lsn = "Stopped")

\* #1953: once the listener has stopped, the connection is either accept(2)'s
\* or freed; none stays in the pool with nothing naming it. And an
\* established connection freed unaccepted was reset (Linux
\* inet_csk_listen_stop), never left for the peer to time out.
NoLeak == lsn = "Stopped" => (q = "Taken" \/ lst = "Gone")
AbortResets == q = "Aborted" => peer = "Reset"

Safety == TypeOK /\ NoForgottenPeer /\ DeliveredFrameActs /\ PollMeansQueued
    /\ NoLeak /\ AbortResets

----------------------------------------------------------------------------
(* Constant initializers for Apalache (TLC reads the .cfg files instead). *)

CInitFixed == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitForget == REMEMBER = FALSE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitRouteSynRcvd == REMEMBER = TRUE /\ ROUTEABANDONED = FALSE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitBusy == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = FALSE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitBusyNoRetx == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = FALSE /\ NETLOSS = FALSE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitLeak == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = FALSE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitEarlyPoll == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = TRUE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = TRUE
CInitSteal == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = FALSE /\ ROUTESYN = TRUE
CInitSynDrop == REMEMBER = TRUE /\ ROUTEABANDONED = TRUE /\
    ABANDONRETX = TRUE /\ NETLOSS = TRUE /\ EARLYPOLL = FALSE /\ TAKEQUEUE = TRUE /\ KEEPABANDON = TRUE /\ ROUTESYN = FALSE

=============================================================================
