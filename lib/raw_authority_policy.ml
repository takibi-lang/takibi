(* Confine raw dereferences, reference mints and unsafe assertions to mint files.
   This is a file boundary, not a proof that a mint's physical claim is true. *)
module Paths = Set.Make (String)

let normalize file =
  if file = Ast.builtin_region_file then file else Module_scope.canonical file

(* The `unsafe` scopes that [in_expr] or [in_block] picks by what they hold,
   from the parsed source before monomorphization drops dormant templates. *)
let unsafe_scopes ~in_expr ~in_block program =
  let sites = ref [] in
  let add name loc = sites := (loc, name) :: !sites in
  let rec expr name (e : Ast.expr) =
    let open Ast in
    match e.desc with
    | Unsafe inner ->
        if in_expr inner then add name e.loc;
        expr name inner
    | Call (_, xs) | StructLit xs | TupleLit xs -> List.iter (expr name) xs
    | VariantCtor (_, _, x) | Bnot x | Deref x | AddrOf x
    | Cast (_, x) | FieldGet (x, _) -> expr name x
    | BinOp (_, a, b) | Index (a, b) | Assign (a, b) -> expr name a; expr name b
    | SliceOf (a, b, c) -> expr name a; expr name b; expr name c
    | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | Var _
    | ViewLit _ | EnumVariant _ | SizeOf _ | ContainsStableOwner _
    | AlignOf _ | OffsetOf _ | EmbedFile _ -> ()
  and stmt name (s : Ast.stmt) =
    let open Ast in
    match s.desc with
    | UnsafeBlock body ->
        if in_block body then add name s.loc;
        List.iter (stmt name) body
    | Block body -> List.iter (stmt name) body
    | Return x | Let (_, _, _, x, _) -> Option.iter (expr name) x
    | Expr x | Yield x | LetTuple (_, x) | StaticAssert (x, _) -> expr name x
    | If (x, a, b) -> expr name x; List.iter (stmt name) a; List.iter (stmt name) b
    | While (x, body) | ForEach (_, x, body) -> expr name x; List.iter (stmt name) body
    | For (_, _, a, b, body) -> expr name a; expr name b; List.iter (stmt name) body
    | Match (x, arms) | LetMatch (_, _, _, x, arms) -> expr name x; List.iter (arm name) arms
    | Break | Continue -> ()
  and arm name = function
    | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
    | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) -> List.iter (stmt name) body in
  List.iter (function
    | Ast.FuncDef f -> List.iter (stmt f.name) f.body
    | Ast.ConstDef (name, _, x, _) -> expr name x
    | Ast.LetDef (name, _, x, _, _, _, _) -> Option.iter (expr name) x
    | _ -> ()) program;
  !sites

let source_assertions = unsafe_scopes
    ~in_expr:(fun e -> not (Init_state.assume_init_only_expr e))
    ~in_block:(fun body -> not (Init_state.assume_init_only_stmts body))

(* GitHub issue #637 stage 3: the built-in that turns an address into a
   byte region is a mint wherever it is called, so it is counted by name. *)
let address_mint_builtins = [ "region_bytes_assume" ]

(* GitHub issue #989 (#567 Stage 3): a raw atomic intrinsic call makes a
   cross-core ordering claim the compiler does not check, so it is a counted
   site of its own wherever it is called, however the `unsafe` around it is
   shaped. The names are the compiler's own inventory, Atomic_spec; the
   AtomicWord operations are ordinary functions and are not counted. *)
let named_call_sites is_named program =
  let sites = ref [] in
  let rec expr name (e : Ast.expr) =
    let open Ast in
    (match e.desc with
     | Call (callee, _) when is_named callee ->
         sites := (e.loc, name, callee) :: !sites
     | _ -> ());
    match e.desc with
    | Unsafe inner -> expr name inner
    | Call (_, xs) | StructLit xs | TupleLit xs -> List.iter (expr name) xs
    | VariantCtor (_, _, x) | Bnot x | Deref x | AddrOf x
    | Cast (_, x) | FieldGet (x, _) -> expr name x
    | BinOp (_, a, b) | Index (a, b) | Assign (a, b) -> expr name a; expr name b
    | SliceOf (a, b, c) -> expr name a; expr name b; expr name c
    | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | Var _
    | ViewLit _ | EnumVariant _ | SizeOf _ | ContainsStableOwner _
    | AlignOf _ | OffsetOf _ | EmbedFile _ -> ()
  and stmt name (s : Ast.stmt) =
    let open Ast in
    match s.desc with
    | UnsafeBlock body | Block body -> List.iter (stmt name) body
    | Return x | Let (_, _, _, x, _) -> Option.iter (expr name) x
    | Expr x | Yield x | LetTuple (_, x) | StaticAssert (x, _) -> expr name x
    | If (x, a, b) -> expr name x; List.iter (stmt name) a; List.iter (stmt name) b
    | While (x, body) | ForEach (_, x, body) -> expr name x; List.iter (stmt name) body
    | For (_, _, a, b, body) -> expr name a; expr name b; List.iter (stmt name) body
    | Match (x, arms) | LetMatch (_, _, _, x, arms) -> expr name x; List.iter (arm name) arms
    | Break | Continue -> ()
  and arm name = function
    | Ast.ArmVariant (_, _, _, body) | Ast.ArmWild body | Ast.ArmMiss body
    | Ast.ArmIntLit (_, body) | Ast.ArmByteSliceLit (_, body) -> List.iter (stmt name) body in
  List.iter (function
    | Ast.FuncDef f -> List.iter (stmt f.name) f.body
    | _ -> ()) program;
  !sites

let address_mint_sites program =
  named_call_sites (fun callee -> List.mem callee address_mint_builtins) program
  |> List.map (fun (loc, name, _) -> (loc, name))

let atomic_intrinsic_sites program = named_call_sites Atomic_spec.is_intrinsic program

(* GitHub issue #994: a raw-pointer cache clean or invalidate names an
   address the compiler does not tie to an owner, so each direct call is a
   counted site. Zero-argument ordering builtins and the dma_fixed/protocol
   ownership transitions are not: the first cannot break a claim, and the
   second are the checked capability split (generated wrappers call the
   __protocol_dma_* names, not these). *)
let cache_maintenance_builtins = [ "dma_prepare_tx"; "dma_prepare_rx"; "dma_finish_rx" ]

let cache_maintenance_sites program =
  named_call_sites (fun callee -> List.mem callee cache_maintenance_builtins) program

(* GitHub issue #1028: the one-argument system intrinsics whose operand
   names translation state -- a TLB entry by VA/ASID, the table base, or the
   MMU/attribute/translation-control word -- can break every claim a type
   makes about memory, and the compiler does not check the operand. Each
   direct call is a counted site. Zero-argument TLBI, barriers and the
   timer writes msr_cntp_tval_el0 and msr_cntp_ctl_el0 cannot select an address and are not counted. *)
let translation_builtins = Instr_spec.raw_site_names

let translation_sites program =
  named_call_sites (fun callee -> List.mem callee translation_builtins) program

module Sites = Map.Make (struct
  type t = string * int * int
  let compare = compare
end)

(* GitHub issue #2137: the narrow kinds of list entry. A file that a flag of
   one of them names may use `unsafe` for that one thing, so listing a large
   file grants nothing else in it. *)
type narrow = {
  flag : string;
  only : string;      (* the one use, for the messages *)
  no_grant : string;  (* what a stale entry's file does not do *)
  assertions : Ast.toplevel list -> unit Sites.t;
}

let sites_of ~in_expr ~in_block program =
  unsafe_scopes ~in_expr ~in_block program
  |> List.fold_left (fun sites ((loc : Ast.loc), _) ->
    Sites.add (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum) () sites)
    Sites.empty

let call_assertions calls = sites_of ~in_expr:(Extern_call.is_call calls)
    ~in_block:(Extern_call.only_call_block calls)

let extern_calls = {
  flag = "--extern-call-file";
  only = "one call of an extern function with plain arguments";
  no_grant = "marks no extern call";
  assertions = (fun program ->
    let externs = Extern_call.declared program in
    call_assertions (fun name -> Extern_call.Names.mem name externs) program) }

(* What asks its caller for a proof and has a body or a lowering of its own: an
   `unsafe fn` of the program, a built-in that counts as one, and a region
   operation that does. *)
let asks_its_caller program =
  let declared = List.fold_left (fun names -> function
    | Ast.FuncDef { is_unsafe = true; name; _ } -> Extern_call.Names.add name names
    | _ [@catch_all "declares no `unsafe fn` with a body"] -> names) Extern_call.Names.empty program in
  fun name -> Extern_call.Names.mem name declared
    || Language_words.builtin_condition name <> None
    || name = "region_of_unlocked"
    || match Region_spec.find name with Some row -> row.unproven | None -> false

(* A listed file still may not call what is counted by name above: those calls
   stay in the mint files. *)
let unsafe_calls = {
  flag = "--unsafe-call-file";
  only = "one call of an `unsafe fn` with plain arguments";
  no_grant = "marks no call of an `unsafe fn`";
  assertions = (fun program -> call_assertions (asks_its_caller program) program) }

(* The making of an authority (Ir_mint). A literal of another type under an
   `unsafe` is an unnecessary one, which the compiler refuses. *)
let authority_mints = {
  flag = "--authority-mint-file";
  only = "one literal of an authority with plain parts";
  no_grant = "marks no literal of an authority";
  assertions = sites_of ~in_block:(fun _ -> false)
    ~in_expr:(fun (e : Ast.expr) -> match e.desc with
      | ViewLit _ -> true
      | StructLit parts -> List.for_all Extern_call.plain parts
      | _ [@catch_all "makes no authority"] -> false) }

let holds sites loc =
  Sites.mem (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum) sites

let check ?(source_program = []) ?(narrow = []) ~mint_files () =
  let allowed = List.fold_left (fun paths file -> Paths.add (normalize file) paths)
      Paths.empty mint_files in
  let narrow = List.map (fun (kind, files) ->
    kind, Paths.of_list (List.map normalize files), kind.assertions source_program) narrow in
  (* Compiler-generated region operations belong to the compiler's explicit
     trusted boundary; their virtual source is not an application mint. *)
  let declared file = file = Ast.builtin_region_file ||
      (* GitHub issue #720: a protocol's generated file holds only the
         compiler's element access through region_at, which for a u8
         element is a derived *u8 store; no source can write into it. *)
      String.starts_with ~prefix:"<protocol " file ||
      Paths.mem (normalize file) allowed in
  let raw = Type_inf.raw_deref_sites () |> List.filter_map (fun site ->
    if declared site.Type_inf.raw_file then None else
      Some (Ast.source_loc site.raw_loc, Printf.sprintf
        "raw-authority confinement: raw %s %s in '%s' is outside a declared mint file"
        site.raw_pointer site.raw_form site.raw_function)) in
  let assertions = List.fold_left (fun sites (loc, name) ->
    Sites.add (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum)
      (loc, name) sites) Sites.empty
      (Type_inf.unsafe_authority_sites () @ source_assertions source_program) in
  let unsafe = Sites.bindings assertions |> List.map snd |> List.filter_map (fun (loc, name) ->
    let file = Ast.source_file_of_loc loc in
    let listed = List.filter (fun (_, files, _) -> Paths.mem (normalize file) files) narrow in
    if declared file || List.exists (fun (_, _, sites) -> holds sites loc) listed then None else
      Some (Ast.source_loc loc, if listed <> [] then Printf.sprintf
        "raw-authority confinement: '%s' may use unsafe only for %s; the unsafe in '%s' holds something else"
        (Filename.basename file)
        (String.concat " or " (List.map (fun (kind, _, _) -> kind.only) listed)) name
      else Printf.sprintf
        "raw-authority confinement: local unsafe assertion in '%s' is outside a declared mint file"
        name)) in
  let references = Type_inf.raw_reference_mint_sites () |> List.filter_map (fun (loc, name) ->
    if declared (Ast.source_file_of_loc loc) then None else
      Some (Ast.source_loc loc, Printf.sprintf
        "raw-authority confinement: raw reference mint in '%s' is outside a declared mint file"
        name)) in
  let address_mints = address_mint_sites source_program |> List.filter_map (fun (loc, name) ->
    if declared (Ast.source_file_of_loc loc) then None else
      Some (Ast.source_loc loc, Printf.sprintf
        "raw-authority confinement: an address becomes a region in '%s' outside a declared mint file"
        name)) in
  let atomics = atomic_intrinsic_sites source_program |> List.filter_map (fun (loc, name, callee) ->
    if declared (Ast.source_file_of_loc loc) then None else
      Some (Ast.source_loc loc, Printf.sprintf
        "raw-authority confinement: raw atomic intrinsic '%s' called in '%s' (%s) is outside a declared mint file; use AtomicWord (kernel/lib/atomic_word.tkb) or the lock, or add the file to the mint list by a reviewed decision"
        callee name (Ast.source_file_of_loc loc))) in
  let caches = cache_maintenance_sites source_program |> List.filter_map (fun (loc, name, callee) ->
    if declared (Ast.source_file_of_loc loc) then None else
      Some (Ast.source_loc loc, Printf.sprintf
        "raw-authority confinement: raw cache maintenance '%s' called in '%s' (%s) is outside a declared mint file; use a device protocol or dma_fixed record, or add the file to the mint list by a reviewed decision"
        callee name (Ast.source_file_of_loc loc))) in
  let translations = translation_sites source_program |> List.filter_map (fun (loc, name, callee) ->
    if declared (Ast.source_file_of_loc loc) then None else
      Some (Ast.source_loc loc, Printf.sprintf
        "raw-authority confinement: raw translation intrinsic '%s' called in '%s' (%s) is outside a declared mint file; keep translation changes in kernel/arch/%s/mm/mmu.tkb, or add the file to the mint list by a reviewed decision"
        callee name (Ast.source_file_of_loc loc)
        (Instr_spec.home_directory callee))) in
  List.sort_uniq (fun (left, a) (right, b) ->
    compare (Ast.source_file_of_loc left, left.pos_lnum, left.pos_cnum, a)
      (Ast.source_file_of_loc right, right.pos_lnum, right.pos_cnum, b))
      (raw @ unsafe @ references @ address_mints @ atomics @ caches @ translations)

(* GitHub issue #739: every counted raw site, declared or not, keyed by its
   normalized source file. The compiler's own virtual files are left out:
   they are never a mint-list entry. An `unsafe` of a narrow kind is counted
   by [narrow_counts], not here, and one that holds only a call counted by
   name counts once, as that call. *)
let site_counts ?(source_program = []) () =
  let narrow = List.map (fun kind -> kind.assertions source_program)
      [extern_calls; unsafe_calls; authority_mints] in
  let files =
    List.map (fun site -> site.Type_inf.raw_file) (Type_inf.raw_deref_sites ())
    @ List.map (fun (loc, _) -> Ast.source_file_of_loc loc)
        (Type_inf.raw_reference_mint_sites ())
    @ List.map (fun (loc, _) -> Ast.source_file_of_loc loc)
        (Type_inf.unsafe_authority_sites () @ source_assertions source_program
         |> List.filter (fun (loc, _) -> not (List.exists (fun sites -> holds sites loc) narrow))
         |> List.fold_left (fun sites (loc, name) ->
              Sites.add (Ast.source_file_of_loc loc, loc.Lexing.pos_lnum, loc.pos_cnum)
                (loc, name) sites) Sites.empty
         |> Sites.bindings |> List.map snd)
    @ List.map (fun (loc, _) -> Ast.source_file_of_loc loc)
        (address_mint_sites source_program)
    @ List.map (fun (loc, _, _) -> Ast.source_file_of_loc loc)
        (atomic_intrinsic_sites source_program)
    @ List.map (fun (loc, _, _) -> Ast.source_file_of_loc loc)
        (cache_maintenance_sites source_program)
    @ List.map (fun (loc, _, _) -> Ast.source_file_of_loc loc)
        (translation_sites source_program) in
  let counts = List.fold_left (fun counts file ->
    if file = Ast.builtin_region_file || String.starts_with ~prefix:"<protocol " file
    then counts else
      let key = normalize file in
      let n = Option.value ~default:0 (List.assoc_opt key counts) in
      (key, n + 1) :: List.remove_assoc key counts) [] files in
  List.sort compare counts

(* GitHub issues #739, #796: a file-list entry is stale when its file no
   longer exists, or when this compilation reads it and the list grants it
   nothing (granted_files lacks it). A file another target compiles (qemu vs
   rpi5 device_map) is not read here and is skipped. [entry_kind] names the
   entry ("raw-authority confinement: mint file"), [list_name] the list and
   [no_grant] what a stale compiled entry lacks. Returns (entry, message). *)
let stale_list_entries ~entry_kind ~list_name ~no_grant ~compiled_files
    ~granted_files entries =
  let set files = List.fold_left (fun paths file -> Paths.add (normalize file) paths)
      Paths.empty files in
  let compiled = set compiled_files and granted = set granted_files in
  List.sort_uniq compare entries |> List.filter_map (fun entry ->
    let key = normalize entry in
    if not (Sys.file_exists entry) then
      Some (entry, Printf.sprintf "%s '%s' does not exist; remove it from the %s"
              entry_kind entry list_name)
    else if Paths.mem key compiled && not (Paths.mem key granted) then
      Some (entry, Printf.sprintf "%s '%s' %s; remove it from the %s"
              entry_kind entry no_grant list_name)
    else None)

let stale_entries ?(source_program = []) ~compiled_files ~mint_files () =
  stale_list_entries ~entry_kind:"raw-authority confinement: mint file"
    ~list_name:"mint list" ~no_grant:"holds no raw site" ~compiled_files
    ~granted_files:(List.map fst (site_counts ~source_program ())) mint_files

(* The `unsafe` of one narrow kind in each source file. *)
let narrow_counts kind source_program =
  Sites.fold (fun (file, _, _) () counts ->
      let key = normalize file in
      let n = Option.value ~default:0 (List.assoc_opt key counts) in
      (key, n + 1) :: List.remove_assoc key counts)
    (kind.assertions source_program) []
  |> List.sort compare

let stale_narrow_entries kind ~source_program ~compiled_files ~mint_files
    entries =
  let mints = List.map normalize mint_files in
  List.filter_map (fun entry ->
    if List.mem (normalize entry) mints then
      Some (entry, Printf.sprintf
        "raw-authority confinement: '%s' is listed as a mint file and by %s; the mint entry covers both"
        entry kind.flag)
    else None) (List.sort_uniq compare entries)
  @ stale_list_entries ~entry_kind:("raw-authority confinement: " ^ kind.flag)
    ~list_name:"mint list" ~no_grant:kind.no_grant ~compiled_files
    ~granted_files:(List.map fst (narrow_counts kind source_program))
    entries
