(* GitHub issue #2137: a read through a raw pointer needs `unsafe`. The common
   IR says which places are read, so an address (`&p.f`), an array used as a
   pointer and the target of a store are no reads here, in any spelling.
   lib/type_inf.ml has the same rule for a write (#2158) and for the source of
   publish_copy.

   A register behind a raw pointer is asked too: reading one can change the
   device, and a wrong address reads another one.

   Not asked here:
   - a register behind an IoHandle, whose window is the evidence
   - a place under a guard, `guarded_ref(g, p.f)`: the guard is the evidence
   - the operations of an AtomicWord, which are no loads *)

open Ir

let raw_pointer ty = match Ir_lower.shape ty with
  | (TypePtr _ | TypeAlignedPtr _) [@catch_all "the target does not matter"] -> true
  | _ [@catch_all "no raw pointer"] -> false

(* `&T` is for structs. *)
let advice (place : place) pointer_ty =
  let indexed = match List.find_opt (function
      | View_as _ -> false
      | _ [@catch_all "a view is no step"] -> true) place.path with
    | Some (Index _) -> true
    | Some _ [@catch_all "a field, not an element"] | None -> false in
  match Option.bind (Ir_lower.pointee pointer_ty) Ir_lower.struct_name with
  | _ when indexed -> "take a slice (`[]const T`), whose length is checked"
  | Some name -> Printf.sprintf "take a `&%s`" name
  | None -> "take the value, or a slice (`[]const T`) of it"

let message defs locals place pointer_ty =
  let text = Ir_places.place_text defs locals in
  let pointer = text { place with path = [] } in
  let known = not (Text_search.contains pointer "...") in
  let read = if place.path = [] then "*" ^ pointer else text place in
  let name = if known then Printf.sprintf " '%s'" pointer else "" in
  if Option.fold ~none:false ~some:Ir_lower.is_io (Ir_lower.pointee pointer_ty) then
    Printf.sprintf
      "reading the register%s through the raw pointer%s of type %s needs \
       `unsafe`: nothing shows that it is the address of that register. \
       Instead, go through an IoHandle, or write `unsafe { %s }` and say why \
       the address is right (GitHub issue #2137)"
      (if known then Printf.sprintf " '%s'" read else "") name
      (type_text pointer_ty) (if known then read else "...")
  else Printf.sprintf
    "reading%s through the raw pointer%s of type %s needs `unsafe`: nothing \
     shows that it leads to live, initialized storage. Instead, %s, or write \
     `unsafe { %s }` and say why the pointer is valid (GitHub issue #2137)"
    (if known then Printf.sprintf " '%s'" read else "") name
    (type_text pointer_ty) (advice place pointer_ty) (if known then read else "...")

(* The address of the registers in an IoHandle, which only the compiler reads. *)
let of_handle place = match List.rev place.path with
  | Field { owner; field = "address" } :: _ ->
      String.starts_with ~prefix:Type_inf.io_handle_prefix owner
  | _ [@catch_all "another place"] -> false

let function_errors (f : func) =
  let instrs g = List.iter (fun b -> List.iter g b.instrs) f.blocks in
  let candidates = ref [] in
  instrs (fun i -> match i.op with
    | Load ({ root = Pointee pointer; _ } as place, _, _)
    | Discriminant ({ root = Pointee pointer; _ } as place)
      when i.scope = None && not (under_guard place) ->
        candidates := (i.loc, place, pointer) :: !candidates
    | _ [@catch_all "only a load and a discriminant read a place"] -> ());
  if !candidates = [] then [] else begin
    let defs = Hashtbl.create 64 and locals = Hashtbl.create 16 in
    let wanted = Hashtbl.create 16 in
    List.iter (function
      | _, _, Value id -> Hashtbl.replace wanted id ()
      | _, _, Const _ -> ()) !candidates;
    let types = Hashtbl.create 16 and registers = Hashtbl.create 16 in
    instrs (fun i -> match i.op with
      | Load (place, _, _) when of_handle place -> Hashtbl.replace registers i.id ()
      | _ [@catch_all "any other instruction"] -> ());
    instrs (fun i -> if Hashtbl.mem wanted i.id then match i.op with
      | Convert { operand = Value address; explicit = false; _ }
        when Hashtbl.mem registers address -> ()
      | _ [@catch_all "any other pointer"] ->
          Option.iter (Hashtbl.replace types i.id) i.ty);
    let raw = List.filter_map (fun (loc, place, pointer) ->
      let ty = match pointer with
        | Const (_, ty) -> Some ty
        | Value id -> Hashtbl.find_opt types id in
      match ty with
      | Some ty when raw_pointer ty -> Some (loc, place, ty)
      | _ -> None) !candidates in
    if raw <> [] then begin
      instrs (fun i -> Hashtbl.replace defs i.id i);
      List.iter (fun (l : local) -> Hashtbl.replace locals l.local_id l) f.locals
    end;
    List.map (fun (loc, place, ty) ->
      (Ast.source_loc loc, message defs locals place ty)) raw
  end

let errors (program : program) = List.concat_map function_errors program.functions
