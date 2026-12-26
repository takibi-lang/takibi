(* GitHub issue #2137: a read through a raw pointer needs `unsafe`. The common
   IR says which places are read, so an address (`&p.f`), an array used as a
   pointer and the target of a store are no reads here, in any spelling.
   lib/type_inf.ml has the same rule for a write (#2158) and for the source of
   publish_copy.

   Not asked here:
   - a register (`*io T`, an `io` field, an `io struct`): its reads are
     volatile and its pointer is made in `unsafe` only
   - a place under a guard, `guarded_ref(g, p.f)`: the guard is the evidence
   - the operations of an AtomicWord, which are no loads *)

open Ir

let raw_pointer ty = match Ir_lower.shape ty with
  | TypePtr t | TypeAlignedPtr (_, t) -> not (Ir_lower.is_io t)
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
  Printf.sprintf
    "reading%s through the raw pointer%s of type %s needs `unsafe`: nothing \
     shows that it leads to live, initialized storage. Instead, %s, or write \
     `unsafe { %s }` and say why the pointer is valid (GitHub issue #2137)"
    (if known then Printf.sprintf " '%s'" read else "") name
    (type_text pointer_ty) (advice place pointer_ty) (if known then read else "...")

let function_errors (f : func) =
  let instrs g = List.iter (fun b -> List.iter g b.instrs) f.blocks in
  let candidates = ref [] in
  instrs (fun i -> match i.op with
    | Load ({ root = Pointee pointer; _ } as place, Plain, _)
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
    let types = Hashtbl.create 16 in
    instrs (fun i -> if Hashtbl.mem wanted i.id then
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
