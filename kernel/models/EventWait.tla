------------------------------- MODULE EventWait -------------------------------
(***************************************************************************)
(* GitHub issue #85: interrupt_wait and interrupt_notify on riscv32        *)
(* (docs/EVENT_WAIT_PORTING.md 2.2, decision D15). RISC-V has no event     *)
(* register, so each hart has two words: `event`, set by a notify and by   *)
(* every trap return, and `sleeping`, set around the wfi.                  *)
(*                                                                         *)
(* One hart waits for a predicate: check it, wait, check it again. The     *)
(* predicate is set by an interrupt handler of that hart ("local") or by   *)
(* another hart that then notifies ("remote"). A stop request rings the    *)
(* same SSWI (ipi_reason.tkb), up to MAXSTOP times; its handler clears     *)
(* SSIP. The wait starts with sstatus.SIE set or clear, and with an old    *)
(* event left over or not. wfi may end at any time: it is a hint, and on   *)
(* the takibi-hardware SoC a no-op.                                        *)
(*                                                                         *)
(* Memory order: each hart's stores wait in a buffer with one slot per     *)
(* word and drain in any order; its own loads see the slot first. A fence  *)
(* is a step that needs the hart's buffer empty. Loads are taken in        *)
(* program order; RVWMO may reorder them too, and the same full fences     *)
(* forbid it.                                                              *)
(*                                                                         *)
(* NoLostWake: the hart is never in wfi with its predicate true, all       *)
(* stores visible, the notifier finished and no interrupt pending.         *)
(* SieKept: the wait returns with SIE as it found it. A caller may wait    *)
(* with interrupts masked (the park loops).                                *)
(*                                                                         *)
(* Controls, each without one part of the sequence:                        *)
(*   nofence    no fence between the store of sleeping and the load of     *)
(*              event                                                      *)
(*   notrap     a trap return does not set event                           *)
(*   latemask   event is read before SIE is cleared                        *)
(*   noclear    no fence between the clear of event and the caller's next  *)
(*              look at its predicate: the clear can erase a notify whose  *)
(*              predicate store that look missed. The design note did not  *)
(*              have this fence.                                           *)
(*   nopublish  the notifier's event may be seen before its predicate      *)
(*   setsie     the wait ends with SIE set, whatever it found              *)
(*                                                                         *)
(* GitHub issue #2700: the same design on AMD64 (section 3 of the note),   *)
(* with HLT. SIE stands for IF, "wfi" for the step that sleeps and SSIP    *)
(* for a fixed-vector IPI. hlt differs from wfi: a pending interrupt does  *)
(* not end it while IF is clear, so the wait sets IF and halts by the one  *)
(* pair `sti; hlt`, between which the CPU takes no interrupt. It ends when *)
(* an interrupt is taken, or for no reason ("Wake"), and the wait clears   *)
(* IF again ("Remask"). A caller waits with IF set; the compiler refuses   *)
(* any other (requires_irq_unmasked). The AMD64 kernel has one CPU and     *)
(* builds only the "local" part: no sleeping word, fence or IPI            *)
(* (kernel/arch/amd64/kernel/event_wait.tkb); "remote" checks the design   *)
(* that a second CPU needs.                                                *)
(*   hltsplit   sti and hlt are two steps: an interrupt taken between them *)
(*              is over when the CPU halts                                 *)
(*                                                                         *)
(* No NMI is modelled. On a CPU that does not hold one off between sti     *)
(* and hlt, a pending interrupt can then be taken before the hlt (the      *)
(* limitation of kernel/arch/amd64/kernel/event_wait.tkb).                 *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    MAXSTOP,
    \* @type: Bool;
    WAIT_FENCE,
    \* @type: Bool;
    TRAP_SETS,
    \* @type: Bool;
    MASK_FIRST,
    \* @type: Bool;
    CLEAR_FENCE,
    \* @type: Bool;
    PUBLISH_FENCE,
    \* @type: Bool;
    RESTORE,
    \* @type: Bool;
    HLT,        \* the AMD64 sleep
    \* @type: Bool;
    SPLIT       \* its sti and hlt as two steps

VARIABLES
    \* @type: Str -> Int;
    mem,        \* "local", "remote" (the predicates), "event", "sleeping"
    \* @type: Str -> Int;
    wbuf,       \* the waiter's buffered store per word, -1 for none
    \* @type: Str -> Int;
    nbuf,       \* the notifier's
    \* @type: Str;
    target,     \* the predicate the waiter waits for
    \* @type: Str;
    pc,         \* the waiter
    \* @type: Str;
    hpc,        \* its trap handler: "none", "irq", "sswi"
    \* @type: Str;
    npc,        \* the notifier: "pred", "event", "look", "ring", "done"
    \* @type: Bool;
    sie,
    \* @type: Bool;
    entrySie,   \* SIE when the wait was called
    \* @type: Int;
    ev,         \* the event the waiter read
    \* @type: Bool;
    ssip,
    \* @type: Str;
    irq,        \* the device interrupt: "no", "pending", "taken"
    \* @type: Int;
    stops

vars == <<mem, wbuf, nbuf, target, pc, hpc, npc, sie, entrySie, ev, ssip,
          irq, stops>>

Words == {"local", "remote", "event", "sleeping"}
Empty == [w \in Words |-> -1]
WLoad(w) == IF wbuf[w] # -1 THEN wbuf[w] ELSE mem[w]

Init ==
    /\ \E old \in {0, 1} :
          mem = [w \in Words |-> IF w = "event" THEN old ELSE 0]
    /\ wbuf = Empty /\ nbuf = Empty
    /\ target \in {"local", "remote"}
    /\ pc = "check" /\ hpc = "none" /\ npc = "pred"
    /\ sie \in BOOLEAN /\ entrySie = sie
    /\ HLT => sie
    /\ ev = 0 /\ ssip = FALSE /\ irq = "no" /\ stops = 0

\* The waiter runs only outside its trap handler.
Check ==
    /\ hpc = "none" /\ pc = "check"
    /\ pc' = IF WLoad(target) = 1 THEN "done"
             ELSE IF MASK_FIRST THEN "mask" ELSE "sleep"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ev,
                   ssip, irq, stops>>

Mask ==
    /\ hpc = "none" /\ pc = "mask"
    /\ sie' = FALSE
    /\ pc' = IF MASK_FIRST THEN "sleep" ELSE "branch"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, entrySie, ev, ssip,
                   irq, stops>>

SetSleeping ==
    /\ hpc = "none" /\ pc = "sleep"
    /\ wbuf' = [wbuf EXCEPT !["sleeping"] = 1]
    /\ pc' = "load"
    /\ UNCHANGED <<mem, nbuf, target, hpc, npc, sie, entrySie, ev, ssip,
                   irq, stops>>

LoadEvent ==
    /\ hpc = "none" /\ pc = "load"
    /\ WAIT_FENCE => wbuf = Empty
    /\ ev' = WLoad("event")
    /\ pc' = IF ~MASK_FIRST THEN "mask"
             ELSE IF WLoad("event") = 1 THEN "awake" ELSE "wfi"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ssip,
                   irq, stops>>

\* latemask: the branch on the event it read before it masked.
Branch ==
    /\ hpc = "none" /\ pc = "branch"
    /\ pc' = IF ev = 1 THEN "awake" ELSE "wfi"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ev,
                   ssip, irq, stops>>

\* A pending interrupt ends wfi whatever SIE says; so may nothing at all.
\* The invariant looks at the hart while it is still here.
Wfi ==
    /\ ~HLT
    /\ hpc = "none" /\ pc = "wfi"
    /\ pc' = "awake"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ev,
                   ssip, irq, stops>>

\* AMD64. `sti; hlt`: IF is set and the CPU halts in one step.
StiHlt ==
    /\ HLT /\ ~SPLIT
    /\ hpc = "none" /\ pc = "wfi"
    /\ sie' = TRUE /\ pc' = "halted"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, entrySie, ev, ssip,
                   irq, stops>>

\* hltsplit: two steps.
Sti ==
    /\ HLT /\ SPLIT
    /\ hpc = "none" /\ pc = "wfi"
    /\ sie' = TRUE /\ pc' = "hlt"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, entrySie, ev, ssip,
                   irq, stops>>

Hlt ==
    /\ hpc = "none" /\ pc = "hlt"
    /\ pc' = "halted"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ev,
                   ssip, irq, stops>>

\* The halt ends with no interrupt of this model (an SMI).
Wake ==
    /\ hpc = "none" /\ pc = "halted"
    /\ pc' = "woken"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, sie, entrySie, ev,
                   ssip, irq, stops>>

\* The wait clears IF again before it clears its words.
Remask ==
    /\ hpc = "none" /\ pc = "woken"
    /\ sie' = FALSE /\ pc' = "awake"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, entrySie, ev, ssip,
                   irq, stops>>

ClearSleeping ==
    /\ hpc = "none" /\ pc = "awake"
    /\ wbuf' = [wbuf EXCEPT !["sleeping"] = 0]
    /\ pc' = "clear"
    /\ UNCHANGED <<mem, nbuf, target, hpc, npc, sie, entrySie, ev, ssip,
                   irq, stops>>

ClearEvent ==
    /\ hpc = "none" /\ pc = "clear"
    /\ wbuf' = [wbuf EXCEPT !["event"] = 0]
    /\ pc' = "return"
    /\ UNCHANGED <<mem, nbuf, target, hpc, npc, sie, entrySie, ev, ssip,
                   irq, stops>>

Return ==
    /\ hpc = "none" /\ pc = "return"
    /\ CLEAR_FENCE => wbuf = Empty
    /\ sie' = IF RESTORE THEN entrySie ELSE TRUE
    /\ ev' = 0
    /\ pc' = "check"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, hpc, npc, entrySie, ssip, irq,
                   stops>>

\* Traps on the waiter's hart. The handler acts, then its return sets event.
TrapIrq ==
    /\ hpc = "none" /\ sie /\ irq = "pending"
    /\ irq' = "taken" /\ hpc' = "irq"
    /\ wbuf' = [wbuf EXCEPT !["local"] = 1]
    /\ UNCHANGED <<mem, nbuf, target, pc, npc, sie, entrySie, ev, ssip,
                   stops>>

TrapSswi ==
    /\ hpc = "none" /\ sie /\ ssip
    /\ ssip' = FALSE /\ hpc' = "sswi"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, pc, npc, sie, entrySie, ev, irq,
                   stops>>

\* A trap taken in the halt ends it: the return goes on after the hlt.
TrapReturn ==
    /\ hpc # "none"
    /\ hpc' = "none"
    /\ wbuf' = IF TRAP_SETS THEN [wbuf EXCEPT !["event"] = 1] ELSE wbuf
    /\ pc' = IF pc = "halted" THEN "woken" ELSE pc
    /\ UNCHANGED <<mem, nbuf, target, npc, sie, entrySie, ev, ssip, irq,
                   stops>>

IrqArrives ==
    /\ irq = "no"
    /\ irq' = "pending"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, pc, hpc, npc, sie, entrySie, ev,
                   ssip, stops>>

StopRing ==
    /\ stops < MAXSTOP
    /\ stops' = stops + 1 /\ ssip' = TRUE
    /\ UNCHANGED <<mem, wbuf, nbuf, target, pc, hpc, npc, sie, entrySie, ev,
                   irq>>

\* The notifier's hart: the caller's predicate, then the notify.
NotifyPred ==
    /\ npc = "pred"
    /\ nbuf' = [nbuf EXCEPT !["remote"] = 1]
    /\ npc' = "event"
    /\ UNCHANGED <<mem, wbuf, target, pc, hpc, sie, entrySie, ev, ssip, irq,
                   stops>>

NotifyEvent ==
    /\ npc = "event"
    /\ PUBLISH_FENCE => nbuf = Empty
    /\ nbuf' = [nbuf EXCEPT !["event"] = 1]
    /\ npc' = "look"
    /\ UNCHANGED <<mem, wbuf, target, pc, hpc, sie, entrySie, ev, ssip, irq,
                   stops>>

NotifyLook ==
    /\ npc = "look"
    /\ nbuf = Empty
    /\ npc' = IF mem["sleeping"] = 1 THEN "ring" ELSE "done"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, pc, hpc, sie, entrySie, ev, ssip,
                   irq, stops>>

NotifyRing ==
    /\ npc = "ring"
    /\ ssip' = TRUE
    /\ npc' = "done"
    /\ UNCHANGED <<mem, wbuf, nbuf, target, pc, hpc, sie, entrySie, ev, irq,
                   stops>>

DrainWaiter(w) ==
    /\ wbuf[w] # -1
    /\ mem' = [mem EXCEPT ![w] = wbuf[w]]
    /\ wbuf' = [wbuf EXCEPT ![w] = -1]
    /\ UNCHANGED <<nbuf, target, pc, hpc, npc, sie, entrySie, ev, ssip, irq,
                   stops>>

DrainNotifier(w) ==
    /\ nbuf[w] # -1
    /\ mem' = [mem EXCEPT ![w] = nbuf[w]]
    /\ nbuf' = [nbuf EXCEPT ![w] = -1]
    /\ UNCHANGED <<wbuf, target, pc, hpc, npc, sie, entrySie, ev, ssip, irq,
                   stops>>

Next ==
    \/ Check \/ Mask \/ SetSleeping \/ LoadEvent \/ Branch \/ Wfi
    \/ StiHlt \/ Sti \/ Hlt \/ Wake \/ Remask
    \/ ClearSleeping \/ ClearEvent \/ Return
    \/ TrapIrq \/ TrapSswi \/ TrapReturn \/ IrqArrives \/ StopRing
    \/ NotifyPred \/ NotifyEvent \/ NotifyLook \/ NotifyRing
    \/ \E w \in Words : DrainWaiter(w) \/ DrainNotifier(w)

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ mem \in [Words -> {0, 1}]
    /\ wbuf \in [Words -> {-1, 0, 1}] /\ nbuf \in [Words -> {-1, 0, 1}]
    /\ target \in {"local", "remote"}
    /\ pc \in {"check", "mask", "sleep", "load", "branch", "wfi", "hlt",
               "halted", "woken", "awake", "clear", "return", "done"}
    /\ hpc \in {"none", "irq", "sswi"}
    /\ npc \in {"pred", "event", "look", "ring", "done"}
    /\ sie \in BOOLEAN /\ entrySie \in BOOLEAN /\ ssip \in BOOLEAN
    /\ ev \in {0, 1} /\ irq \in {"no", "pending", "taken"}
    /\ stops \in 0..MAXSTOP

\* Asleep: at the wfi, or halted. A halted CPU has IF set, so a pending
\* interrupt is taken and ends the halt.
NoLostWake ==
    ~(/\ pc = (IF HLT THEN "halted" ELSE "wfi") /\ hpc = "none"
      /\ mem[target] = 1
      /\ wbuf = Empty /\ nbuf = Empty
      /\ npc \in {"pred", "done"}
      /\ ~ssip /\ irq # "pending")
SieKept == pc \in {"check", "done"} => sie = entrySie
Safety == TypeOK /\ NoLostWake /\ SieKept

CInitFixed ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitNoFence ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = FALSE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitNoTrap ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = FALSE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitLateMask ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = FALSE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitNoClear ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = FALSE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitNoPublish ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = FALSE /\ RESTORE = TRUE /\ HLT = FALSE /\ SPLIT = FALSE
CInitSetSie ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = FALSE /\ HLT = FALSE /\ SPLIT = FALSE
CInitHltFixed ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE
    /\ HLT = TRUE /\ SPLIT = FALSE
CInitHltSplit ==
    /\ MAXSTOP = 2
    /\ WAIT_FENCE = TRUE /\ TRAP_SETS = TRUE /\ MASK_FIRST = TRUE
    /\ CLEAR_FENCE = TRUE /\ PUBLISH_FENCE = TRUE /\ RESTORE = TRUE
    /\ HLT = TRUE /\ SPLIT = TRUE
=============================================================================
