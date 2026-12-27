(* GitHub issue #2133: the types type inference computed for each expression,
   kept for the common IR (docs/COMMON_IR.md, lib/ir_lower.ml).

   Type_inf infers these anyway and drops them; without this table the
   lowering would need a second inference that could disagree with it. The
   key is the physical expression node, as in Local_bindings: the nodes the
   checker rebuilds (a `let` with a struct literal, a let-match) keep their
   children. An expression that is inferred more than once keeps the last
   answer, the one the checker went on with.

   Recording is off unless a consumer asks for it, so an ordinary compile
   pays one test per expression. *)

module Table = Local_bindings.Expr_table

(* A field that `base.f` resolved to: the struct that declares it (after a
   write token or an IoHandle was looked through) and its declared type,
   before an array decays and before `io` is dropped. *)
type field = { owner : string; field_ty : Types.ty }

let enabled = ref false

let actual : Types.ty Table.t = Table.create 16
let expected : Types.ty Table.t = Table.create 16

(* The declared type of an index or slice base, before an array decays. *)
let place : Types.ty Table.t = Table.create 16

(* Keyed by the base expression: one base is under one field access. *)
let field : field Table.t = Table.create 16

(* The type a match arm binds, by the match's location and the arm index,
   as in Local_bindings.id_for_arm. *)
let arm : (Ast.loc * int, Types.ty) Hashtbl.t = Hashtbl.create 16

(* The subslices whose bounds the checker proved from their ranges. *)
let proven_subslices : unit Table.t = Table.create 16

(* Which arguments a call's result borrows from, by parameter position. *)
type sources =
  | No_borrow       (* the result holds no pointer, reference or slice *)
  | From of { authorities : int list;  (* named by the `@` of the return type *)
              data : int list }        (* a `borrows` clause, or inferred *)
  | Unknown         (* an extern: its body is not seen *)

(* By definition key, or by an extern's name. *)
let result_sources : (string, sources) Hashtbl.t = Hashtbl.create 16

(* By definition key: what the signature itself says of the result. Unknown:
   it says nothing, and [result_sources] has what the checker inferred. *)
let written_sources : (string, sources) Hashtbl.t = Hashtbl.create 16

(* The guard types whose acquire masked interrupts (irq_masking_guard). *)
let irq_guards : (string, unit) Hashtbl.t = Hashtbl.create 16

(* GitHub issue #2737: what the #809 walk (lib/ir_bare_mask.ml) says of the
   interrupt mask at each call, for --facts irqmask.tsv. By the place of the
   call: the bits [irq_masked_here] (the function masked them itself) and
   [irq_masked_from_entry] (they are masked if the function is entered so).
   [irq_walked]: the definition places of the functions judged so; in any
   other function no call changes the mask, so every call of it is reached as
   it was entered. Filled by [Ir_bare_mask.record_states]. *)
let irq_masked_here = 1
let irq_masked_from_entry = 2
let irq_states : (Ast.loc, int) Hashtbl.t = Hashtbl.create 16
let irq_walked : (Ast.loc, unit) Hashtbl.t = Hashtbl.create 16
(* By definition place: the function, entered open, may return masked. *)
let irq_returns_masked : (Ast.loc, unit) Hashtbl.t = Hashtbl.create 16

let note_irq_state loc bit =
  let known = Option.value (Hashtbl.find_opt irq_states loc) ~default:0 in
  if known lor bit <> known then Hashtbl.replace irq_states loc (known lor bit)

(* The rest is for the rules about guards (lib/ir_guards.ml). The lock class
   of each guard type; the structs that are in one of the two tables only
   because they store a guard; and the functions that a scoped callback
   parameter can stand for, by "FUNCTION#scoped:PARAMETER". *)
let lock_guards : (string, Effect_rules.lock_annotation) Hashtbl.t = Hashtbl.create 16
let guard_holders : (string, unit) Hashtbl.t = Hashtbl.create 16
let scoped_targets : (string, string list) Hashtbl.t = Hashtbl.create 4

(* How the call at a place may block, as the effect closure of the checker
   answers it, or None. The name is the callee's as the source has it. *)
let blocking_path : (Ast.loc -> string -> string option) ref = ref (fun _ _ -> None)

(* For the calls that need IRQs unmasked (lib/ir_bare_mask.ml): by the
   position of a call, what it needs, as a message says it, written when a
   message is made; where a function
   is used as a value, with its definition key; and the definition keys of
   the functions whose result is linear. *)
let unmasked_demands : (string, string Lazy.t) Hashtbl.t = Hashtbl.create 16
let function_values : (Ast.loc * string) list ref = ref []
let linear_results : (string, unit) Hashtbl.t = Hashtbl.create 16

let reset () =
  Hashtbl.reset lock_guards;
  Hashtbl.reset guard_holders;
  Hashtbl.reset scoped_targets;
  blocking_path := (fun _ _ -> None);
  Hashtbl.reset unmasked_demands;
  function_values := [];
  Hashtbl.reset linear_results;
  Table.reset actual;
  Table.reset expected;
  Table.reset place;
  Table.reset field;
  Hashtbl.reset arm;
  Table.reset proven_subslices;
  Hashtbl.reset result_sources;
  Hashtbl.reset written_sources;
  Hashtbl.reset irq_guards;
  Hashtbl.reset irq_states;
  Hashtbl.reset irq_walked;
  Hashtbl.reset irq_returns_masked

let record table e ty = if !enabled then Table.replace table e ty

let record_field base owner field_ty =
  if !enabled then Table.replace field base { owner; field_ty }

let record_arm loc index ty =
  if !enabled then Hashtbl.replace arm (loc, index) ty

let record_proven_subslice e =
  if !enabled then Table.replace proven_subslices e ()

(* Every visit decides again, so an answer from a narrower scope is not kept. *)
let forget_proven_subslice e =
  if !enabled then Table.remove proven_subslices e
