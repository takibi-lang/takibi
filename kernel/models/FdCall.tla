------------------------------ MODULE FdCall ------------------------------
(***************************************************************************)
(* GitHub issue #2612: a system call that asks an open file two questions  *)
(* while another thread of the process closes and replaces the number it   *)
(* was given.                                                              *)
(*                                                                         *)
(* Two files. Number 1 names file 1 and is what the call was given; number *)
(* 2 names file 2. The other thread closes number 1, replaces it by file 2 *)
(* (dup3), and closes number 2, in any order. Each takes the entry out in  *)
(* one hold of the table and releases the old file's reference after the   *)
(* hold, as unified_fd_close and unified_fd_replace do. It copies again    *)
(* only after the reference of its last copy is released, which keeps the  *)
(* states finite.                                                          *)
(*                                                                         *)
(* The call looks the number up once, in a hold of the table, and takes    *)
(* there what keeps the file (an operation on its open file description,   *)
(* or a pin on its object); it asks, and gives the hold back at its end,   *)
(* also when the process is killed inside the call. A file's record is     *)
(* freed when no descriptor reference and no call's hold is left.          *)
(*                                                                         *)
(* What holds:                                                             *)
(*   OneFile  every answer of one call comes from the file that the        *)
(*            lookup found, and none says that it is gone.                 *)
(*   FreeOk   no record is freed that a reference or a hold still names.   *)
(*   NoLeak   once the call is done and nothing is left to release, a      *)
(*            record without a descriptor reference is freed.              *)
(*                                                                         *)
(* Controls: perlookup looks the number up for each question, as the       *)
(* kernel did before #2612 (OneFile). pinlater reads the entry in one step *)
(* and takes the hold in the next (OneFile: the file can go in between,    *)
(* and the call says it is not open). nohold resolves once and keeps no    *)
(* hold (OneFile). killkeeps ends a killed call without giving the hold    *)
(* back (NoLeak); the linear type of the held file refuses that in Takibi. *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Bool;
    PER_LOOKUP,  \* each question looks the number up again
    \* @type: Bool;
    ONE_HOLD,    \* the lookup and what keeps the file are one hold
    \* @type: Bool;
    KEEPS,       \* the call takes a hold on the file at all
    \* @type: Bool;
    KILL_GIVES   \* a killed call gives its hold back

Files == 1 .. 2
Numbers == 1 .. 2

VARIABLES
    \* @type: Int -> Int;
    entry,   \* the file a number names; 0 when it is free
    \* @type: Int -> Int;
    refs,    \* per file, the descriptor references
    \* @type: Int -> Int;
    owed,    \* per file, references taken out of the table, not yet released
    \* @type: Int -> Int;
    holds,   \* per file, the call's hold
    \* @type: Int -> Bool;
    freed,
    \* @type: Str;
    pc,
    \* @type: Int;
    found,   \* the file the call's lookup found; 0 before, and for EBADF
    \* @type: Int;
    first,   \* the first answer: a file, 0 for "not open", -1 not asked
    \* @type: Int;
    second

vars == <<entry, refs, owed, holds, freed, pc, found, first, second>>
\* @type: <<Int -> Int, Int -> Int, Int -> Int>>;
table == <<entry, refs, owed>>
\* @type: <<Int, Int>>;
answers == <<first, second>>

Init ==
    /\ entry = [n \in Numbers |-> n]
    /\ refs = [f \in Files |-> 1]
    /\ owed = [f \in Files |-> 0]
    /\ holds = [f \in Files |-> 0]
    /\ freed = [f \in Files |-> FALSE]
    /\ pc = "start"
    /\ found = 0 /\ first = -1 /\ second = -1

----------------------------------------------------------------------------
(* The other thread.                                                       *)

Close(n) ==
    /\ entry[n] # 0
    /\ entry' = [entry EXCEPT ![n] = 0]
    /\ owed' = [owed EXCEPT ![entry[n]] = @ + 1]
    /\ UNCHANGED <<refs, holds, freed, pc, found, answers>>

\* dup3(2, 1): the reference and the entry in one hold (#2601).
Replace ==
    /\ entry[2] = 2 /\ entry[1] # 2 /\ refs[2] = 1
    /\ entry' = [entry EXCEPT ![1] = 2]
    /\ refs' = [refs EXCEPT ![2] = @ + 1]
    /\ owed' = IF entry[1] = 0 THEN owed ELSE [owed EXCEPT ![entry[1]] = @ + 1]
    /\ UNCHANGED <<holds, freed, pc, found, answers>>

Release(f) ==
    /\ owed[f] > 0
    /\ owed' = [owed EXCEPT ![f] = @ - 1]
    /\ refs' = [refs EXCEPT ![f] = @ - 1]
    /\ freed' = [freed EXCEPT ![f] = refs[f] = 1 /\ holds[f] = 0]
    /\ UNCHANGED <<entry, holds, pc, found, answers>>

----------------------------------------------------------------------------
(* The call.                                                               *)

\* unified_call_file: the entry and the hold, in one hold of the table.
Resolve ==
    /\ ~PER_LOOKUP /\ ONE_HOLD /\ pc = "start"
    /\ found' = entry[1]
    /\ pc' = IF entry[1] = 0 THEN "done" ELSE "first"
    /\ holds' = IF entry[1] = 0 \/ ~KEEPS THEN holds
                ELSE [holds EXCEPT ![entry[1]] = @ + 1]
    /\ UNCHANGED <<table, freed, answers>>

\* The control: the lookup alone.
Look ==
    /\ ~PER_LOOKUP /\ ~ONE_HOLD /\ pc = "start"
    /\ found' = entry[1]
    /\ pc' = IF entry[1] = 0 THEN "done" ELSE "pin"
    /\ UNCHANGED <<table, holds, freed, answers>>

\* The hold, later: a file whose last reference went meanwhile has no
\* record to take, and the call answers that it is not open.
Pin ==
    /\ pc = "pin"
    /\ IF refs[found] = 0
       THEN /\ first' = 0 /\ pc' = "done" /\ UNCHANGED holds
       ELSE /\ holds' = [holds EXCEPT ![found] = @ + 1]
            /\ pc' = "first" /\ UNCHANGED first
    /\ UNCHANGED <<table, freed, found, second>>

\* A question of the held file: its record, unless it was freed.
Of(f) == IF freed[f] THEN 0 ELSE f

AskFirst ==
    /\ ~PER_LOOKUP /\ pc = "first"
    /\ first' = Of(found)
    /\ pc' = "second"
    /\ UNCHANGED <<table, holds, freed, found, second>>

AskSecond ==
    /\ ~PER_LOOKUP /\ pc = "second"
    /\ second' = Of(found)
    /\ pc' = "end"
    /\ UNCHANGED <<table, holds, freed, found, first>>

\* The control: each question is a lookup of the number.
LookFirst ==
    /\ PER_LOOKUP /\ pc = "start"
    /\ found' = entry[1]
    /\ first' = entry[1]
    /\ pc' = IF entry[1] = 0 THEN "done" ELSE "second"
    /\ UNCHANGED <<table, holds, freed, second>>

LookSecond ==
    /\ PER_LOOKUP /\ pc = "second"
    /\ second' = entry[1]
    /\ pc' = "done"
    /\ UNCHANGED <<table, holds, freed, found, first>>

GiveBack ==
    IF KEEPS /\ ~PER_LOOKUP
    THEN /\ holds' = [holds EXCEPT ![found] = @ - 1]
         /\ freed' = [freed EXCEPT ![found] =
                        @ \/ (refs[found] = 0 /\ holds[found] = 1)]
    ELSE UNCHANGED <<holds, freed>>

\* unified_call_file_end, or syscall_with_position's operation_end.
End ==
    /\ pc = "end"
    /\ GiveBack
    /\ pc' = "done"
    /\ UNCHANGED <<table, found, answers>>

\* A signal ends the process inside the call.
Kill ==
    /\ ~PER_LOOKUP /\ pc \in {"first", "second", "end"}
    /\ IF KILL_GIVES THEN GiveBack ELSE UNCHANGED <<holds, freed>>
    /\ pc' = "done"
    /\ UNCHANGED <<table, found, answers>>

Next ==
    \/ \E n \in Numbers : Close(n)
    \/ Replace
    \/ \E f \in Files : Release(f)
    \/ Resolve \/ Look \/ Pin \/ AskFirst \/ AskSecond
    \/ LookFirst \/ LookSecond
    \/ End \/ Kill

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
OneFile ==
    /\ first = -1 \/ first = found
    /\ second = -1 \/ second = found

FreeOk == \A f \in Files : freed[f] => refs[f] = 0 /\ holds[f] = 0

NoLeak ==
    (pc = "done" /\ \A f \in Files : owed[f] = 0) =>
        \A f \in Files : refs[f] = 0 => freed[f]

Safety == OneFile /\ FreeOk /\ NoLeak

CInitFixed ==
    PER_LOOKUP = FALSE /\ ONE_HOLD = TRUE /\ KEEPS = TRUE /\ KILL_GIVES = TRUE
CInitPerLookup ==
    PER_LOOKUP = TRUE /\ ONE_HOLD = TRUE /\ KEEPS = TRUE /\ KILL_GIVES = TRUE
CInitPinLater ==
    PER_LOOKUP = FALSE /\ ONE_HOLD = FALSE /\ KEEPS = TRUE /\ KILL_GIVES = TRUE
CInitNoHold ==
    PER_LOOKUP = FALSE /\ ONE_HOLD = TRUE /\ KEEPS = FALSE /\ KILL_GIVES = TRUE
CInitKillKeeps ==
    PER_LOOKUP = FALSE /\ ONE_HOLD = TRUE /\ KEEPS = TRUE /\ KILL_GIVES = FALSE
=============================================================================
