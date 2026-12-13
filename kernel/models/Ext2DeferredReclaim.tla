------------------------- MODULE Ext2DeferredReclaim -------------------------
EXTENDS Naturals
\* GitHub issue #1626: inode retirement that finishes with no task (the
\* waiting process went away; ProcessRunningHere::Idle) and finds cleanup
\* outstanding. Before #1626 it took the ext2 mutation lock and spun for the
\* readers inside, which a preemptible kernel cannot do on the idle path.
\* Now it makes one checked try: with the lock free and no reader inside it
\* drains at once; otherwise the batch joins the inode retry queue. The idle
\* loop's pass is what makes the reclaim come: every pass, while the queue
\* holds an entry, makes the same checked try and drains a batch.
\*
\* One batch, one other mutator (a task that takes and gives the lock a
\* bounded number of times and never drains the queue: the pessimistic
\* case), one reader that enters and leaves a bounded number of times, and
\* the idle pass. Bounds stand for "the system eventually quiesces"; the idle
\* pass is fair (WF): an idle CPU passes after every tick.
\*
\* IDLE_PASS = FALSE is the negative control: nothing but the deferring
\* retirement ever looks at the queue, so a deferred batch stays forever and
\* Reclaimed fails (TLC: temporal).
CONSTANT
    \* @type: Bool;
    IDLE_PASS
VARIABLES
    \* @type: Str;
    lock,       \* "free", or "other" (a task mutator); a no-task drain is one step
    \* @type: Int;
    readers,
    \* @type: Str;
    batch,      \* "outstanding", "deferred", "reclaimed"
    \* @type: Int;
    takes,      \* other-mutator takes so far
    \* @type: Int;
    entries,    \* reader entries so far
    \* @type: Bool;
    clean       \* every drain ran with the lock held and no reader inside
vars == <<lock, readers, batch, takes, entries, clean>>

MAX_TAKES == 2
MAX_ENTRIES == 2

Init ==
    /\ lock = "free"
    /\ readers = 0
    /\ batch = "outstanding"
    /\ takes = 0
    /\ entries = 0
    /\ clean = TRUE

\* A task mutator: the lock and a drained reader count, as ext2_mutation_take.
OtherTake ==
    /\ lock = "free"
    /\ readers = 0
    /\ takes < MAX_TAKES
    /\ lock' = "other"
    /\ takes' = takes + 1
    /\ UNCHANGED <<readers, batch, entries, clean>>

OtherGive ==
    /\ lock = "other"
    /\ lock' = "free"
    /\ UNCHANGED <<readers, batch, takes, entries, clean>>

\* ext2_read_admit: a reader counts itself only while no mutation is held.
ReaderEnter ==
    /\ lock = "free"
    /\ readers = 0
    /\ entries < MAX_ENTRIES
    /\ readers' = 1
    /\ entries' = entries + 1
    /\ UNCHANGED <<lock, batch, takes, clean>>

ReaderLeave ==
    /\ readers = 1
    /\ readers' = 0
    /\ UNCHANGED <<lock, batch, takes, entries, clean>>

\* The checked try both no-task takers make: free lock and no reader
\* drains; otherwise nothing is held afterwards (Busy, or abort on
\* ActiveReaders).
CanDrain == lock = "free" /\ readers = 0

\* syscall_finish_inode_retirement_without_current.
Finish ==
    /\ batch = "outstanding"
    /\ batch' = IF CanDrain THEN "reclaimed" ELSE "deferred"
    /\ clean' = (clean /\ (CanDrain => readers = 0))
    /\ UNCHANGED <<lock, readers, takes, entries>>

\* kernel_ext2_reclaim_idle_pass with the queue non-empty and the try won.
IdlePass ==
    /\ IDLE_PASS
    /\ batch = "deferred"
    /\ CanDrain
    /\ batch' = "reclaimed"
    /\ clean' = (clean /\ readers = 0)
    /\ UNCHANGED <<lock, readers, takes, entries>>

Next == OtherTake \/ OtherGive \/ ReaderEnter \/ ReaderLeave \/ Finish \/ IdlePass
Spec == Init /\ [][Next]_vars
    /\ WF_vars(OtherGive) /\ WF_vars(ReaderLeave) /\ WF_vars(Finish)
    /\ WF_vars(IdlePass)

NoDrainBesideReader == clean
Safety == NoDrainBesideReader
Reclaimed == <>(batch = "reclaimed")

CInitFixed == IDLE_PASS = TRUE
CInitNoIdlePass == IDLE_PASS = FALSE

=============================================================================
