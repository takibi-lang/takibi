(* What a type promises beyond its bytes (GitHub issues #772, #794, #906,
   #1719, #2234, #2237, #2243).

   Memory can change its type without a value of the new type being stored:
   a raw pointer cast, a header overlay, a byte view, zero_fill, a global
   without an initializer, a pool slot, a region of bytes read as elements.
   Each of these places used to carry its own list of the types it had to
   refuse, and every list ended in a wildcard, so a type that a list forgot
   was accepted in silence. [of_type] is the one list. It names every type
   constructor, and the warnings below are errors, so a new constructor or a
   new field of the answer has to be decided here.

   A private field is a claim too (GitHub issues #2986, #2987): only its
   declaring file writes it, so no bytes may be put there from another file
   without `unsafe`. That part of the answer depends on where the question is
   asked, which [names.writes_only] tells. *)
[@@@ocaml.warnerror "+4+9"]

type t = {
  bytes : string option;
    (* Some why: not every byte pattern is a value of the type. *)
  zero : string option;
    (* Some why: the all-zero pattern is not a value of the type. *)
  owned : string option;
    (* Some why: the type is or holds a permission. A global may start with
       a zeroed one in the file that declares the type (#735, which has its
       own check); no other write of zeros may make one. *)
  publish : string option;
    (* Some name: the storage holds a `struct publish` record, whose
       publication field only a write token may store (#554). Any bytes are
       a record; the claim is about who writes them. *)
}

let none = { bytes = None; zero = None; owned = None; publish = None }

(* The declarations a named type stands for. *)
type names = {
  fields : string -> (string * Ast.type_expr) list option;
  enum : string -> (bool * Exact_int.integer list) option;
    (* Whether the enum is non-exhaustive, and the values of its cases. *)
  variant : string -> Ast.type_expr list ->
            (string * Ast.type_expr option) list option;
  handle : string -> bool;   (* an affine or linear opaque type *)
  owner : string -> bool;    (* an affine or linear struct *)
  is_publish : string -> bool;
  writes_only : string -> string option;
    (* Some file: the struct has a private field, and the operation that
       asks is not in the file (or module) that declares it. *)
}

let first a b = match a with Some _ -> a | None -> b

let join a b =
  { bytes = first a.bytes b.bytes;
    zero = first a.zero b.zero;
    owned = first a.owned b.owned;
    publish = first a.publish b.publish }

let claim ?zero what = { none with bytes = Some what; zero }

let permission what = { none with bytes = Some what; owned = Some what }

let in_field struct_name field { bytes; zero; owned; publish } =
  let at why = Printf.sprintf "field '%s.%s': %s" struct_name field why in
  { bytes = Option.map at bytes; zero = Option.map at zero;
    owned = Option.map at owned; publish }

(* [zero_variant]: whether a zeroed variant counts as its first case, as a
   global without an initializer does. zero_fill asks with false: it has
   refused every variant since #794, and [zero] then says so. *)
let of_type ?(zero_variant = true) (names : names) (ty : Ast.type_expr) : t =
  let rec go seen (ty : Ast.type_expr) =
    match ty with
    | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeIsize
    | TypeU8 | TypeU16 | TypeU32 | TypeU64 | TypeUsize
    | TypeU16Be | TypeU32Be | TypeVoid -> none
    | TypeBool -> claim "a bool field"
    | TypeSrcLoc -> claim "a SrcLoc field"
    | TypeRefined (lo, hi, _, _) [@catch_all "the bounds decide; every base is an integer"] ->
        let zero =
          if lo <= 0 && 0 < hi then None
          else Some (Printf.sprintf "a refined integer {%d..<%d} excludes 0" lo hi) in
        claim ?zero "a refined integer field"
    | TypeMultiple _ [@catch_all "every base is an integer"] -> claim "a multiple(N) integer field"
    | TypeSingleton (base, StaticInt 0) ->
        claim ?zero:(go seen base).zero "a singleton integer field"
    | TypeSingleton (_, _) [@catch_all "a known value other than 0, whatever its type"] ->
        claim ~zero:"a singleton integer other than 0" "a singleton integer field"
    (* An opaque handle is a permission. Any other raw pointer is raw data:
       what it points at is trusted where it is dereferenced. *)
    | TypePtr pointee | TypeAlignedPtr (_, pointee) ->
        (match pointee with
         | TypeNamed name when names.handle name ->
             permission "an affine or linear handle"
         | _ [@catch_all "raw data, whatever it points at"] -> none) [@warning "-4"]
    | (TypeRef _ | TypeRefMut _) [@catch_all "the claim is about the pointer"] ->
        claim ~zero:"a reference (zero is null)" "a reference field"
    | TypeFn _ [@catch_all "the claim is about the pointer"] ->
        claim ~zero:"a function pointer (zero is null)" "a function pointer field"
    | TypeSlice (_, least, _) [@catch_all "the claim is about the pointer and the length"] ->
        let zero =
          if least = 0 then None
          else Some (Printf.sprintf
            "a slice of at least %d elements excludes the empty slice" least) in
        claim ?zero "a slice field"
    | TypeArray (elem, n) -> if n > 0 then go seen elem else none
    | TypeIo inner | TypeBorrow inner | TypeBorrowMut inner | TypeSink inner ->
        go seen inner
    | TypeTuple parts ->
        List.fold_left (fun acc part -> join acc (go seen part)) none parts
    | TypeExists (_, _, body) [@catch_all "the sort is erased; the body is stored"] -> go seen body
    | TypeView _ -> permission "an erased view"
    | TypeVariant (name, _, args) -> variant seen name args
    | TypeNamed name | TypeIndexed (name, _) -> named seen name
    (* Resolved by Monomorphize before any of these questions is asked. *)
    | (TypeKind | TypeGenericInst _ | TypeIntLit _ | TypeArraySym _ | TypeSliceSym _)
      [@catch_all "refused whole"] ->
        let why = "a type that is not resolved here" in
        claim ~zero:why why
  (* Zero is the tag of the first case. *)
  and variant seen name args =
    let what = Printf.sprintf "variant '%s'" name in
    if List.mem name seen then claim what else
    match names.variant name args with
    | None -> claim ~zero:what what
    | Some cases ->
        let payloads = List.map (fun (_, payload) ->
          Option.fold ~none ~some:(go (name :: seen)) payload) cases in
        { bytes = Some what;
          zero = (match payloads with
            | case :: _ when zero_variant -> case.zero
            | _ -> Some what);
          owned = (match payloads with case :: _ -> case.owned | [] -> None);
          publish = List.find_map (fun case -> case.publish) payloads }
  and named seen name =
    if List.mem name seen then none else
    match names.enum name with
    | Some (true, _) -> none
    | Some (false, values) ->
        let zero = if List.mem Exact_int.zero values then None
          else Some (Printf.sprintf "exhaustive enum '%s' has no 0 case" name) in
        claim ?zero (Printf.sprintf "exhaustive enum '%s'" name)
    | None ->
    match names.variant name [] with
    | Some _ -> variant seen name []
    | None ->
        let fields = Option.value ~default:[] (names.fields name) in
        let inner = List.fold_left (fun acc (field, ty) ->
          join acc (in_field name field (go (name :: seen) ty))) none fields in
        let inner = match names.writes_only name with
          | None -> inner
          | Some file ->
              join inner (claim (Printf.sprintf
                "struct '%s' has private fields, which only '%s' writes"
                name file)) in
        let inner = if names.is_publish name
          then { inner with publish = Some name } else inner in
        if names.owner name then
          join inner (permission (Printf.sprintf "affine or linear struct '%s'" name))
        else inner in
  go [] ty

(* Why storing zero bytes into existing storage of the type is wrong. *)
let zero_store claim = first claim.zero claim.owned
