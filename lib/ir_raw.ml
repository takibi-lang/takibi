(* What a raw pointer made from a place borrows (GitHub issue #2414): `&x` used
   as a `*T`, or an array used as a pointer. The borrow list (Ir_borrow) and
   the interpreter (Ir_interp) both ask here, so that they agree. *)

open Ir
module Ints = Set.Make (Int)

(* What an atomic operation may change through a shared borrow (B2): the word
   itself, or a struct of nothing else. [fields] gives the types of a struct. *)
let rec is_cell ~fields t = match Ir_lower.shape t with
  | TypeNamed name when name = Atomic_spec.cell_type -> true
  | TypeNamed name -> (match fields name with
      | Some (_ :: _ as types) -> List.for_all (is_cell ~fields) types
      | _ -> false)
  | _ -> false

(* Plain data with its own lock or atomic word beside it. Other CPUs use the
   word while this one holds a pointer to the whole. The word of a region pool
   is a plain number that only generated code uses. *)
let rec has_cell ~fields t = is_cell ~fields t || match Ir_lower.shape t with
  | TypeNamed name ->
      String.starts_with ~prefix:"RegionPool__" name
      || List.exists (has_cell ~fields) (Option.value (fields name) ~default:[])
  | TypeArray (t, _) -> has_cell ~fields t
  | _ -> false

(* The pointer may write, so it lends the place exclusively, except:
   - a cell is lent shared (B2)
   - a pointer to a place behind a raw pointer acts for what that one acts for
   - plain data beside its own word is not followed, because no rule says yet
     which borrow it is (an open question of #2135)
   A caller that reached the place through a shared borrow makes it shared. *)
let lends ~fields ~type_of (place : place) =
  let behind_raw = match place.root with
    | Pointee o -> (match Ir_lower.shape (type_of o) with
        | TypePtr _ | TypeAlignedPtr _ -> true | _ -> false)
    | Local _ | Global _ -> false in
  if is_cell ~fields place.place_ty then Shared
  else if behind_raw || has_cell ~fields place.place_ty then Raw
  else Exclusive

(* The borrows a region claim takes its storage with. It gets the address
   twice from one name, and takes the storage away for good. *)
let claimed (f : func) =
  let defs = Hashtbl.create 16 in
  let each g = List.iter (fun b -> List.iter g b.instrs) f.blocks in
  each (fun i -> match i.op with
    | Convert { operand = Value id; _ } -> Hashtbl.replace defs i.id id | _ -> ());
  let rec source id = match Hashtbl.find_opt defs id with
    | Some id -> source id | None -> id in
  let found = ref Ints.empty in
  each (fun i -> match i.op with
    | Pool { spec = { action = Claim; _ }; arguments; _ } ->
        List.iter (function
          | Value id -> found := Ints.add (source id) !found | Const _ -> ()) arguments
    | _ -> ());
  !found
