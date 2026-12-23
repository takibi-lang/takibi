------------------------------ MODULE SswiReason ------------------------------
(***************************************************************************)
(* GitHub issue #1841 slice 21: stop requests to one riscv32 hart by ACLINT *)
(* SSWI (kernel/arch/riscv/kernel/ipi_reason.tkb). WorldStop.tla takes a   *)
(* stop's delivery as one step on a hart whose IRQs are open; this module  *)
(* is that step's argument on riscv32, where the interrupt arrives masked  *)
(* or not and the handler decides.                                         *)
(*                                                                         *)
(* A request sets a reason bit and then rings: SETSSIP makes SSIP pending. *)
(* The handler clears SSIP, then reads the word and takes what it may      *)
(* serve: "debug" always, "quiet" only if the code it interrupted had      *)
(* ordinary IRQs open. The unmask opens them, then rings its own hart if   *)
(* the word is not empty. The handler can run between any two steps of the *)
(* hart's own code; two senders, one per reason, run beside both.          *)
(*                                                                         *)
(* NoneLost: once nobody is in the middle of a step sequence and SSIP is   *)
(* clear, no reason is left but a quiet one on a masked hart.              *)
(* QuietOpen: a quiet stop is never served on a masked hart.               *)
(*                                                                         *)
(* Controls: lateclear (SSIP cleared after the word is read) erases the    *)
(* ring of a request that came in between; lookfirst (the unmask reads the *)
(* word before it opens the mask) misses a reason deferred in between;     *)
(* ringfirst (the sender rings before it sets the bit) wakes a handler     *)
(* that finds nothing. Each breaks NoneLost.                               *)
(* Memory order is not modelled: every step is taken as seen in order,     *)
(* which the code gets from `fence iorw, iorw` between word and SSIP.      *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    MAXR,          \* requests per reason (finite state)
    \* @type: Bool;
    CLEAR_FIRST,
    \* @type: Bool;
    OPEN_FIRST,
    \* @type: Bool;
    BIT_FIRST

Reasons == {"quiet", "debug"}

VARIABLES
    \* @type: Set(Str);
    word,
    \* @type: Bool;
    ssip,
    \* @type: Bool;
    masked,
    \* @type: Str -> Str;
    spc,           \* each sender: "idle" or "half" (one of its two steps done)
    \* @type: Str -> Int;
    sent,
    \* @type: Str;
    hpc,           \* the handler: "none", "read", "clear"
    \* @type: Str;
    upc,           \* the hart's own code: "run", "second" (of the unmask)
    \* @type: Bool;
    saw,           \* lookfirst: what the early look found
    \* @type: Bool;
    quietMasked    \* ghost: a quiet stop was served while masked

vars == <<word, ssip, masked, spc, sent, hpc, upc, saw, quietMasked>>

Init ==
    /\ word = {} /\ ssip = FALSE /\ masked = FALSE
    /\ spc = [r \in Reasons |-> "idle"] /\ sent = [r \in Reasons |-> 0]
    /\ hpc = "none" /\ upc = "run" /\ saw = FALSE /\ quietMasked = FALSE

SendFirst(r) ==
    /\ spc[r] = "idle" /\ sent[r] < MAXR
    /\ spc' = [spc EXCEPT ![r] = "half"]
    /\ sent' = [sent EXCEPT ![r] = sent[r] + 1]
    /\ word' = IF BIT_FIRST THEN word \cup {r} ELSE word
    /\ ssip' = IF BIT_FIRST THEN ssip ELSE TRUE
    /\ UNCHANGED <<masked, hpc, upc, saw, quietMasked>>

SendSecond(r) ==
    /\ spc[r] = "half"
    /\ spc' = [spc EXCEPT ![r] = "idle"]
    /\ word' = IF BIT_FIRST THEN word ELSE word \cup {r}
    /\ ssip' = IF BIT_FIRST THEN TRUE ELSE ssip
    /\ UNCHANGED <<masked, sent, hpc, upc, saw, quietMasked>>

\* The trap: sip.SSIP pending and enabled, never masked.
HandlerEnter ==
    /\ hpc = "none" /\ ssip
    /\ ssip' = IF CLEAR_FIRST THEN FALSE ELSE ssip
    /\ hpc' = "read"
    /\ UNCHANGED <<word, masked, spc, sent, upc, saw, quietMasked>>

HandlerRead ==
    /\ hpc = "read"
    /\ LET take == IF masked THEN word \ {"quiet"} ELSE word IN
       /\ word' = word \ take
       /\ quietMasked' = (quietMasked \/ (masked /\ "quiet" \in take))
    /\ hpc' = IF CLEAR_FIRST THEN "none" ELSE "clear"
    /\ UNCHANGED <<ssip, masked, spc, sent, upc, saw>>

HandlerLateClear ==
    /\ hpc = "clear"
    /\ ssip' = FALSE
    /\ hpc' = "none"
    /\ UNCHANGED <<word, masked, spc, sent, upc, saw, quietMasked>>

\* The hart's own code runs only outside the handler.
Mask ==
    /\ hpc = "none" /\ upc = "run" /\ ~masked
    /\ masked' = TRUE
    /\ UNCHANGED <<word, ssip, spc, sent, hpc, upc, saw, quietMasked>>

UnmaskFirst ==
    /\ hpc = "none" /\ upc = "run" /\ masked
    /\ upc' = "second"
    /\ masked' = IF OPEN_FIRST THEN FALSE ELSE masked
    /\ saw' = IF OPEN_FIRST THEN FALSE ELSE word # {}
    /\ UNCHANGED <<word, ssip, spc, sent, hpc, quietMasked>>

UnmaskSecond ==
    /\ hpc = "none" /\ upc = "second"
    /\ upc' = "run"
    /\ masked' = FALSE
    /\ ssip' = (ssip \/ (IF OPEN_FIRST THEN word # {} ELSE saw))
    /\ saw' = FALSE
    /\ UNCHANGED <<word, spc, sent, hpc, quietMasked>>

Next ==
    \/ \E r \in Reasons : SendFirst(r) \/ SendSecond(r)
    \/ HandlerEnter \/ HandlerRead \/ HandlerLateClear
    \/ Mask \/ UnmaskFirst \/ UnmaskSecond

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ word \subseteq Reasons
    /\ ssip \in BOOLEAN /\ masked \in BOOLEAN /\ saw \in BOOLEAN
    /\ quietMasked \in BOOLEAN
    /\ spc \in [Reasons -> {"idle", "half"}]
    /\ sent \in [Reasons -> 0..MAXR]
    /\ hpc \in {"none", "read", "clear"} /\ upc \in {"run", "second"}

NoneLost ==
    (~ssip /\ hpc = "none" /\ upc = "run" /\ \A r \in Reasons : spc[r] = "idle")
        => word \subseteq (IF masked THEN {"quiet"} ELSE {})
QuietOpen == ~quietMasked
Safety == TypeOK /\ NoneLost /\ QuietOpen

CInitFixed == MAXR = 2 /\ CLEAR_FIRST = TRUE /\ OPEN_FIRST = TRUE /\ BIT_FIRST = TRUE
CInitLateClear == MAXR = 2 /\ CLEAR_FIRST = FALSE /\ OPEN_FIRST = TRUE /\ BIT_FIRST = TRUE
CInitLookFirst == MAXR = 2 /\ CLEAR_FIRST = TRUE /\ OPEN_FIRST = FALSE /\ BIT_FIRST = TRUE
CInitRingFirst == MAXR = 2 /\ CLEAR_FIRST = TRUE /\ OPEN_FIRST = TRUE /\ BIT_FIRST = FALSE
=============================================================================
