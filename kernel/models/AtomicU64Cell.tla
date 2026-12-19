---------------------------- MODULE AtomicU64Cell ----------------------------
(***************************************************************************)
(* GitHub issue #1841 slice 6b (maintainer decision, option C): the RV32  *)
(* AtomicU64Cell, a 64-bit value stored outright as two words under a     *)
(* sequence lock (kernel/arch/riscv/kernel/atomic_u64.tkb).               *)
(*                                                                         *)
(* A writer takes the sequence from even to odd by compare-swap, stores   *)
(* lo, stores hi, and releases the sequence at the next even value. Its   *)
(* interrupts are masked meanwhile, so no reader runs inside it on its    *)
(* own hart; that is the model's atomicity of each step. A reader loads   *)
(* the sequence, retries while it is odd, loads lo and hi, loads the      *)
(* sequence again and retries if it moved.                                *)
(*                                                                         *)
(* Each store writes one value v as the pair (v, v), so a torn view is a  *)
(* pair whose halves differ. What a view is worth (ViewOk): its halves    *)
(* agree, and it is a value whose store finished no earlier than the      *)
(* latest store finished before the read began (no stale view).           *)
(*                                                                         *)
(* Two writers: the kernel's cells are written by one holder at a time    *)
(* (a lock, a capability or the owning core), but the profile session's   *)
(* stop and the next start can store the same cell at once, and the       *)
(* compare-swap is what keeps that sound.                                 *)
(*                                                                         *)
(* Controls: nocas (a writer adds one to the sequence without checking it *)
(* is even) lets two writers overlap; norecheck (no second sequence load) *)
(* accepts a pair read across a store. Both break ViewOk.                 *)
(* Not modelled: the sequence wrapping after 2^31 stores.                 *)
(***************************************************************************)
EXTENDS Integers

CONSTANTS
    \* @type: Int;
    MAXV,        \* values stored, in all (finite state)
    \* @type: Bool;
    CAS_CHECK,   \* a writer takes the sequence only from even, by CAS
    \* @type: Bool;
    RECHECK      \* the reader compares the sequence again after its loads

Writers == {1, 2}

VARIABLES
    \* @type: Int;
    seq,
    \* @type: Int;
    lo,
    \* @type: Int;
    hi,
    \* @type: Int;
    next,        \* the next value a store writes (ghost)
    \* @type: Int;
    last,        \* the latest value whose store finished (ghost)
    \* @type: Int -> Str;
    wpc,
    \* @type: Int -> Int;
    wval,
    \* @type: Str;
    rpc,
    \* @type: Int;
    rs,
    \* @type: Int;
    rlo,
    \* @type: Int;
    rhi,
    \* @type: Int;
    rfloor       \* `last` when the read began

vars == <<seq, lo, hi, next, last, wpc, wval, rpc, rs, rlo, rhi, rfloor>>
wvars == <<wpc, wval>>
rvars == <<rpc, rs, rlo, rhi, rfloor>>

Init ==
    /\ seq = 0 /\ lo = 0 /\ hi = 0 /\ next = 1 /\ last = 0
    /\ wpc = [w \in Writers |-> "idle"] /\ wval = [w \in Writers |-> 0]
    /\ rpc = "idle" /\ rs = 0 /\ rlo = 0 /\ rhi = 0 /\ rfloor = 0

\* The writer takes the sequence: even to odd by CAS, or, in nocas, one more
\* whatever it held. It picks the value it stores now.
Acquire(w) ==
    /\ wpc[w] = "idle"
    /\ next <= MAXV
    /\ (CAS_CHECK => seq % 2 = 0)
    /\ seq' = seq + 1
    /\ wval' = [wval EXCEPT ![w] = next]
    /\ next' = next + 1
    /\ wpc' = [wpc EXCEPT ![w] = "lo"]
    /\ UNCHANGED <<lo, hi, last, rvars>>

StoreLo(w) ==
    /\ wpc[w] = "lo"
    /\ lo' = wval[w]
    /\ wpc' = [wpc EXCEPT ![w] = "hi"]
    /\ UNCHANGED <<seq, hi, next, last, wval, rvars>>

StoreHi(w) ==
    /\ wpc[w] = "hi"
    /\ hi' = wval[w]
    /\ wpc' = [wpc EXCEPT ![w] = "release"]
    /\ UNCHANGED <<seq, lo, next, last, wval, rvars>>

\* The release: the next even value, and the store has finished. In nocas
\* the held value is gone, so it adds one, as the broken writer would.
Release(w) ==
    /\ wpc[w] = "release"
    /\ seq' = seq + 1
    /\ last' = IF wval[w] > last THEN wval[w] ELSE last
    /\ wpc' = [wpc EXCEPT ![w] = "idle"]
    /\ UNCHANGED <<lo, hi, next, wval, rvars>>

LoadSeq ==
    /\ rpc \in {"idle", "retry"}
    /\ rfloor' = IF rpc = "idle" THEN last ELSE rfloor
    /\ IF seq % 2 = 0
          THEN /\ rs' = seq /\ rpc' = "lo"
          ELSE /\ rpc' = "retry" /\ UNCHANGED rs
    /\ UNCHANGED <<seq, lo, hi, next, last, wvars, rlo, rhi>>

LoadLo ==
    /\ rpc = "lo"
    /\ rlo' = lo
    /\ rpc' = "hi"
    /\ UNCHANGED <<seq, lo, hi, next, last, wvars, rs, rhi, rfloor>>

LoadHi ==
    /\ rpc = "hi"
    /\ rhi' = hi
    /\ rpc' = "check"
    /\ UNCHANGED <<seq, lo, hi, next, last, wvars, rs, rlo, rfloor>>

Check ==
    /\ rpc = "check"
    /\ rpc' = IF RECHECK /\ seq # rs THEN "retry" ELSE "done"
    /\ UNCHANGED <<seq, lo, hi, next, last, wvars, rs, rlo, rhi, rfloor>>

Again ==
    /\ rpc = "done"
    /\ rpc' = "idle"
    /\ UNCHANGED <<seq, lo, hi, next, last, wvars, rs, rlo, rhi, rfloor>>

Next ==
    \/ \E w \in Writers : Acquire(w) \/ StoreLo(w) \/ StoreHi(w) \/ Release(w)
    \/ LoadSeq \/ LoadLo \/ LoadHi \/ Check \/ Again

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------

TypeOK ==
    /\ seq \in Nat /\ lo \in 0 .. MAXV /\ hi \in 0 .. MAXV
    /\ next \in 1 .. MAXV + 1 /\ last \in 0 .. MAXV
    /\ rpc \in {"idle", "retry", "lo", "hi", "check", "done"}

\* A view, judged once it is taken: not torn, and not older than the
\* latest store that had finished when the read began.
ViewOk ==
    rpc = "done" => (rlo = rhi /\ rlo >= rfloor)

Safety == TypeOK /\ ViewOk

----------------------------------------------------------------------------
(* Apalache's constant initialisers, one per runner row. *)

CInitBase(cas, recheck) == MAXV = 3 /\ CAS_CHECK = cas /\ RECHECK = recheck

CInitFixed == CInitBase(TRUE, TRUE)
CInitNoCas == CInitBase(FALSE, TRUE)
CInitNoRecheck == CInitBase(TRUE, FALSE)

=============================================================================
