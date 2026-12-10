----------------------------- MODULE LogRing -----------------------------
EXTENDS Integers, FiniteSets

(***************************************************************************)
(* The lockless multi-writer kernel log ring (GitHub issue #613, option B  *)
(* with multi-slot records; docs/LOG_RING_DESIGN.md). Written before the  *)
(* ring code, which is kernel/printk/log.tkb (kernel/models/README.md maps *)
(* each action to its function).                                           *)
(*                                                                         *)
(* N fixed slots. Sequence s lives in slot s % N. Each slot has one state *)
(* word (seq, state): state is Free (never used), Reserved, Committed or  *)
(* Discarded. Beside it the slot has an owner field (`span` below, with   *)
(* the cpu): the record's slot count in its first slot and 0 -- the       *)
(* continuation mark -- in the others. GitHub issue #1585 (D35, Linux     *)
(* printk_ringbuffer's layout): the owner field is not in the CAS word;   *)
(* the owner writes it with the text, before the commit's release, and   *)
(* the reader reads it with the text, after its acquire of the state.    *)
(*                                                                         *)
(* A writer reserves a record of k <= K slots with ONE CAS on `head`       *)
(* (h -> h + k), then claims each slot h+i with a CAS from the previous   *)
(* occupant (an older sequence, Committed or Discarded) -- or Free, never *)
(* used -- to (h+i, Reserved). If the previous occupant is not finished   *)
(* (a stalled writer still holds it Reserved) or is newer, the            *)
(* writer does not wait: the claim is Refused, every sequence of the      *)
(* record is reported lost, the slots it already claimed are Discarded,   *)
(* and it holds no token. Otherwise it writes the text and commits each   *)
(* slot by a release CAS (seq, Reserved) -> (seq, Committed),              *)
(* continuations first and the first slot last.                            *)
(*                                                                         *)
(* One reader takes no lock. For the next sequence it acquire-loads the   *)
(* first slot's word, requires (rnext, Committed), reads span >= 1 and   *)
(* copies the text, and re-loads the word; for a two-slot record it then *)
(* does the same on the continuation, requiring (rnext+1, Committed) and *)
(* span 0. Anything                                                       *)
(* else is in flight, discarded (reported by the writer that refused) or  *)
(* overwritten, and the reader reports the sequence lost and moves on.    *)
(* Overwrite is oldest-first by construction: a claim of s replaces s-N.  *)
(*                                                                         *)
(* One action per atomic access, since there is no lock. Text is one      *)
(* value per slot: the sequence whose writer stored it; a copy holding    *)
(* any other value is torn. The model is sequentially consistent; the     *)
(* AArch64 orderings that make it so are the litmus tests under           *)
(* kernel/models/litmus/ (LogRing*.litmus).                                *)
(*                                                                         *)
(* Bound: NW writers, N slots, K = 2, sequences below MAXSEQ (6).         *)
(***************************************************************************)

CONSTANTS
    \* @type: Int;
    NW,              \* writers
    \* @type: Int;
    N,               \* slots
    \* @type: Bool;
    SEQ_IN_WORD,     \* FALSE: the ABA control, a state word without seq
    \* @type: Bool;
    TRUST_RESERVED,  \* TRUE: the reader accepts a Reserved slot
    \* @type: Bool;
    CHECK_PREV,      \* FALSE: a claim ignores the previous occupant
    \* @type: Bool;
    CONT_SEQ,        \* FALSE: the reader accepts any continuation mark
    \* @type: Bool;
    REPORT_REFUSAL,  \* FALSE: a refused writer discards without reporting
    \* @type: Bool;
    PREV_EXACT,      \* TRUE: a claim requires exactly seq s-N, not any older
    \* @type: Int;
    SEQ_MOD,         \* the state word keeps seq modulo this (GitHub issue
                     \* #1585: 2^16 on RV32, 2^48 on AArch64)
    \* @type: Bool;
    HEAD_CHECK,      \* FALSE: the reader skips the head check after its copy
    \* @type: Int;
    MAXSEQ           \* sequences below it: 6 in every cfg; larger only in
                     \* LogRingTrace.tla's replay of a kernel window (#656)

K == 2

Writers == 1 .. NW
Slots == 0 .. N - 1
Seqs == 0 .. MAXSEQ - 1

\* Apalache wants constant ranges, so variable ones are filtered from these.
\* The sequences a .. a + n - 1:
Run(a, n) == {s \in 0 .. MAXSEQ + 1 : a <= s /\ s < a + n}
\* The slot indexes 0 .. n - 1 of a record:
Idx(n) == {j \in 0 .. K - 1 : j < n}

VARIABLES
    \* @type: Int;
    head,          \* next sequence to reserve
    \* @type: Int -> {seq: Int, st: Str, span: Int};
    word,          \* per slot: its state word
    \* @type: Int -> Int;
    text,          \* per slot: the sequence whose writer stored the text (-1 none)
    \* @type: Int -> Str;
    wpc,           \* per writer: "idle" | "claim" | "write" | "commit"
    \* @type: Int -> Int;
    wseq,          \* per writer: first sequence of its record
    \* @type: Int -> Int;
    wk,            \* per writer: slots in its record
    \* @type: Int -> Int;
    wi,            \* per writer: slot index it works on next
    \* @type: Str;
    rpc,           \* "idle" | "headcopy" | "headcheck" | "contcopy" | "contcheck"
    \* @type: Int;
    rnext,         \* next sequence the reader accounts for
    \* @type: Int;
    rspan,         \* span read from the first slot
    \* @type: Int;
    copyH,         \* copied text of the first slot
    \* @type: Int;
    copyC,         \* copied text of the continuation
    \* @type: Set(Int);
    returned,      \* sequences the reader returned
    \* @type: Set(Int);
    reported,      \* sequences reported lost (by a refused writer or the reader)
    \* @type: Bool;
    tornReturned,  \* was a copy mixing records ever returned
    \* @type: Bool;
    needless       \* was a claim ever refused over a finished, older occupant

vars == <<head, word, text, wpc, wseq, wk, wi, rpc, rnext, rspan, copyH,
          copyC, returned, reported, tornReturned, needless>>
wvars == <<wpc, wseq, wk, wi>>
rvars == <<rpc, rnext, rspan, copyH, copyC, returned>>

Init ==
    /\ head = 0
    /\ word = [s \in Slots |-> [seq |-> -1, st |-> "Free", span |-> 0]]
    /\ text = [s \in Slots |-> -1]
    /\ wpc = [w \in Writers |-> "idle"]
    /\ wseq = [w \in Writers |-> 0]
    /\ wk = [w \in Writers |-> 0]
    /\ wi = [w \in Writers |-> 0]
    /\ rpc = "idle"
    /\ rnext = 0
    /\ rspan = 0
    /\ copyH = -1
    /\ copyC = -1
    /\ returned = {}
    /\ reported = {}
    /\ tornReturned = FALSE
    /\ needless = FALSE

\* Does word w carry sequence s? Without seq in the word (the ABA control)
\* every comparison of the sequence passes.
\* @type: ({seq: Int, st: Str, span: Int}, Int) => Bool;
\* The word keeps only seq % SEQ_MOD (#1585), so a word of a sequence a
\* multiple of SEQ_MOD away passes too. PrevDone below still compares the
\* full sequences: the writer's wrap-aware comparison in log.tkb agrees with
\* it while the occupant is less than half the field behind, which this
\* bound does not reach.
SeqIs(w, s) == ~SEQ_IN_WORD \/ (w.seq >= 0 /\ w.seq % SEQ_MOD = s % SEQ_MOD)

\* #1585 (D32): the head is a 64-bit count and never wraps. After its copy
\* the reader requires that no claim of a sequence one ring past the record
\* was reserved: head <= r + N. Then every slot of the record holds it or
\* an older one, and the truncated sequence in the word cannot name a newer
\* record.
HeadStill(r) == ~HEAD_CHECK \/ head <= r + N

\* NoTornRead is judged for sequences below SEQ_MOD. At or above it the
\* field has wrapped once, and a slot left unclaimed for SEQ_MOD / N turns
\* (every claim of it refused behind a stalled writer) holds a finished
\* record whose truncated sequence equals the reader's while the head check
\* passes: the residual bound of the narrow field, which the head check does
\* not remove (log.tkb, kernel_log_seq_older). Every cfg but narrowseq and
\* noheadcheck keeps SEQ_MOD above MAXSEQ, so there it judges every read.
Fresh(r) == r < SEQ_MOD

----------------------------------------------------------------------------
(* Writers *)

\* kernel_log_reserve, first CAS: head h -> h + k claims sequences h..h+k-1.
Reserve(w) ==
    /\ wpc[w] = "idle"
    /\ \E k \in 1 .. K :
          /\ head + k <= MAXSEQ
          /\ head' = head + k
          /\ wseq' = [wseq EXCEPT ![w] = head]
          /\ wk' = [wk EXCEPT ![w] = k]
    /\ wi' = [wi EXCEPT ![w] = 0]
    /\ wpc' = [wpc EXCEPT ![w] = "claim"]
    /\ UNCHANGED <<word, text, rvars, reported, tornReturned, needless>>

\* The occupant of the slot for sequence s is finished and older: it may be
\* replaced. Older, not exactly s - N: a refused claim leaves its slot with
\* an earlier turn's record, and PREV_EXACT (the first design) then refuses
\* every later turn of that slot for ever.
\* @type: ({seq: Int, st: Str, span: Int}, Int) => Bool;
FinishedOlder(cur, s) ==
    \/ (cur.st \in {"Committed", "Discarded"} /\ (~SEQ_IN_WORD \/ cur.seq < s))
    \/ cur.st = "Free"

\* @type: ({seq: Int, st: Str, span: Int}, Int) => Bool;
PrevDone(cur, s) ==
    \/ ~CHECK_PREV
    \/ (~PREV_EXACT /\ FinishedOlder(cur, s))
    \/ (PREV_EXACT /\ cur.st \in {"Committed", "Discarded"} /\ SeqIs(cur, s - N))
    \/ (PREV_EXACT /\ cur.st = "Free" /\ s < N)

\* kernel_log_claim: CAS (older, Committed|Discarded) -> (s, Reserved).
Claim(w) ==
    LET s == wseq[w] + wi[w]
        sl == s % N
    IN  /\ wpc[w] = "claim"
        /\ PrevDone(word[sl], s)
        \* The CAS writes the state word only; the owner field keeps the
        \* previous record's until Write.
        /\ word' = [word EXCEPT ![sl] =
                      [seq |-> s, st |-> "Reserved", span |-> word[sl].span]]
        /\ IF wi[w] + 1 = wk[w]
              THEN /\ wpc' = [wpc EXCEPT ![w] = "write"]
                   /\ wi' = [wi EXCEPT ![w] = 0]
              ELSE /\ wpc' = [wpc EXCEPT ![w] = "claim"]
                   /\ wi' = [wi EXCEPT ![w] = wi[w] + 1]
        /\ UNCHANGED <<head, text, wseq, wk, rvars, reported, tornReturned, needless>>

\* The same CAS failing: the record is Refused. Its sequences are reported
\* lost, the slots already claimed (owned by this writer alone) Discarded,
\* and no token is returned.
Refuse(w) ==
    LET s == wseq[w] + wi[w]
        claimed == {(wseq[w] + j) % N : j \in Idx(wi[w])}
    IN  /\ wpc[w] = "claim"
        /\ ~PrevDone(word[s % N], s)
        /\ word' = [sl \in Slots |->
                      IF sl \in claimed
                        THEN [word[sl] EXCEPT !.st = "Discarded"]
                        ELSE word[sl]]
        /\ reported' = IF REPORT_REFUSAL
                         THEN reported \cup Run(wseq[w], wk[w])
                         ELSE reported
        /\ needless' = (needless \/ FinishedOlder(word[s % N], s))
        /\ wpc' = [wpc EXCEPT ![w] = "idle"]
        /\ UNCHANGED <<head, text, wseq, wk, wi, rvars, tornReturned>>

\* Text and the owner field into one slot through the token (release word
\* stores).
Write(w) ==
    LET s == wseq[w] + wi[w]
    IN  /\ wpc[w] = "write"
        /\ text' = [text EXCEPT ![s % N] = s]
        /\ word' = [word EXCEPT ![s % N].span = IF wi[w] = 0 THEN wk[w] ELSE 0]
        /\ IF wi[w] + 1 = wk[w]
              THEN /\ wpc' = [wpc EXCEPT ![w] = "commit"]
                   /\ wi' = [wi EXCEPT ![w] = wk[w] - 1]
              ELSE /\ wpc' = [wpc EXCEPT ![w] = "write"]
                   /\ wi' = [wi EXCEPT ![w] = wi[w] + 1]
        /\ UNCHANGED <<head, wseq, wk, rvars, reported, tornReturned, needless>>

\* kernel_log_commit: release CAS (s, Reserved) -> (s, Committed), the
\* continuation first, the first slot last.
Commit(w) ==
    LET s == wseq[w] + wi[w]
        sl == s % N
    IN  /\ wpc[w] = "commit"
        /\ word[sl].st = "Reserved" /\ SeqIs(word[sl], s)
        /\ word' = [word EXCEPT ![sl].st = "Committed"]
        /\ IF wi[w] = 0
              THEN /\ wpc' = [wpc EXCEPT ![w] = "idle"]
                   /\ wi' = wi
              ELSE /\ wpc' = [wpc EXCEPT ![w] = "commit"]
                   /\ wi' = [wi EXCEPT ![w] = wi[w] - 1]
        /\ UNCHANGED <<head, text, wseq, wk, rvars, reported, tornReturned, needless>>

\* The commit CAS failing: someone took the slot. Only an unfixed variant
\* gets here; the record is gone, and the reader reports its sequence.
CommitLost(w) ==
    LET s == wseq[w] + wi[w]
        sl == s % N
    IN  /\ wpc[w] = "commit"
        /\ ~(word[sl].st = "Reserved" /\ SeqIs(word[sl], s))
        /\ wpc' = [wpc EXCEPT ![w] = "idle"]
        /\ UNCHANGED <<head, word, text, wseq, wk, wi, rvars, reported, tornReturned, needless>>

----------------------------------------------------------------------------
(* The reader *)

\* A first slot the reader may copy as sequence r.
\* @type: ({seq: Int, st: Str, span: Int}, Int) => Bool;
HeadOk(w, r) ==
    /\ SeqIs(w, r)
    /\ (w.st = "Committed" \/ (TRUST_RESERVED /\ w.st = "Reserved"))

\* A continuation the reader may copy as sequence r.
\* @type: ({seq: Int, st: Str, span: Int}, Int) => Bool;
ContOk(w, r) ==
    /\ (~CONT_SEQ \/ SeqIs(w, r))
    /\ w.span = 0
    /\ (w.st = "Committed" \/ (TRUST_RESERVED /\ w.st = "Reserved"))

Skip(r, n, report) ==
    /\ rnext' = r + n
    /\ reported' = IF report THEN reported \cup Run(r, n) ELSE reported
    /\ rpc' = "idle"

\* Acquire-load the first slot's word of rnext.
ReadHead ==
    LET w == word[rnext % N]
    IN  /\ rpc = "idle"
        /\ rnext < head
        /\ IF HeadOk(w, rnext)
              THEN /\ rpc' = "headcopy"
                   /\ UNCHANGED <<rnext, reported>>
              ELSE /\ IF w.st = "Discarded" /\ SeqIs(w, rnext) /\ HeadStill(rnext)
                        THEN Skip(rnext, 1, FALSE)   \* the refusing writer reported it
                        ELSE Skip(rnext, 1, TRUE)    \* in flight, overwritten, or a stray continuation
        /\ UNCHANGED <<head, word, text, wvars, rspan, copyH, copyC, returned, tornReturned, needless>>

\* Read the owner field and copy the text. A span that is the continuation
\* mark, too wide, or past the head is lost (a stray continuation, or the
\* slot already reused); otherwise the re-check below decides.
HeadCopy ==
    LET sp == word[rnext % N].span
    IN  /\ rpc = "headcopy"
        /\ IF sp >= 1 /\ rnext + sp <= head
              THEN /\ rspan' = sp
                   /\ copyH' = text[rnext % N]
                   /\ rpc' = "headcheck"
                   /\ UNCHANGED <<rnext, reported>>
              ELSE /\ Skip(rnext, 1, TRUE)
                   /\ UNCHANGED <<rspan, copyH>>
        /\ UNCHANGED <<head, word, text, wvars, copyC, returned, tornReturned, needless>>

\* Re-load the first slot's word.
HeadCheck ==
    /\ rpc = "headcheck"
    /\ IF ~HeadOk(word[rnext % N], rnext)
          THEN /\ Skip(rnext, rspan, TRUE)
               /\ UNCHANGED <<returned, tornReturned>>
          ELSE IF rspan = 1 /\ ~HeadStill(rnext)
          THEN /\ Skip(rnext, 1, TRUE)
               /\ UNCHANGED <<returned, tornReturned>>
          ELSE IF rspan = 1
          THEN /\ returned' = returned \cup {rnext}
               /\ tornReturned' = (tornReturned \/ (Fresh(rnext) /\ copyH # rnext))
               /\ Skip(rnext, 1, FALSE)
          ELSE /\ rpc' = "contcopy"
               /\ UNCHANGED <<rnext, reported, returned, tornReturned>>
    /\ UNCHANGED <<head, word, text, wvars, rspan, copyH, copyC, needless>>

\* Acquire-load the continuation's word and copy its text.
ContCopy ==
    /\ rpc = "contcopy"
    /\ IF ContOk(word[(rnext + 1) % N], rnext + 1)
          THEN /\ copyC' = text[(rnext + 1) % N]
               /\ rpc' = "contcheck"
               /\ UNCHANGED <<rnext, reported>>
          ELSE /\ Skip(rnext, 2, TRUE)
               /\ UNCHANGED copyC
    /\ UNCHANGED <<head, word, text, wvars, rspan, copyH, returned, tornReturned, needless>>

\* Re-load the continuation's word.
ContCheck ==
    /\ rpc = "contcheck"
    /\ IF ContOk(word[(rnext + 1) % N], rnext + 1) /\ HeadStill(rnext)
          THEN /\ returned' = returned \cup {rnext, rnext + 1}
               /\ tornReturned' = (tornReturned \/
                                   (Fresh(rnext) /\ (copyH # rnext \/ copyC # rnext + 1)))
               /\ Skip(rnext, 2, FALSE)
          ELSE /\ Skip(rnext, 2, TRUE)
               /\ UNCHANGED <<returned, tornReturned>>
    /\ UNCHANGED <<head, word, text, wvars, rspan, copyH, copyC, needless>>

Done ==
    /\ head = MAXSEQ
    /\ \A w \in Writers : wpc[w] = "idle"
    /\ rpc = "idle"
    /\ rnext >= head
    /\ UNCHANGED vars

Next ==
    \/ \E w \in Writers :
          \/ Reserve(w) \/ Claim(w) \/ Refuse(w) \/ Write(w)
          \/ Commit(w) \/ CommitLost(w)
    \/ ReadHead \/ HeadCopy \/ HeadCheck \/ ContCopy \/ ContCheck
    \/ Done

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
(* Properties *)

TypeOK ==
    /\ head \in 0 .. MAXSEQ
    /\ rnext \in 0 .. MAXSEQ + 1
    /\ \A w \in Writers : wpc[w] \in {"idle", "claim", "write", "commit"}
    /\ rpc \in {"idle", "headcopy", "headcheck", "contcopy", "contcheck"}
    /\ returned \subseteq Seqs
    /\ reported \subseteq 0 .. MAXSEQ
    /\ needless \in BOOLEAN

\* No copy the reader returns holds text of another record.
NoTornRead == ~tornReturned

\* Every sequence the reader has gone past was returned or reported lost.
NoSilentLoss == \A s \in Run(0, rnext) : s \in returned \cup reported

\* The slots writer w holds a token for: claimed and not yet committed.
Held(w) ==
    IF wpc[w] = "claim" THEN {(wseq[w] + j) % N : j \in Idx(wi[w])}
    ELSE IF wpc[w] = "write" THEN {(wseq[w] + j) % N : j \in Idx(wk[w])}
    ELSE IF wpc[w] = "commit" THEN {(wseq[w] + j) % N : j \in Idx(wi[w] + 1)}
    ELSE {}

\* A claim is refused only for a writer still holding the slot or a newer
\* record in it, never for a finished older one: otherwise one refusal
\* loses that slot's every later turn, reported but needless.
NoNeedlessRefusal == ~needless

\* No slot is held by two writers at once.
NoDoubleOwner ==
    \A v, w \in Writers : v # w => Held(v) \cap Held(w) = {}

Safety == TypeOK /\ NoTornRead /\ NoSilentLoss /\ NoDoubleOwner /\ NoNeedlessRefusal

----------------------------------------------------------------------------
(* Constant initializers for Apalache. *)

CInitBase(nw, n, seq, trust, prev, cont, report, exact) ==
    /\ NW = nw /\ N = n /\ SEQ_IN_WORD = seq /\ TRUST_RESERVED = trust
    /\ CHECK_PREV = prev /\ CONT_SEQ = cont /\ REPORT_REFUSAL = report
    /\ PREV_EXACT = exact /\ MAXSEQ = 6 /\ SEQ_MOD = 8 /\ HEAD_CHECK = TRUE

\* #1585: the state word keeps the sequence modulo 2N (two turns of the
\* ring), with and without the reader's head check.
CInitNarrow(check) ==
    /\ NW = 2 /\ N = 2 /\ SEQ_IN_WORD = TRUE /\ TRUST_RESERVED = FALSE
    /\ CHECK_PREV = TRUE /\ CONT_SEQ = TRUE /\ REPORT_REFUSAL = TRUE
    /\ PREV_EXACT = FALSE /\ MAXSEQ = 6 /\ SEQ_MOD = 4 /\ HEAD_CHECK = check

CInitFixed == CInitBase(3, 3, TRUE, FALSE, TRUE, TRUE, TRUE, FALSE)
CInitFixed4 == CInitBase(2, 4, TRUE, FALSE, TRUE, TRUE, TRUE, FALSE)
CInitFixed2 == CInitBase(2, 2, TRUE, FALSE, TRUE, TRUE, TRUE, FALSE)
CInitAba == CInitBase(2, 3, FALSE, FALSE, TRUE, TRUE, TRUE, FALSE)
CInitTrustReserved == CInitBase(2, 3, TRUE, TRUE, TRUE, TRUE, TRUE, FALSE)
CInitNoPrev == CInitBase(2, 3, TRUE, FALSE, FALSE, TRUE, TRUE, FALSE)
\* The head check would also catch the overwritten continuation, so this
\* control runs without it to show the continuation's sequence check alone.
CInitContNoSeq ==
    /\ NW = 2 /\ N = 3 /\ SEQ_IN_WORD = TRUE /\ TRUST_RESERVED = FALSE
    /\ CHECK_PREV = TRUE /\ CONT_SEQ = FALSE /\ REPORT_REFUSAL = TRUE
    /\ PREV_EXACT = FALSE /\ MAXSEQ = 6 /\ SEQ_MOD = 8 /\ HEAD_CHECK = FALSE
CInitSilentRefuse == CInitBase(2, 3, TRUE, FALSE, TRUE, TRUE, FALSE, FALSE)
CInitExactPrev == CInitBase(2, 2, TRUE, FALSE, TRUE, TRUE, TRUE, TRUE)
CInitNarrowSeq == CInitNarrow(TRUE)
CInitNoHeadCheck == CInitNarrow(FALSE)

=============================================================================
