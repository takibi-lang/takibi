(* Fixed DMA record declarations. A marked record has one compiler-known
   allocation and its fields may only be accessed through ownership-aware
   operations. The registry is populated by the parser and reset per parse. *)

let pending : (string, unit) Hashtbl.t = Hashtbl.create 8
let records : (string, (string * Ast.type_expr) list) Hashtbl.t =
  Hashtbl.create 8
let allocations : (string, string) Hashtbl.t = Hashtbl.create 8
(* GitHub issue #716: record -> the file that declares it. That file is the
   record's mint file: only there may device ownership return to the CPU. *)
let decl_files : (string, string) Hashtbl.t = Hashtbl.create 8

(* GitHub issue #717: record -> its transfer direction, fixed by the first
   begin/finish the type checker sees. A receive finish invalidates the
   cache range and a transmit finish does not, so mixing them on one
   record could hand the CPU stale lines. *)
type direction = Receive | Transmit
let directions : (string, direction * Ast.loc) Hashtbl.t = Hashtbl.create 8
let reset () =
  Hashtbl.reset pending;
  Hashtbl.reset records;
  Hashtbl.reset allocations;
  Hashtbl.reset decl_files;
  Hashtbl.reset directions

let mark name = Hashtbl.replace pending name ()

let finish name fields =
  if Hashtbl.mem pending name then begin
    Hashtbl.replace records name fields;
    Hashtbl.remove pending name
  end

let is_fixed name = Hashtbl.mem records name
let fields_of name = Hashtbl.find_opt records name
let register_allocation record global =
  Hashtbl.replace allocations record global
let allocation_of record = Hashtbl.find_opt allocations record
let register_decl_file record file = Hashtbl.replace decl_files record file
let decl_file_of record = Hashtbl.find_opt decl_files record

let cpu_token record = record ^ "Cpu"
let device_token record = record ^ "Device"
let authority_variant record = record ^ "Authority"
let slot_type record = record ^ "Slot"
let slot_global record = "dma_owner_" ^ record
let span_type = "DmaDeviceSpan"
(* A declaring file no source path can name, so the span's private fields
   are unreachable from every program file. *)
let span_loc = Ast.compiler_loc "dma_fixed"

let record_of_token name =
  Hashtbl.fold (fun record _ found ->
    if name = cpu_token record || name = device_token record
    then Some record else found) records None

let record_of_slot_type name =
  Hashtbl.fold (fun record _ found ->
    if name = slot_type record then Some record else found) records None

let record_of_slot_global name =
  Hashtbl.fold (fun record _ found ->
    if name = slot_global record then Some record else found) records None

let is_initial_authority_variant name =
  Hashtbl.fold (fun record _ found ->
    found || name = authority_variant record) records false

let rec type_contains_slot record = function
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) ->
      name = slot_type record
  | Ast.TypeArray (ty, _) | Ast.TypeArraySym (ty, _)
  | Ast.TypeIo ty | Ast.TypeSingleton (ty, _)
  | Ast.TypeRefined (_, _, ty, _) | Ast.TypeMultiple (_, ty) ->
      type_contains_slot record ty
  | (Ast.TypePtr _ | Ast.TypeAlignedPtr _ | Ast.TypeRef _ | Ast.TypeRefMut _
    | Ast.TypeFn _ | Ast.TypeSlice _ | Ast.TypeSliceSym _ | Ast.TypeVariant _
    | Ast.TypeGenericInst _ | Ast.TypeExists _ | Ast.TypeBorrow _
    | Ast.TypeBorrowMut _ | Ast.TypeSink _ | Ast.TypeTuple _)
      [@catch_all "asked about a global: no slot by value; type_mentions_token \
                   refuses a slot inside any of these"] -> false
  | Ast.TypeBool | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64 | Ast.TypeU16Be
  | Ast.TypeU32Be | Ast.TypeSrcLoc | Ast.TypeIsize | Ast.TypeUsize
  | Ast.TypeVoid | Ast.TypeKind | Ast.TypeIntLit _ | Ast.TypeView _ -> false

(* Every type is named: a reference to a token was once let through by a
   catch-all arm (GitHub issue #2568). *)
let rec type_mentions_token ty =
  let names_token name =
    Option.is_some (record_of_token name)
    || is_initial_authority_variant name
    || Option.is_some (record_of_slot_type name) in
  match ty with
  | Ast.TypeNamed name | Ast.TypeIndexed (name, _) | Ast.TypeView (name, _) ->
      names_token name
  | Ast.TypeVariant (name, _, tys) | Ast.TypeGenericInst (name, tys) ->
      names_token name || List.exists type_mentions_token tys
  | Ast.TypeRef ty | Ast.TypeRefMut ty
  | Ast.TypePtr ty | Ast.TypeAlignedPtr (_, ty) | Ast.TypeIo ty
  | Ast.TypeArray (ty, _) | Ast.TypeSlice (ty, _, _)
  | Ast.TypeBorrow ty | Ast.TypeBorrowMut ty | Ast.TypeSink ty
  | Ast.TypeSingleton (ty, _) | Ast.TypeRefined (_, _, ty, _)
  | Ast.TypeMultiple (_, ty) | Ast.TypeExists (_, _, ty)
  | Ast.TypeArraySym (ty, _) | Ast.TypeSliceSym (ty, _) ->
      type_mentions_token ty
  | Ast.TypeTuple tys -> List.exists type_mentions_token tys
  | Ast.TypeFn (args, ret, _) ->
      List.exists type_mentions_token args || type_mentions_token ret
  | Ast.TypeBool | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64 | Ast.TypeU16Be
  | Ast.TypeU32Be | Ast.TypeSrcLoc | Ast.TypeIsize | Ast.TypeUsize
  | Ast.TypeVoid | Ast.TypeKind | Ast.TypeIntLit _ -> false
