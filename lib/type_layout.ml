open Ast

type struct_info = {
  fields: (string * Ast.type_expr) list;
  is_packed: bool;
  align_opt: int option;
}

let structs : (string, struct_info) Hashtbl.t = Hashtbl.create 16
let enums   : (string, Ast.type_expr) Hashtbl.t = Hashtbl.create 8
let views   : (string, unit) Hashtbl.t = Hashtbl.create 8
let variants :
    (string, (string * Ast.type_expr option) list) Hashtbl.t =
  Hashtbl.create 8
let in_progress : (string, unit) Hashtbl.t = Hashtbl.create 16

let reset () =
  Types.parser_sizeof_folds := [];
  Hashtbl.reset structs;
  Hashtbl.reset enums;
  Hashtbl.reset views;
  Hashtbl.reset variants;
  Hashtbl.reset in_progress

let register_enum name underlying =
  Hashtbl.replace enums name underlying

let register_view name =
  Hashtbl.replace views name ()

let register_variant name cases =
  Hashtbl.replace variants name cases

let begin_struct name =
  Hashtbl.replace in_progress name ()

let finish_struct name fields is_packed align_opt =
  Hashtbl.replace structs name { fields; is_packed; align_opt };
  Hashtbl.remove in_progress name

let fail pos msg = raise (Types.TypeError (pos, msg))

let target_data () = !Llvm_gen.target_data

let ptr_size_align () =
  match target_data () with
  | Some dl ->
      let sz = Llvm_target.DataLayout.pointer_size dl in
      (sz, sz)
  | None -> (8, 8)

let primitive_size_align ty =
  match ty with
  | TypeBool ->
      (match target_data () with
       | Some dl ->
           let llty = Llvm.i1_type Llvm_gen.context in
           (Int64.to_int (Llvm_target.DataLayout.abi_size llty dl),
            Llvm_target.DataLayout.abi_align llty dl)
       | None -> (1, 1))
  | TypeI8 | TypeU8 -> (1, 1)
  | TypeI16 | TypeU16 | TypeU16Be -> (2, 2)
  | TypeI32 | TypeU32 | TypeU32Be | TypeSrcLoc -> (4, 4)
  | TypeI64 | TypeU64 -> (8, 8)
  | TypeIsize | TypeUsize -> ptr_size_align ()
  | _ -> failwith "primitive_size_align: not a primitive integer"

let align_up n a =
  if a <= 1 then n else ((n + a - 1) / a) * a

(* Payloads as they are stored: an existential erases to its body, and an
   erased view has no field (None). *)
let rec stored_payload = function
  | TypeExists (_, _, body) -> stored_payload body
  | TypeView _ -> None
  | (TypeNamed view | TypeIndexed (view, _)) when Hashtbl.mem views view -> None
  | payload -> Some payload

(* The parts of a variant in memory order: the tag, then the payloads. *)
let variant_parts name cases =
  (* Fault control only (GitHub issue #1580): llvm_gen's 64-bit tag. *)
  let tag =
    if !Range_obligation.fault_more_layouts
       && (name = "Skew1580Variant"
           || name = Generic_variant.instance_name "Skew1580Gen" [Ast.TypeU8]
           || name = Generic_variant.instance_name "Place" [Ast.TypeU16])
    then TypeI64 else TypeI32 in
  tag :: List.filter_map (fun (_, payload) -> Option.bind payload stored_payload) cases

let rec size_align_of_type pos seen ty =
  match ty with
  | TypeBool | TypeI8 | TypeI16 | TypeI32 | TypeI64
  | TypeU8 | TypeU16 | TypeU16Be | TypeU32 | TypeU32Be | TypeSrcLoc | TypeU64
  | TypeIsize | TypeUsize -> primitive_size_align ty
  | TypeVoid -> fail pos "sizeof(void) is not allowed"
  | TypeView (name, _) -> fail pos (Printf.sprintf
      "erased view '%s' has no runtime size or alignment" name)
  | TypeExists (_, _, body) -> size_align_of_type pos seen body
  | TypeBorrow t | TypeSink t | TypeSingleton (t, _) ->
      size_align_of_type pos seen t
  | TypeBorrowMut _ -> ptr_size_align ()
  | TypeAlignedPtr _ -> ptr_size_align ()
  | TypePtr _ | TypeFn _ -> ptr_size_align ()
  | TypeRef _ | TypeRefMut _ -> ptr_size_align ()
  | TypeIo t -> size_align_of_type pos seen t
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) ->
      size_align_of_type pos seen base
  | TypeArray (elem, n) ->
      let (esz, ealign) = size_align_of_type pos seen elem in
      (esz * n, ealign)
  | TypeSlice (_, _, _) ->
      let (psz, palign) = ptr_size_align () in
      let (lsz, lalign) = size_align_of_type pos seen TypeUsize in
      let off = align_up 0 palign + psz in
      let off = align_up off lalign + lsz in
      let align = max palign lalign in
      (align_up off align, align)
  | TypeTuple ts ->
      (* Function-local product value (OWNERSHIP_KERNEL.md 5.9): laid out
         like a plain (non-packed) struct's fields, in declaration order,
         matching ltype_of_ast's ordinary LLVM struct_type. sizeof/offsetof
         on a bare tuple TYPE has no real use today (tuples are values,
         not named types), but this keeps size_align_of_type total rather
         than failing on a type that legitimately exists in the language. *)
      let (_, size, align) = aggregate_layout pos seen ts in
      (size, align)
  (* GitHub issue #131: the built-in Place(T) is { i32 tag; T }, the same
     layout its lowered instance gets. A struct holding a place can be a
     generic struct's argument, so its size is asked for during
     monomorphization, before the instance is resolved or lowered. *)
  | TypeGenericInst ("Place", [arg]) | TypeVariant ("Place", _, [arg]) ->
      let (_, size, align) = aggregate_layout pos seen
          (variant_parts (Generic_variant.instance_name "Place" [arg])
             ["Full", Some arg]) in
      (size, align)
  | TypeVariant (name, _, targs) ->
      let instance = Generic_variant.instance_name name targs in
      let name = if Hashtbl.mem variants instance then instance else name in
      (match Hashtbl.find_opt variants name with
       | None -> fail pos (Printf.sprintf "unknown variant '%s' in sizeof" name)
       | Some cases ->
           let (_, size, align) =
             aggregate_layout pos seen (variant_parts name cases) in
           (size, align))
  | TypeNamed name | TypeIndexed (name, _) ->
      (match Hashtbl.find_opt enums name with
       | Some _ when !Range_obligation.fault_layout_shapes
                     && name = "Skew1574Enum" ->
           (* Fault control only (GitHub issue #1574): llvm_gen's mirror. *)
           size_align_of_type pos seen TypeU32
       | Some underlying -> size_align_of_type pos seen underlying
       | None ->
           if Hashtbl.mem variants name then
             size_align_of_type pos seen (TypeVariant (name, [], []))
           else if Hashtbl.mem views name then
             fail pos (Printf.sprintf
               "erased view '%s' has no runtime size or alignment" name)
           else if List.mem name seen || Hashtbl.mem in_progress name then
             fail pos (Printf.sprintf "recursive sizeof(%s) is not supported" name)
           else
             match Hashtbl.find_opt structs name with
             | None -> fail pos (Printf.sprintf "unknown type '%s' in sizeof" name)
             | Some { fields; is_packed; align_opt } ->
                 (* Fault control only (GitHub issue #1574): llvm_gen's
                    mirror of the dropped align(N). *)
                 let align_opt =
                   if !Range_obligation.fault_layout_shapes
                      && name = "Skew1574Aligned" then None else align_opt in
                 let rec walk offset max_align = function
                   | [] ->
                       let struct_align =
                         match align_opt with
                         | Some n -> n
                         | None -> if is_packed then 1 else max_align
                       in
                       (align_up offset struct_align, struct_align)
                   | (_, field_ty) :: rest ->
                       let (fsz, falign) =
                         (* Fault control only (GitHub issue #1564): the
                            mirror of llvm_gen's 32-bit usize fields. *)
                         if !Range_obligation.fault_pointer_width
                            && (name = "Skew1564" || name = "Skew1564Packed")
                            && field_ty = TypeUsize then (4, 4)
                         else match field_ty with
                         | TypeFn _ when !Range_obligation.fault_layout_shapes
                                         && name = "Skew1574Fn" -> (8, 8)
                         (* Fault control only (GitHub issue #1580). *)
                         | TypeSrcLoc when !Range_obligation.fault_more_layouts
                                           && name = "Skew1580Loc" -> (8, 8)
                         | TypeSlice _ when !Range_obligation.fault_more_layouts
                                            && name = "Skew1580Slice" ->
                             let (psz, _) = ptr_size_align () in
                             let off = align_up psz 8 in
                             (off + 8, 8)
                         | _ -> size_align_of_type pos (name :: seen) field_ty in
                       let falign = if is_packed then 1 else falign in
                       let offset = align_up offset falign in
                       walk (offset + fsz) (max max_align falign) rest
                 in
                 (* Fault control only (GitHub issue #1546): the mirror of
                    llvm_gen's widened first field, so the common-mode
                    error passes every compiler-side layout comparison. *)
                 let start =
                   if !Range_obligation.fault_lowered_offset
                      && (name = "Skew1546Both" || name = "Skew1546Wide")
                      && fields <> [] then 1 else 0 in
                 walk start 1 fields)
  | TypeKind -> fail pos "'type' has no runtime size or alignment"
  (* GitHub issue #485: this error carries no source location -- layout runs
     after monomorphization, on types whose loc is long gone -- so the
     enclosing struct chain is the only thing that says WHERE. Without it
     the message names a generic and nothing else, and finding the field
     meant bisecting the file. *)
  | TypeGenericInst (name, _) ->
      let where =
        match seen with
        | [] -> ""
        | _ -> Printf.sprintf " (as a field of %s)" (String.concat " <- " seen)
      in
      fail pos (Printf.sprintf
        "the size of '%s(...)' is not known in a declaration: a generic type \
         gets its layout after the constants, array sizes and range bounds \
         are read; write `sizeof` in a function (GitHub issue #2438)%s"
        name where)
  | TypeIntLit _ -> fail pos
      "BUG: a bare generic value argument reached layout unresolved -- \
       Monomorphize.run should have substituted it"
  | TypeArraySym _ -> fail pos
      "BUG: a symbolic generic array size reached layout unresolved -- \
       Monomorphize.run should have substituted it"
  | TypeSliceSym _ -> fail pos
      "BUG: a symbolic generic slice minimum reached layout unresolved -- \
       Monomorphize.run should have substituted it"

(* The offset of each part of a tuple or a variant, the size and the
   alignment: the parts of an unpacked struct in this order. *)
and aggregate_layout pos seen parts =
  let (offsets, last, align) = List.fold_left (fun (offsets, offset, align) ty ->
    let (size, part_align) = size_align_of_type pos seen ty in
    let at = align_up offset part_align in
    (at :: offsets, at + size, max align part_align)) ([], 0, 1) parts in
  (List.rev offsets, align_up last align, align)

let sizeof_type pos ty =
  let (sz, _) = size_align_of_type pos [] ty in
  sz

(* GitHub issue #1581: a struct's own `align(N)` may raise its alignment,
   never lower it below what its fields need. A smaller N used to reach
   code generation, where the backend kept the natural alignment and this
   module honoured N, so check_against_codegen stopped with an internal
   "BUG: sizeof ... diverged" message. Rejected here, once every struct
   (generic instances included) is registered, so the user sees a
   diagnostic at the declaration. The natural alignment depends on the
   target's pointer width, so the check runs per target. A packed struct
   has natural alignment 1 and is never rejected. A field whose layout
   cannot be computed is left to the error that layout raises later. *)
let natural_struct_align pos name =
  match Hashtbl.find_opt structs name with
  | None -> None
  | Some { fields; is_packed; _ } ->
      if is_packed then Some 1
      else
        List.fold_left (fun acc (_, ty) ->
          match acc with
          | None -> None
          | Some a ->
              (match size_align_of_type pos [name] ty with
               | (_, fa) -> Some (max a fa)
               | exception Types.TypeError _ -> None))
          (Some 1) fields

(* GitHub issue #1589 (decision D24 (a)): `let mut x: T align(N)`, global
   or local, may raise the variable's alignment, never lower it below T's
   alignment on this target (a struct's own align(M) included), as for
   structs (#1581). A type whose layout cannot be computed here is left to
   the error that layout raises later. *)
let check_variable_alignment pos name ty n =
  match size_align_of_type pos [] ty with
  | exception Types.TypeError _ -> ()
  | (_, natural) when n < natural ->
      fail pos (Printf.sprintf
        "variable '%s' declares align(%d), below the %d-byte alignment its \
         type needs on this target; align(N) can only raise a variable's \
         alignment (use align(%d) or larger, or remove it)"
        name n natural natural)
  | _ -> ()

let rec check_stmt_alignments (s : stmt) =
  let arm_body = function
    | ArmVariant (_, _, _, b) | ArmWild b | ArmMiss b | ArmIntLit (_, b)
    | ArmByteSliceLit (_, b) -> b
  in
  match s.desc with
  | Let (_, name, Some ty, _, Some n) -> check_variable_alignment s.loc name ty n
  | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b)
  | ForEach (_, _, b) -> List.iter check_stmt_alignments b
  | If (_, t, e) ->
      List.iter check_stmt_alignments t; List.iter check_stmt_alignments e
  | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
      List.iter (fun a -> List.iter check_stmt_alignments (arm_body a)) arms
  | _ -> ()

(* GitHub issue #2160: an `io` field is one access of a device or of shared
   memory and must stay whole, so a `struct packed` that has one declares the
   alignment that makes it possible. An `io` field reached through an
   enclosing struct is refused at the access (llvm_gen's align_access). *)
let check_packed_io_fields loc name fields align_opt =
  let struct_align = Option.value ~default:1 align_opt in
  let rec has_io = function
    | TypeIo _ -> true | TypeArray (t, _) -> has_io t | _ -> false in
  ignore (List.fold_left (fun offset (field, ty) ->
    match offset with
    | None -> None
    | Some offset ->
        (match size_align_of_type loc [name] ty with
         | exception Types.TypeError _ -> None
         | (size, needed) ->
             let proven = Llvm_gen.align_at_offset struct_align offset in
             if has_io ty && proven < needed then
               fail loc (Printf.sprintf
                 "`io` field '%s.%s' at offset %d needs %d-byte alignment, but \
                  the struct packed proves only %d; an `io` access must stay \
                  whole, so declare align(%d) or larger on the struct and \
                  keep the field at a multiple of %d"
                 name field offset needed proven needed needed);
             Some (offset + size))) (Some 0) fields)

let check_declared_alignments prog =
  List.iter (fun decl ->
    let declared = match decl with
      | StructDef (name, _, _, Some n, _, loc)
      | OwnedStructDef (name, _, _, _, _, Some n, _, _, loc) -> Some (name, n, loc)
      | _ -> None
    in
    (match decl with
     | LetDef (name, Some ty, _, Some n, _, _, loc) ->
         check_variable_alignment loc name ty n
     | FuncDef f -> List.iter check_stmt_alignments f.body
     | StructDef (name, fields, true, align, _, loc)
     | OwnedStructDef (name, _, _, fields, true, align, _, _, loc) ->
         check_packed_io_fields loc name fields align
     | _ -> ());
    match declared with
    | None -> ()
    | Some (name, n, loc) ->
        (match natural_struct_align loc name with
         | Some natural when n < natural ->
             fail loc (Printf.sprintf
               "struct '%s' declares align(%d), below the %d-byte alignment                 its fields need on this target; align(N) can only raise a                 struct's alignment (use align(%d) or larger, or remove it)"
               name n natural natural)
         | _ -> ())) prog

(* GitHub issue #1931 (decision A): under --internal-check-pointer-bits the
   checker reasons with a usize of [pointer_bits] while the data layout (and
   so every struct layout and offsetof claim, #1552) keeps its own width. A
   folded sizeof of the word itself -- usize, isize, a pointer -- is the
   checker's word, so code that packs sizeof(usize) bytes to a word is judged
   at the simulated width. Only these scalar operands follow the override;
   a struct's size, even one made of usize fields, stays the layout's. The
   record below keeps the layout size: it is checked against LLVM's layout
   (#1249), which the override never changes. Without the override the two
   widths are equal and nothing changes. *)
let checker_word_sizeof ty size =
  match ty with
  | TypeUsize | TypeIsize | TypePtr _
    when Target_info.pointer_bit_width ()
         <> Target_info.layout_pointer_bit_width () ->
      Target_info.pointer_bit_width () / 8
  | _ -> size

let fold_parser_sizeof pos ty =
  let size = sizeof_type pos ty in
  Types.parser_sizeof_folds := (pos, ty, size) :: !Types.parser_sizeof_folds;
  checker_word_sizeof ty size

(* A generic `sizeof(T)` in a type position is folded once T is bound
   (Monomorphize.eval_size). The symbolic size carries no source position,
   so the record names the concrete type instead (issue #1249). *)
let fold_instantiated_sizeof ty = fold_parser_sizeof Lexing.dummy_pos ty

(* GitHub issue #203: Init_flow needs struct sizes to know which structs
   have padding, and cannot call this module itself. *)
let () =
  Init_flow.layout_size := (fun ty ->
    try Some (sizeof_type Lexing.dummy_pos ty) with _ -> None);
  (* A chunk of a pool must be aligned for its records (#2444). *)
  Init_flow.layout_align := (fun ty ->
    try Some (snd (size_align_of_type Lexing.dummy_pos [] ty)) with _ -> None)

(* The LLVM member list is part of the by-value ABI even when every declared
   field offset and sizeof stay unchanged. Compute the member count implied by
   this module's semantic alignment rules independently of register_struct's
   emitted list, including one member for each explicit inter-field or tail
   padding run. *)
let expected_llvm_member_count name info dl =
  let field_lltys =
    (* Fields are recorded at parse time; the built-in Place(T) is still
       written as a generic instantiation there (GitHub issue #131). *)
    let rec resolved = function
      | Ast.TypeGenericInst ("Place", [arg]) ->
          Ast.TypeVariant ("Place", [], [resolved arg])
      | Ast.TypeArray (t, n) -> Ast.TypeArray (resolved t, n)
      | t -> t in
    List.map (fun (field, ty) ->
      (* Fault control only (GitHub issue #1580): llvm_gen's 64-bit
         SrcLoc and slice length in the Skew1580 structs. *)
      let planted = !Range_obligation.fault_more_layouts
                    && (name = "Skew1580Loc" || name = "Skew1580Slice") in
      match ty with
      | Ast.TypeSrcLoc when planted -> Llvm.i64_type Llvm_gen.context
      | Ast.TypeSlice _ when planted ->
          Llvm.struct_type Llvm_gen.context
            [| Llvm.pointer_type Llvm_gen.context; Llvm.i64_type Llvm_gen.context |]
      | _ ->
      try Llvm_gen.ltype_of_ast (resolved ty)
      with Llvm_gen.Error msg ->
        raise (Llvm_gen.Error (Printf.sprintf "%s (field '%s.%s', checking \
          its layout against codegen)" msg name field))) info.fields
    |> Array.of_list
  in
  let mk_struct members =
    if info.is_packed then Llvm.packed_struct_type Llvm_gen.context members
    else Llvm.struct_type Llvm_gen.context members
  in
  let (_, effective_align) =
    size_align_of_type Lexing.dummy_pos [] (Ast.TypeNamed name)
  in
  let plain = mk_struct field_lltys in
  let needs_explicit_layout =
    not info.is_packed &&
    (List.exists2 (fun (_, ty) llty ->
       let (_, semantic_align) = size_align_of_type Lexing.dummy_pos [name] ty in
       semantic_align > Llvm_target.DataLayout.abi_align llty dl
     ) info.fields (Array.to_list field_lltys)
     || effective_align > Llvm_target.DataLayout.abi_align plain dl)
  in
  let emitted =
    if not needs_explicit_layout then Array.to_list field_lltys
    else begin
      let members = ref [] in
      let offset = ref 0 in
      List.iter2 (fun (_, ty) llty ->
        let (_, semantic_align) = size_align_of_type Lexing.dummy_pos [name] ty in
        let natural_align = Llvm_target.DataLayout.abi_align llty dl in
        let wanted_align = max semantic_align natural_align in
        let at = align_up !offset wanted_align in
        if at > !offset then
          members := Llvm.array_type (Llvm.i8_type Llvm_gen.context)
            (at - !offset) :: !members;
        members := llty :: !members;
        offset := at + Int64.to_int (Llvm_target.DataLayout.abi_size llty dl)
      ) info.fields (Array.to_list field_lltys);
      List.rev !members
    end
  in
  let before_tail = mk_struct (Array.of_list emitted) in
  let size = Int64.to_int (Llvm_target.DataLayout.abi_size before_tail dl) in
  let tail =
    if effective_align <= 1 then 0
    else (effective_align - (size mod effective_align)) mod effective_align
  in
  List.length emitted + if tail = 0 then 0 else 1

(* GitHub issue #362: prove this file and codegen still agree.

   There are three implementations of "how big is this struct" in the
   tree -- this one (used for array sizes, at parse time), llvm_gen's own
   const_type_size, and the LLVM DataLayout that the emitted code
   actually obeys. llvm_gen already cross-checks the second against the
   third, and raises "BUG: sizeof(...) OCaml-computed value disagrees
   with DataLayout value" when they part. Nothing checked THIS one, and
   it drifted: for a struct embedding an `align(N)` member, an array-size
   `sizeof` said 64 while an expression `sizeof` said 40, for years,
   silently.

   Both are 64 now. This is what keeps them there. Run after codegen has
   registered its struct types, when all three are answerable, and
   compare every struct the program actually declared.

   A struct this file cannot size at all (recursive, or mentioning a
   type it has no layout for) is skipped rather than failed: the point
   is to catch DISAGREEMENT, and "one side declined to answer" is not
   that.

   GitHub issue #2075: variants and tuples are compared too, with the offset
   of each part and the alignment, because a variant that is only passed by
   value appears in no struct and in no folded `sizeof`. Every variant of the
   program and every tuple type that was lowered is compared. *)
let check_aggregate dl what parts llty members align =
  match aggregate_layout Lexing.dummy_pos [] parts with
  | exception Types.TypeError (pos, why) -> raise (Types.TypeError (pos,
      Printf.sprintf "BUG: %s was emitted but lib/type_layout.ml cannot lay \
        it out: %s (GitHub issue #2075)" what why))
  | (offsets, size, our_align) ->
      let differ field ours emitted =
        if ours <> emitted then
          raise (Types.TypeError (Lexing.dummy_pos, Printf.sprintf
            "BUG: the %s of %s is %d by lib/type_layout.ml but %d in the \
             emitted layout -- the two have diverged (GitHub issues #362, \
             #2075)" field what ours emitted)) in
      differ "size" size
        (Int64.to_int (Llvm_target.DataLayout.abi_size llty dl));
      differ "alignment" our_align align;
      differ "number of parts" (List.length offsets) (List.length members);
      List.iteri (fun i (ours, member) ->
        differ (Printf.sprintf "offset of part %d" i) ours
          (Int64.to_int (Llvm_target.DataLayout.offset_of_element llty member dl)))
        (List.combine offsets members)

let check_aggregates dl =
  (* Generic instances exist only since monomorphization. *)
  Hashtbl.iter (fun name cases ->
    if not (Hashtbl.mem variants name) then register_variant name cases)
    Llvm_gen.variant_defs;
  Hashtbl.iter (fun name llty ->
    let members = 0 :: List.filter_map (fun (_, layout) ->
      layout.Llvm_gen.variant_payload_field)
      (Hashtbl.find Llvm_gen.variant_cases_tbl name) in
    check_aggregate dl (Printf.sprintf "variant '%s'" name)
      (variant_parts name (Hashtbl.find variants name)) llty members
      (Llvm_gen.effective_align dl (TypeNamed name) llty))
    Llvm_gen.variant_lltypes;
  Hashtbl.iter (fun parts () ->
    let ty = TypeTuple parts in
    let llty = Llvm_gen.ltype_of_ast ty in
    check_aggregate dl (Printf.sprintf "tuple %s" (Llvm_gen.ty_str ty)) parts llty
      (Array.to_list (Llvm_gen.tuple_members parts))
      (Llvm_gen.effective_align dl ty llty)) (Hashtbl.copy Llvm_gen.lowered_tuples)

let check_against_codegen () =
  match !Llvm_gen.target_data with
  | None -> ()
  | Some dl ->
      check_aggregates dl;
      Hashtbl.iter (fun name info ->
        match Hashtbl.find_opt Llvm_gen.struct_lltypes name with
        | None -> ()
        | Some llty ->
            let codegen_size = Int64.to_int (Llvm_target.DataLayout.abi_size llty dl) in
            (match sizeof_type Lexing.dummy_pos (Ast.TypeNamed name) with
             | exception _ -> ()
             | ours ->
                 if ours <> codegen_size then
                   raise (Types.TypeError (Lexing.dummy_pos, Printf.sprintf
                     "BUG: sizeof(%s) is %d by lib/type_layout.ml (what an array \
                      size would use) but %d in the emitted layout -- the two \
                      have diverged, which is GitHub issue #362's bug class"
                     name ours codegen_size));
                 let (_, ours) = size_align_of_type Lexing.dummy_pos []
                     (Ast.TypeNamed name) in
                 let emitted = Llvm_gen.effective_align dl (Ast.TypeNamed name) llty in
                 if ours <> emitted then
                   raise (Types.TypeError (Lexing.dummy_pos, Printf.sprintf
                     "BUG: alignof(%s) is %d by lib/type_layout.ml but %d in \
                      the emitted layout -- the two have diverged (GitHub \
                      issue #2075)" name ours emitted));
                 let expected_members = expected_llvm_member_count name info dl in
                 let actual_members =
                   Array.length (Llvm_ext.Safe.struct_element_types llty)
                 in
                 if expected_members <> actual_members then
                   raise (Types.TypeError (Lexing.dummy_pos, Printf.sprintf
                     "BUG: struct %s has %d LLVM members but \
                      lib/type_layout.ml's semantic layout requires %d; \
                      member-list drift changes the by-value ABI even when \
                      every field offset and sizeof agree"
                     name actual_members expected_members)))
      ) structs
