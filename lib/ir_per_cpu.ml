(* GitHub issue #2182: rules P1 and P2 of docs/MEMORY_MODEL.md, section 6.

   A plain field of a per-CPU element is read and written by value. Only a
   cell is borrowed, and only with `&`: an interrupt handler, or a second
   `preempt_off` inside the first, has the same element, so a borrow of plain
   data could not be exclusive. That the borrow of a cell ends with the block
   that supplied the CPU is Ir_borrow's rule for every authority.

   A plain field with `guarded_by(F)`, F a cell beside it, asks for the linear
   guard of F at each access. So a struct of cells and such fields is lent as
   a cell is, and what `guarded_ref` gives is not looked at here (P3). *)

open Ir

let rec is_cell structs t = match Ir_lower.shape t with
  | TypeNamed name when name = Atomic_spec.cell_type -> true
  | TypeNamed name ->
      (match Hashtbl.find_opt structs name with
       | Some (_ :: _ as fields) ->
           let kept (field, _) = match Guarded_registry.lock_of name field with
             | Some (Own_field _) -> true | Some (Global _) | None -> false in
           List.for_all (fun (field, t) -> kept (field, t) || is_cell structs t) fields
       | _ -> false)
  | TypeArray (t, _) -> is_cell structs t
  | _ -> false

(* The store and the field path, for a place in this CPU's element. *)
let element (place : place) = match place.root with
  | Global store when not (under_guard place)
      && List.exists (function Under (Cpu _) -> true | _ -> false) place.path ->
      Some (store ^ "[cpu]" ^ String.concat "" (List.filter_map (function
        | Field { field; _ } -> Some ("." ^ field) | _ -> None) place.path))
  | _ -> None

let errors (program : program) =
  let structs = Hashtbl.create 256 in
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace structs name fields
    | _ -> ()) program.declarations;
  let check (i : instr) kind (place : place) = match element place with
    | None -> None
    | Some _ when kind <> Exclusive && is_cell structs place.place_ty -> None
    | Some name when is_cell structs place.place_ty ->
        Some (i.loc, Printf.sprintf
          "the per-CPU cell '%s' is borrowed with `&` only: other code of this CPU \
           uses it too, so no borrow of it is exclusive" name)
    | Some name ->
        Some (i.loc, Printf.sprintf
          "the plain per-CPU field '%s' is read and written by value and cannot be \
           borrowed: an interrupt handler or a nested preempt_off has the same \
           element. Borrow a cell, or declare the field `guarded_by` a cell beside \
           it and use it through the guard" name) in
  List.concat_map (fun (f : func) -> List.concat_map (fun b ->
    List.filter_map (fun i -> match i.op with
      | Borrow (kind, _, place) | Subslice { kind; base = place; _ } -> check i kind place
      | _ -> None) b.instrs) f.blocks) program.functions
