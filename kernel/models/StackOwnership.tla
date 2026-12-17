-------------------------- MODULE StackOwnership --------------------------
(***************************************************************************)
(* Kernel stack ownership across switches, exits and idle entry (GitHub    *)
(* issue #601, second model).                                              *)
(*                                                                         *)
(* A core's LOGICAL current process and the stack it PHYSICALLY stands on  *)
(* are different things here, as they are in the kernel: after a switch    *)
(* the core still stands on the outgoing process's stack until the        *)
(* exception return completes (kernel_process_stack_switch_complete), and *)
(* after an exit it stands on the zombie's stack until it moves to its    *)
(* idle stack. `owner` is each process stack's physical owner.            *)
(*                                                                         *)
(* Every action is one hold of the process-run lock, as the kernel takes  *)
(* it -- GitHub issue #606's trace of real runs is what showed where the  *)
(* holds really fall. Three kernel sequences are two holds, not one:      *)
(*                                                                         *)
(* - A switch RESERVES its successor (Ready -> Running, `reserved[c]`),   *)
(*   drops the lock to prepare the address space, and COMMITS it as the   *)
(*   core's current process in a later hold.                               *)
(* - A clone makes the child current while it is still Constructing, and  *)
(*   finishes it (child Running, parent Ready) in a later hold.           *)
(* - A process leaving its core stops being current first, and hands its  *)
(*   stack back and becomes Ready once the core stands on its idle stack. *)
(*                                                                         *)
(* Three past defects are variants, each re-introduced by one constant:    *)
(*                                                                         *)
(* EXIT_IDLES = FALSE -- 08df64c6's deadlock. After an exit, core 0 waited *)
(*   for a successor while still standing on the zombie's stack. The only *)
(*   successor was the parent, Ready with its wait4 continuation, which   *)
(*   may not start while the child's stack is owned. TLC reports a        *)
(*   deadlock.                                                             *)
(*                                                                         *)
(* LEAVE_CHECKS_STACK = FALSE -- 765a27af's lost child. A process leaving  *)
(*   its core (an excluded process at a syscall return, a Migrate) hands  *)
(*   back whatever stack the core stands on. A clone child's first return *)
(*   still stands on its PARENT's stack, so leaving there made the parent *)
(*   Ready and lost the child. TLC reports RunningMatchesCores violated.  *)
(*                                                                         *)
(* WAKE_START_CHECKS_STACK = FALSE -- #609's shared stack. The child's    *)
(*   exit reserves its Blocked parent for this core without asking        *)
(*   whether another core still stands on the parent's stack. TLC reports *)
(*   StartsOnFreeStack violated.                                           *)
(*                                                                         *)
(* PREEMPT_EL1_KEEPS_STACK = FALSE -- the wrong way to preempt a kernel  *)
(*   context (GitHub issue #992, #638 stage 3). A tick taken at EL1 inside *)
(*   a syscall interrupts code on the process's own stack, which still     *)
(*   holds the syscall's frames. PreemptEL1 leaves that process Ready while *)
(*   this core still owns and stands on its stack; SwitchComplete releases  *)
(*   it when the core moves to the successor, and the core that later     *)
(*   takes the process takes the stack with it. Releasing the stack at the *)
(*   EL1 entry, as the lower-EL entry does (InterruptDepart), lets another  *)
(*   core take a stack this core still runs on. TLC reports StackSafety    *)
(*   violated.                                                             *)
(*                                                                         *)
(* TICK_IDLE_RESETS = FALSE -- the stage 8 land's idle-loop stop (#638,  *)
(*   #1381). Each core's idle stack has its own preempt word. The idle    *)
(*   loop's start raises a span there (kernel_process_secondary_start)    *)
(*   and resumes the process without ending it, so every idle entry must  *)
(*   reset the word before the loop's next wfi asks it to be zero.        *)
(*   kernel_idle_tick_reenter did not. TLC reports IdleWaitsUnraised      *)
(*   violated.                                                             *)
(*                                                                         *)
(* IRQ_ENTRY_RESETS = FALSE -- #1382. The IRQ stack has its own preempt *)
(*   word too. A tick that switches opens its span there (Reserve inside  *)
(*   an interrupt) and resumes the successor without ending it, so the    *)
(*   next interrupt's entry must start the word at zero; the generated    *)
(*   entry (exception_entry with dispatch_stack) once did not. TLC        *)
(*   reports IrqEntersUnraised violated.                                  *)
(*                                                                         *)
(* The actions name no process: who is whose child is ParentOf, so the  *)
(* same actions describe the model's two (or three) processes and every   *)
(* process of a real run. StackOwnershipTrace.tla instantiates them with  *)
(* the cores, processes and parent links of a protocol-trace window, and  *)
(* TLC checks that the run is a behaviour of this spec (GitHub issue      *)
(* #606, stage 2).                                                         *)
(*                                                                         *)
(* kernel/models/README.md maps each action to the function it abstracts. *)
(***************************************************************************)

CONSTANTS
    \* @type: Bool;
    EXIT_IDLES,
    \* @type: Bool;
    LEAVE_CHECKS_STACK,
    \* @type: Bool;
    WAKE_START_CHECKS_STACK,
    \* @type: Bool;
    PREEMPT_EL1_KEEPS_STACK,
    \* @type: Bool;
    TICK_IDLE_RESETS,
    \* @type: Bool;
    IRQ_ENTRY_RESETS,
    \* @type: Set(Str);
    Cores,
    \* @type: Set(Str);
    Procs,
    \* @type: Str -> Str;
    ParentOf    \* per process: its parent, or None

\* The model's own runs have cores c0 and c1 and the processes "parent" and
\* "child", the child's parent being "parent" (ModelParentOf). The "other"
\* variant adds a third process, Ready from the start, so a core can
\* reserve a successor while a clone child runs on its parent's stack. With
\* two processes CloneReschedule is never enabled (GitHub issue #802, found
\* by make modelcheck's coverage check). The "other" variant checks
\* ChildReaped too, under the per-process fairness below (#803).
None == "none"
Idle == "idle"      \* the core's own idle stack, owned by nobody else

ModelParentOf == [p \in Procs |-> IF p = "child" THEN "parent" ELSE None]

VARIABLES
    \* @type: Str -> Str;
    state,      \* per process: "Constructing" | "Ready" | "Running" | "Blocked" | "Napping" | "Exited" | "Reaped"
    \* @type: Str -> Str;
    current,    \* per core: its logical current process, or None
    \* @type: Str -> Str;
    reserved,   \* per core: the successor it has reserved and not yet committed, or None
    \* @type: Str -> Str;
    stands,     \* per core: the process whose stack it stands on, or Idle
    \* @type: Str -> Str;
    owner,      \* per process: the core owning its stack, or None
    \* @type: Str -> Bool;
    interrupted, \* per core: inside an interrupt taken from EL0
    \* @type: Str -> Str;
    reapPending, \* per process: the exited child it was woken in wait4 to reap, or None
    \* @type: Str -> Bool;
    idleRaised, \* per core: its idle stack's preempt word holds a span (#1381)
    \* @type: Str -> Bool;
    irqRaised   \* per core: its IRQ stack's preempt word holds a span (#1382)

vars == <<state, current, reserved, stands, owner, interrupted, reapPending,
          idleRaised, irqRaised>>

\* "Blocked" is the parent in wait4 (ProcessWaitReason::ChildExit);
\* "Napping" is any other block, here the child's nanosleep.

----------------------------------------------------------------------------
(* Helpers *)

\* The core runs p on p's own stack: the physical switch has completed.
\* @type: (Str, Str) => Bool;
Settled(c, p) == current[c] = p /\ stands[c] = p

\* scheduled_process_ready_take: a Ready process may be started only once no
\* core owns its stack -- and a parent carrying a wait4 continuation only once
\* no core owns the exited child's stack either.
\* An interrupt taken from EL0 moved the core off p's stack and released
\* it, and p is still the core's current process.
\* @type: (Str, Str) => Bool;
Departed(c, p) ==
    interrupted[c] /\ current[c] = p /\ stands[c] = Idle /\ owner[p] = None

\* @type: (Str) => Bool;
Takeable(p) ==
    /\ state[p] = "Ready"
    /\ owner[p] = None
    /\ reapPending[p] # None => owner[reapPending[p]] = None

\* @type: (Str) => Set(Str);
ChildrenOf(p) == {q \in Procs : ParentOf[q] = p}

\* p's wait4 decides to block: it has a live child, none of its children
\* has exited, and no wake is pending. The second clause is Wait4Block.tla's
\* RECHECK (#550): a parent never publishes Blocked beside a zombie child.
\* @type: (Str) => Bool;
WaitsForChild(p) ==
    /\ \E q \in ChildrenOf(p) : state[q] \in {"Running", "Ready", "Napping", "Blocked"}
    /\ \A q \in ChildrenOf(p) : state[q] # "Exited"
    /\ reapPending[p] = None

----------------------------------------------------------------------------
(* Initial state: the parent runs on c0 and its child has been allocated;  *)
(* c1 idles.                                                               *)

Init ==
    /\ state = [p \in Procs |-> IF p = "parent" THEN "Running"
                               ELSE IF p = "other" THEN "Ready"
                               ELSE "Constructing"]
    /\ current = [c \in Cores |-> IF c = "c0" THEN "parent" ELSE None]
    /\ reserved = [c \in Cores |-> None]
    /\ stands = [c \in Cores |-> IF c = "c0" THEN "parent" ELSE Idle]
    /\ owner = [p \in Procs |-> IF p = "parent" THEN "c0" ELSE None]
    /\ interrupted = [c \in Cores |-> FALSE]
    /\ reapPending = [p \in Procs |-> None]
    \* kernel_idle_boot_reenter and the secondary entry reset the word.
    /\ idleRaised = [c \in Cores |-> FALSE]
    \* The entry files zero the IRQ stack's word before anything runs.
    /\ irqRaised = [c \in Cores |-> FALSE]

----------------------------------------------------------------------------
(* Actions *)

\* clone publishes the child q: it becomes the core's current process while
\* still Constructing, and the core still stands on the parent's stack.
\* @type: (Str, Str) => Bool;
CloneBegin(c, q) ==
    /\ ParentOf[q] # None
    /\ Settled(c, ParentOf[q])
    /\ state[q] = "Constructing"
    /\ reserved[c] = None
    /\ current' = [current EXCEPT ![c] = q]
    /\ UNCHANGED <<state, reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The child's frame is installed: it is Running and the parent Ready.
CloneFinish(c) ==
    /\ current[c] # None
    /\ state[current[c]] = "Constructing"
    /\ ParentOf[current[c]] # None
    /\ state' = [state EXCEPT ![ParentOf[current[c]]] = "Ready",
                               ![current[c]] = "Running"]
    /\ UNCHANGED <<current, reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The exception return completes the physical switch: the core leaves the
\* stack it stood on (releasing it unless it is the idle stack) and takes
\* ownership of its current process's stack.
SwitchComplete(c) ==
    /\ current[c] # None
    /\ state[current[c]] = "Running"
    /\ stands[c] # current[c]
    /\ owner[current[c]] = None
    /\ owner' = [p \in Procs |->
                   IF p = current[c] THEN c
                   ELSE IF p = stands[c] THEN None
                   ELSE owner[p]]
    /\ stands' = [stands EXCEPT ![c] = current[c]]
    /\ interrupted' = [interrupted EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<state, current, reserved, reapPending, idleRaised, irqRaised>>

\* A core reserves a takeable Ready process as its successor. An idle core
\* reserves from its idle stack; a core running a process reserves the
\* successor it will switch to. From a zombie's stack this is the removed
\* kernel_process_exit_await_successor, which only EXIT_IDLES = FALSE
\* still does.
\* A running process asks for a successor only from code it runs: a
\* syscall or block on its own stack, or a tick inside an interrupt taken
\* from it. Between a commit or switch and the exception return that
\* completes it the core selects nothing, so a process always reaches EL0
\* once it is switched to -- except a clone child's first return, where a
\* deferred timer request is consumed on the parent's stack
\* (CloneReschedule). Without this, a process could be preempted on every
\* turn before it ever ran (GitHub issue #803).
Reserve(c, p) ==
    /\ reserved[c] = None
    /\ \/ current[c] # None /\ state[current[c]] = "Running"
          /\ \/ Settled(c, current[c])
             \/ Departed(c, current[c])
             \/ stands[c] = ParentOf[current[c]]
       \/ current[c] = None /\ stands[c] = Idle
       \/ current[c] = None /\ ~EXIT_IDLES
          /\ stands[c] \in Procs /\ state[stands[c]] = "Exited"
    /\ Takeable(p)
    /\ state' = [state EXCEPT ![p] = "Running"]
    /\ reserved' = [reserved EXCEPT ![c] = p]
    \* #1381: from the idle loop (kernel_process_secondary_start) the span
    \* is raised on the idle stack and never ended there: the start resumes
    \* the process, and the idle stack is left with the word raised.
    /\ idleRaised' = IF current[c] = None /\ stands[c] = Idle
                     THEN [idleRaised EXCEPT ![c] = TRUE] ELSE idleRaised
    \* #1382: inside an interrupt taken from EL0 (the tick's
    \* kernel_process_schedule) the span is raised on the IRQ stack, and the
    \* switch it leads to resumes the successor without ending it there.
    /\ irqRaised' = IF interrupted[c] THEN [irqRaised EXCEPT ![c] = TRUE]
                    ELSE irqRaised
    /\ UNCHANGED <<current, stands, owner, interrupted, reapPending>>

\* The reserved successor becomes current on a core with no running
\* current process: an idle core, or one whose current process has exited.
Commit(c) ==
    /\ reserved[c] # None
    /\ \/ current[c] = None
       \/ current[c] # None /\ state[current[c]] = "Exited"
    /\ current' = [current EXCEPT ![c] = reserved[c]]
    /\ reserved' = [reserved EXCEPT ![c] = None]
    /\ UNCHANGED <<state, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The reserved successor replaces a running current process, which is
\* preempted (Ready), napping, or the parent blocking in wait4. The core
\* still stands on the outgoing process's stack -- or, inside an interrupt
\* taken from EL0, on its idle (IRQ) stack, the process's already released.
\* The interrupt then returns to the successor, which it was not taken
\* from: the core is no longer inside an interrupt of its current process
\* (#803; a stale flag let the successor be switched away or leave by
\* TickLeave before it ever ran).
SwitchAway(c, how) ==
    /\ reserved[c] # None
    /\ current[c] # None
    /\ Settled(c, current[c]) \/ Departed(c, current[c])
    /\ state[current[c]] = "Running"
    /\ \/ how = "Ready"
       \/ how = "Napping"
       \/ how = "Blocked" /\ WaitsForChild(current[c])
    /\ state' = [state EXCEPT ![current[c]] = how]
    /\ current' = [current EXCEPT ![c] = reserved[c]]
    /\ reserved' = [reserved EXCEPT ![c] = None]
    /\ interrupted' = [interrupted EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<stands, owner, reapPending, idleRaised, irqRaised>>

\* A deferred timer request may select another process from the child's
\* clone return before the physical stack switch. The child's installed
\* frame is saved, it becomes Ready, and this core still owns the parent's
\* Ready stack until SwitchComplete takes the reserved successor's stack.
CloneReschedule(c) ==
    /\ current[c] # None
    /\ ParentOf[current[c]] # None
    /\ state[current[c]] = "Running"
    /\ owner[current[c]] = None
    /\ stands[c] = ParentOf[current[c]]
    /\ owner[stands[c]] = c
    /\ state[stands[c]] = "Ready"
    /\ ~interrupted[c]
    /\ reserved[c] # None
    /\ state' = [state EXCEPT ![current[c]] = "Ready"]
    /\ current' = [current EXCEPT ![c] = reserved[c]]
    /\ reserved' = [reserved EXCEPT ![c] = None]
    /\ UNCHANGED <<stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The parent calls wait4 before the child has exited and blocks with no
\* successor. The core has no current process and still stands on the
\* parent's stack.
Wait4Block(c) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ reserved[c] = None
    /\ WaitsForChild(current[c])
    /\ state' = [state EXCEPT ![current[c]] = "Blocked"]
    /\ current' = [current EXCEPT ![c] = None]
    /\ UNCHANGED <<reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* A process naps with no successor, the same way.
Nap(c) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ reserved[c] = None
    /\ state' = [state EXCEPT ![current[c]] = "Napping"]
    /\ current' = [current EXCEPT ![c] = None]
    /\ UNCHANGED <<reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The nap's deadline passes: the process is Ready, wherever its stack is.
\* @type: (Str) => Bool;
Wake(p) ==
    /\ state[p] = "Napping"
    /\ state' = [state EXCEPT ![p] = "Ready"]
    /\ UNCHANGED <<current, reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* The child exits and becomes a zombie. A parent Blocked in wait4 is woken
\* and left Ready with its continuation -- that parent and no other process.
\* The core has no current process and still stands on the zombie's stack.
\* A process with no parent (init) does not exit in this model.
\* Settled is all the exit asks, so the action covers an exit from a
\* syscall and one from the return-to-EL0 hook after SwitchComplete
\* (signal_return_exit, #949) alike.
ChildExit(c) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ ParentOf[current[c]] # None
    /\ reserved[c] = None
    /\ LET child == current[c]
           parent == ParentOf[current[c]]
           wakes == state[parent] = "Blocked"
       IN  /\ state' = [state EXCEPT
                          ![child] = "Exited",
                          ![parent] = IF wakes THEN "Ready" ELSE @]
           /\ reapPending' = IF wakes THEN [reapPending EXCEPT ![parent] = child]
                                      ELSE reapPending
    /\ current' = [current EXCEPT ![c] = None]
    /\ UNCHANGED <<reserved, stands, owner, interrupted, idleRaised, irqRaised>>

\* The same exit, when the parent is Blocked in wait4 and this core may run
\* it: the parent is woken and reserved for this core at once, and a later
\* Commit makes it current. Allowed only when no core owns the parent's
\* stack; otherwise ChildExit above leaves it Ready.
\* WAKE_START_CHECKS_STACK = FALSE drops that check.
ChildExitStart(c) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ ParentOf[current[c]] # None
    /\ reserved[c] = None
    /\ LET child == current[c]
           parent == ParentOf[current[c]]
       IN  /\ state[parent] = "Blocked"
           /\ WAKE_START_CHECKS_STACK => owner[parent] = None
           /\ state' = [state EXCEPT ![child] = "Exited", ![parent] = "Running"]
           /\ reserved' = [reserved EXCEPT ![c] = parent]
           /\ reapPending' = [reapPending EXCEPT ![parent] = child]
    /\ UNCHANGED <<current, stands, owner, interrupted, idleRaised, irqRaised>>

\* The same exit, handing this core to another takeable Ready process in the
\* same hold (kernel_process_child_exit's ready take of the parent, or of
\* kernel_process_next_ready's successor, #1831): the successor is reserved
\* at once, and a later Commit makes it current, as after ChildExitStart.
\* A parent this exit wakes is not a candidate: it was Blocked, and a
\* woken parent carries the child's still owned stack (Takeable). Nothing
\* waits on the zombie's stack, so EXIT_IDLES's deadlock is not this.
\* @type: (Str, Str) => Bool;
ChildExitHandoff(c, p) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ ParentOf[current[c]] # None
    /\ reserved[c] = None
    /\ p # current[c]
    /\ Takeable(p)
    /\ LET child == current[c]
           parent == ParentOf[current[c]]
           wakes == state[parent] = "Blocked"
       IN  /\ state' = [state EXCEPT
                          ![child] = "Exited",
                          ![parent] = IF wakes THEN "Ready" ELSE @,
                          ![p] = "Running"]
           /\ reapPending' = IF wakes THEN [reapPending EXCEPT ![parent] = child]
                                      ELSE reapPending
    /\ reserved' = [reserved EXCEPT ![c] = p]
    /\ UNCHANGED <<current, stands, owner, interrupted, idleRaised, irqRaised>>

\* A core with no current process moves to its idle stack and releases the
\* stack it stood on: an exited process's (kernel_process_stack_idle_complete),
\* or a blocked, napping or already woken one's
\* (kernel_process_stack_idle_blocked). With EXIT_IDLES = FALSE, a core
\* standing on a zombie's stack does not.
IdleEnter(c) ==
    /\ current[c] = None
    /\ reserved[c] = None
    /\ stands[c] # Idle
    /\ state[stands[c]] # "Running"
    /\ EXIT_IDLES \/ state[stands[c]] # "Exited"
    /\ owner' = [owner EXCEPT ![stands[c]] = None]
    /\ stands' = [stands EXCEPT ![c] = Idle]
    \* kernel_idle_exit_reenter, kernel_idle_block_reenter: the reset (#1381).
    /\ idleRaised' = [idleRaised EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<state, current, reserved, interrupted, reapPending, irqRaised>>

\* The parent finishes wait4 by reaping the zombie q: woken from its wait
\* to reap q, or calling wait4 after its child q has already exited.
\* @type: (Str, Str) => Bool;
Wait4Reap(c, q) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ reapPending[current[c]] = q \/ ParentOf[q] = current[c]
    /\ state[q] = "Exited"
    /\ owner[q] = None
    /\ state' = [state EXCEPT ![q] = "Reaped"]
    /\ reapPending' = [p \in Procs |-> IF reapPending[p] = q THEN None ELSE reapPending[p]]
    /\ UNCHANGED <<current, reserved, stands, owner, interrupted, idleRaised, irqRaised>>

\* A running process stops being this core's current process without
\* exiting: an excluded process at a syscall return
\* (kernel_process_core0_leave_excluded), a Migrate, a timer leave. It is
\* still Running, and the core still stands on a stack. Only asked from the
\* process's own stack when LEAVE_CHECKS_STACK holds.
LeaveBegin(c) ==
    /\ current[c] # None
    /\ state[current[c]] = "Running"
    /\ reserved[c] = None
    /\ stands[c] # Idle
    /\ LEAVE_CHECKS_STACK => stands[c] = current[c]
    /\ current' = [current EXCEPT ![c] = None]
    /\ UNCHANGED <<state, reserved, stands, owner, interrupted, reapPending, idleRaised, irqRaised>>

\* An interrupt taken from EL0: its entry moves the core to its IRQ stack
\* and releases the interrupted process's stack, which stays current and
\* Running. SwitchComplete at the exception return takes it back.
InterruptDepart(c) ==
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ state[current[c]] = "Running"
    /\ reserved[c] = None
    /\ owner' = [owner EXCEPT ![current[c]] = None]
    /\ stands' = [stands EXCEPT ![c] = Idle]
    /\ interrupted' = [interrupted EXCEPT ![c] = TRUE]
    \* #1382: an entry that is not nested starts the IRQ stack's word at
    \* zero (the generated exception_entry); IRQ_ENTRY_RESETS = FALSE skips it.
    /\ irqRaised' = IF IRQ_ENTRY_RESETS THEN [irqRaised EXCEPT ![c] = FALSE]
                    ELSE irqRaised
    /\ UNCHANGED <<state, current, reserved, reapPending, idleRaised>>

\* GitHub issue #992: a tick taken at EL1, inside a syscall the current
\* process runs on its own stack, switches to the reserved successor. The
\* preempted process is Ready while its stack holds live kernel frames:
\* this core keeps owning it and still stands on it, and SwitchComplete
\* releases it at the exception return into the successor. Unlike
\* InterruptDepart the EL1 entry does not release the stack. No EL1 frame
\* is produced outside the stage 8 window (KERNEL_PREEMPTIBLE stays 0);
\* /bin/protocol-trace produces it, and the trace replay accepts those steps.
\* #1323: Settled is what the kernel's PreemptOff spans give the tick: every
\* window where current and the stack disagree holds the count. Here the guard
\* cannot be dropped to a violation, since a reservation only exists settled;
\* the hazard a span excludes (saved_sp stored for the wrong process) is below
\* this model's level and is held by the linear token instead.
PreemptEL1(c) ==
    /\ reserved[c] # None
    /\ current[c] # None
    /\ Settled(c, current[c])
    /\ ~interrupted[c]
    /\ state[current[c]] = "Running"
    /\ state' = [state EXCEPT ![current[c]] = "Ready"]
    /\ current' = [current EXCEPT ![c] = reserved[c]]
    /\ reserved' = [reserved EXCEPT ![c] = None]
    /\ owner' = IF PREEMPT_EL1_KEEPS_STACK THEN owner
                ELSE [owner EXCEPT ![current[c]] = None]
    /\ UNCHANGED <<stands, interrupted, reapPending, idleRaised, irqRaised>>

\* Inside that interrupt, the tick finds the process may no longer run
\* here and nothing else may: it is made Ready, its stack already free, and
\* the core idles.
TickLeave(c) ==
    /\ current[c] # None
    /\ Departed(c, current[c])
    /\ state[current[c]] = "Running"
    /\ reserved[c] = None
    /\ state' = [state EXCEPT ![current[c]] = "Ready"]
    /\ current' = [current EXCEPT ![c] = None]
    /\ interrupted' = [interrupted EXCEPT ![c] = FALSE]
    \* kernel_idle_tick_reenter resets the idle stack's word (#1381);
    \* TICK_IDLE_RESETS = FALSE is the stage 8 land's missing reset.
    /\ idleRaised' = IF TICK_IDLE_RESETS THEN [idleRaised EXCEPT ![c] = FALSE]
                     ELSE idleRaised
    /\ UNCHANGED <<reserved, stands, owner, reapPending, irqRaised>>

\* On its idle stack, kernel_process_stack_idle_yield makes Ready the
\* process whose stack the core stood on, and releases that stack.
LeaveComplete(c) ==
    /\ current[c] = None
    /\ reserved[c] = None
    /\ stands[c] # Idle
    /\ state[stands[c]] = "Running"
    /\ state' = [state EXCEPT ![stands[c]] = "Ready"]
    /\ owner' = [owner EXCEPT ![stands[c]] = None]
    /\ stands' = [stands EXCEPT ![c] = Idle]
    \* kernel_idle_yield_reenter: the reset (#1381).
    /\ idleRaised' = [idleRaised EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<current, reserved, interrupted, reapPending, irqRaised>>

Next ==
    \/ \E p \in Procs : Wake(p)
    \/ \E c \in Cores :
        \/ \E q \in Procs : CloneBegin(c, q)
        \/ CloneFinish(c)
        \/ CloneReschedule(c)
        \/ SwitchComplete(c)
        \/ Commit(c)
        \/ Wait4Block(c)
        \/ Nap(c)
        \/ ChildExit(c)
        \/ ChildExitStart(c)
        \/ \E p \in Procs : ChildExitHandoff(c, p)
        \/ IdleEnter(c)
        \/ \E q \in Procs : Wait4Reap(c, q)
        \/ LeaveBegin(c)
        \/ LeaveComplete(c)
        \/ InterruptDepart(c)
        \/ TickLeave(c)
        \/ PreemptEL1(c)
        \/ \E p \in Procs : Reserve(c, p)
        \/ \E how \in {"Ready", "Napping", "Blocked"} : SwitchAway(c, how)

\* Fairness: each core keeps taking every step open to it except the
\* scheduler's own choices -- a nap, a preemption, a leave -- which may
\* never happen. Once begun, a two-hold sequence is finished.
\* No process is starved: one that some core could reserve infinitely often
\* is eventually reserved. The kernel gives this without affinity, which
\* the model does not have: a switching core rotates through the process
\* tree past the outgoing process (kernel_process_next_ready), an idle core
\* takes the first Ready process it may run and does not stay idle beside
\* one (kernel_process_secondary_start; its STARVED note watches exactly
\* that), and a process leaves a core only when it may not run there. With
\* only per-core fairness a third Ready process could take every turn
\* (GitHub issue #803).
Fairness ==
    /\ \A p \in Procs : WF_vars(Wake(p))
    /\ \A c \in Cores :
        /\ WF_vars(CloneFinish(c))
        /\ WF_vars(SwitchComplete(c))
        /\ WF_vars(Commit(c))
        /\ WF_vars(IdleEnter(c))
        /\ WF_vars(LeaveComplete(c))
        /\ SF_vars(\E p \in Procs : Reserve(c, p))
        /\ SF_vars(\E how \in {"Ready", "Napping", "Blocked"} : SwitchAway(c, how))
        /\ SF_vars(\E q \in Procs : CloneBegin(c, q))
        /\ SF_vars(Wait4Block(c))
        /\ SF_vars(ChildExit(c) \/ ChildExitStart(c)
                        \/ \E p \in Procs : ChildExitHandoff(c, p))
        /\ SF_vars(\E q \in Procs : Wait4Reap(c, q))
    /\ \A p \in Procs : SF_vars(\E c \in Cores : Reserve(c, p))

Spec == Init /\ [][Next]_vars /\ Fairness

----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ \A p \in Procs :
           state[p] \in {"Constructing", "Ready", "Running", "Blocked",
                         "Napping", "Exited", "Reaped"}
    /\ \A c \in Cores : current[c] \in Procs \union {None}
    /\ \A c \in Cores : reserved[c] \in Procs \union {None}
    /\ \A c \in Cores : stands[c] \in Procs \union {Idle}
    /\ \A p \in Procs : owner[p] \in Cores \union {None}
    /\ \A c \in Cores : interrupted[c] \in BOOLEAN
    /\ \A p \in Procs : reapPending[p] \in Procs \union {None}
    /\ \A c \in Cores : idleRaised[c] \in BOOLEAN
    /\ \A c \in Cores : irqRaised[c] \in BOOLEAN

\* #601's safety property. A core stands only on a stack it owns; since
\* `owner` names one core per stack, no stack is used by two cores at once.
\* A running process on its own stack therefore runs on a stack it owns.
StackSafety ==
    \A c \in Cores : stands[c] \in Procs => owner[stands[c]] = c

\* A Running process is held by some core -- as its current process, its
\* reserved successor, or the process whose stack it stands on while that
\* process leaves or finishes a clone -- and no process is current or
\* reserved on two cores. A process that is not Running is nobody's
\* reserved successor, and a current process is Running, still
\* Constructing, or exited and awaiting its successor's commit. The lost
\* clone child violates the first clause.
RunningMatchesCores ==
    /\ \A p \in Procs :
           state[p] = "Running" =>
               \E c \in Cores :
                   current[c] = p \/ reserved[c] = p \/ stands[c] = p
    /\ \A c, d \in Cores :
           c # d =>
               /\ current[c] # None => current[c] # current[d]
               /\ reserved[c] # None => reserved[c] # reserved[d]
               /\ reserved[c] # None => reserved[c] # current[d]
    /\ \A c \in Cores :
           /\ reserved[c] # None => state[reserved[c]] = "Running"
           /\ current[c] # None =>
                  state[current[c]] \in {"Running", "Constructing", "Exited"}

\* A core's current process, and the successor it has reserved, have a
\* stack no OTHER core owns: a process is started only on a free stack, or
\* its own core's. #609's direct start of a parent whose blocking core
\* still stood on its stack violates this.
StartsOnFreeStack ==
    \A c \in Cores :
        /\ current[c] # None => owner[current[c]] \in {None, c}
        /\ reserved[c] # None => owner[reserved[c]] \in {None, c}

\* Wait4Block.tla's NoLostWakeup (#550), over every parent: no process
\* sleeps in wait4 while one of its children is a zombie, which nothing
\* would wake.
NoLostWakeup ==
    \A p \in Procs :
        state[p] = "Blocked" => \A q \in ChildrenOf(p) : state[q] # "Exited"

\* GitHub issue #1381: a core in its idle loop with nothing reserved -- the
\* wfi, whose blockable check asks the idle stack's preempt word to be zero
\* -- finds no span raised there. Every idle entry resets the word; the
\* tick's did not (#638 stage 8 land).
IdleWaitsUnraised ==
    \A c \in Cores :
        (current[c] = None /\ reserved[c] = None /\ stands[c] = Idle)
            => ~idleRaised[c]

\* GitHub issue #1382: inside an interrupt, before the tick reserves a
\* successor, the IRQ stack's preempt word holds no span: a raise left by an
\* earlier interrupt's switch would count against this handler's regions.
IrqEntersUnraised ==
    \A c \in Cores : (interrupted[c] /\ reserved[c] = None) => ~irqRaised[c]

\* The state without the two preempt words, which no guard reads. The
\* other variant checks CloneReschedule's reach and ChildReaped under this
\* view: with the words its liveness run took 15 minutes instead of
\* seconds (#1382). The fixed variant checks the words' invariants over the
\* full state.
WordlessView ==
    <<state, current, reserved, stands, owner, interrupted, reapPending>>

\* The construction phase can downgrade only its own parent's PTEs.
\* Until CloneFinish, the parent stack stays in the cloning core's hands
\* and the parent cannot be current or reserved on another core.
CloneParentExclusive ==
    \A c \in Cores :
        IF current[c] = None THEN TRUE ELSE
        IF state[current[c]] # "Constructing" THEN TRUE ELSE
            LET p == ParentOf[current[c]] IN
                /\ p # None
                /\ owner[p] = c
                /\ stands[c] = p
                /\ \A d \in Cores \ {c} : current[d] # p /\ reserved[d] # p

\* The one invariant Apalache's shallow check is given: both defects that
\* break a safety property are found through it.
CoreInvariants == RunningMatchesCores /\ StartsOnFreeStack /\ CloneParentExclusive

\* The parent's wait4 completes: the child is reaped.
ChildReaped == <>(state["child"] = "Reaped")

----------------------------------------------------------------------------
(* Constant initializers for Apalache. *)

TwoProcs ==
    /\ Cores = {"c0", "c1"}
    /\ Procs = {"parent", "child"}
    /\ ParentOf = [p \in {"parent", "child"} |-> IF p = "child" THEN "parent" ELSE "none"]
CInitFixed ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitOther ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ Cores = {"c0", "c1"}
    /\ Procs = {"parent", "child", "other"}
    /\ ParentOf = [p \in {"parent", "child", "other"} |-> IF p = "child" THEN "parent" ELSE "none"]
CInitExitWaits ==
    EXIT_IDLES = FALSE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitLeaveUnchecked ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = FALSE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitPreemptReleases ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = FALSE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitWakeStartUnchecked ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = FALSE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitTickIdleKeeps ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = FALSE /\ IRQ_ENTRY_RESETS = TRUE
    /\ TwoProcs
CInitIrqEntryKeeps ==
    EXIT_IDLES = TRUE /\ LEAVE_CHECKS_STACK = TRUE /\ WAKE_START_CHECKS_STACK = TRUE
    /\ PREEMPT_EL1_KEEPS_STACK = TRUE /\ TICK_IDLE_RESETS = TRUE /\ IRQ_ENTRY_RESETS = FALSE
    /\ TwoProcs

=============================================================================
