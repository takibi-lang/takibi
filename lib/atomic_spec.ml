(* Source-independent contracts for Takibi's closed set of raw atomic
   intrinsics. Type checking, effect inference, and every target lowering use
   this table so an operation cannot acquire a different ordering merely by
   taking another backend branch. *)

type operation = Load | Store | Exchange | Fetch_add | Compare_exchange
  (* GitHub issue #613: compare-and-swap whose failure result is the value
     that same instruction observed, as a must_use `CasResult` (Swapped |
     Observed(v)). A boolean compare-exchange followed by a separate load
     treats two observations as one (the #556 release window). *)
  | Compare_swap
type ordering = Relaxed | Acquire | Release | Acq_rel

type t = {
  name : string;
  operation : operation;
  ordering : ordering;
}

let all = [
  { name = "atomic_load_acquire"; operation = Load; ordering = Acquire };
  { name = "atomic_store_release"; operation = Store; ordering = Release };
  (* GitHub issue #2182: a flag or a note that one CPU's own interrupt shares
     with the code it takes needs no order, only one whole access. *)
  { name = "atomic_load_relaxed"; operation = Load; ordering = Relaxed };
  { name = "atomic_store_relaxed"; operation = Store; ordering = Relaxed };
  { name = "atomic_swap_acquire"; operation = Exchange; ordering = Acquire };
  { name = "atomic_fetch_add_relaxed"; operation = Fetch_add;
    ordering = Relaxed };
  { name = "atomic_compare_exchange_acquire"; operation = Compare_exchange;
    ordering = Acquire };
  (* GitHub issue #672: a count that both publishes and consumes (a pin
     count whose last decrement hands the object to its freer). *)
  { name = "atomic_compare_exchange_acq_rel"; operation = Compare_exchange;
    ordering = Acq_rel };
  { name = "atomic_compare_swap_acquire"; operation = Compare_swap;
    ordering = Acquire };
  { name = "atomic_compare_swap_acq_rel"; operation = Compare_swap;
    ordering = Acq_rel };
]

(* The result type of a Compare_swap. Declared by the compiler (see
   Cas_result) so every program spells the same two cases. *)
let cas_result_type = "CasResult"
let cas_swapped = "Swapped"
let cas_observed = "Observed"


module StringMap = Map.Make (String)

let by_name = List.fold_left (fun specs spec ->
  StringMap.add spec.name spec specs
) StringMap.empty all

(* GitHub issues #17, #2137: the address is a bare number, and the order is an
   argument that the compiler cannot see. The operations of an AtomicWord,
   [cell_ops] below, take a typed cell and are safe. *)
let safety = Builtin_safety.Needs
  "the address is a live, aligned word that is accessed only in this way, and \
   the memory order is the one that the protocol needs"

let find name = StringMap.find_opt name by_name
let is_intrinsic name = Option.is_some (find name)
let names = List.map (fun spec -> spec.name) all

let ordering_name = function
  | Relaxed -> "relaxed"
  | Acquire -> "acquire"
  | Release -> "release"
  | Acq_rel -> "acq_rel"

(* GitHub issue #637 stage 3, step C: the AtomicWord cell operations. Each
   takes a pointer to an `AtomicWord` (one private usize) instead of a bare
   address, so it needs no `unsafe`: the cell is reached only through these,
   and every access to it is atomic. Each maps onto one intrinsic above. *)
let cell_ops = [
  ("atomic_word_load", "atomic_load_acquire");
  ("atomic_word_store", "atomic_store_release");
  ("atomic_word_load_relaxed", "atomic_load_relaxed");
  ("atomic_word_store_relaxed", "atomic_store_relaxed");
  ("atomic_word_swap", "atomic_swap_acquire");
  ("atomic_word_fetch_add", "atomic_fetch_add_relaxed");
  ("atomic_word_compare_exchange", "atomic_compare_exchange_acquire");
  ("atomic_word_compare_swap", "atomic_compare_swap_acquire");
  (* GitHub issue #819: a compare-swap that also publishes (the log ring's
     commit must release, LogRingCommit+unfixed-writer). *)
  ("atomic_word_compare_swap_acq_rel", "atomic_compare_swap_acq_rel");
  (* GitHub issue #638 R2: the owner-word TaskMutex release, which must
     publish the critical section and see a WAITERS bit set meanwhile. *)
  ("atomic_word_compare_exchange_acq_rel", "atomic_compare_exchange_acq_rel");
]
let cell_intrinsic name = List.assoc_opt name cell_ops
let is_cell_op name = Option.is_some (cell_intrinsic name)
let cell_type = "AtomicWord"

(* GitHub issue #1548: the targets with a lowering for every row above:
   AArch64, x86-64 (linux_user), and RV32 with the A extension (amo*.w and
   lr.w/sc.w). Type_inf rejects a call on any other configured target, and
   Llvm_gen again at codegen. *)
let target_supported triple =
  List.exists (fun prefix -> String.starts_with ~prefix triple)
    ["aarch64"; "x86_64"; "riscv32"]

let unsupported_message name triple =
  Printf.sprintf "%s: atomic operations are not implemented for target '%s'"
    name triple
