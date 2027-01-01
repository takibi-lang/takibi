(* GitHub issue #1860, maintainer decision 2026-12-19 option (B), stage 1:
   every top-level name a file uses from outside itself and its own
   transitive `use` closure, written as `--facts useclosure.tsv`.

   The compiler still type-checks the whole closure as one flat program
   (lib/use_resolver.ml), so such a name compiles whenever some other file
   pulls its declarer in. This module does not change that: it reports the
   references, and scripts/buildcheck_use_closure.py pins the current ones in
   a shrink-only inventory (new references fail, fixed ones must be removed).
   Stage 2 turns a zero inventory into an error.

   It works on the parsed files as Use_resolver returned them, before
   protocol lowering and monomorphization, so each item still belongs to the
   file that wrote it. A name counts as a
   reference to a top-level item when it is

   - a call or a value `Var` not shadowed by a parameter or local;
   - a type name in any annotation (parameters, return, let, cast, sizeof,
     struct field, variant payload), not shadowed by a generic parameter;
   - the type of `Name::Case`, a variant constructor, a match arm, or an
     erased static `Enum::Case` / `&global`;
   - a target in a vector table or exception entry;
   - a compile-time constant folded by the parser (Module_scope.const_refs).

   A name declared in several files (overloads) is satisfied by any one of
   them in the closure. The file that states a function without a body
   (GitHub issue #2209) declares that name too: a use of the interface file
   satisfies a call, without a use of the file that implements it, which is
   another one for each platform (GitHub issue #2799). The declaration's
   own types and where clauses are walked as that file's references. A name
   no file declares (a builtin) is not
   reported. A protocol's generated items (Protocol_decl.lower) count as
   declared by, and referring from, the file that declares the protocol
   ([attach_generated]); the declaration's own types and where clauses are
   walked. Effect names are not walked: an effect is a compiler-known label
   (lib/effect_rules.ml), never a top-level item a file declares. *)

open Ast

module S = Set.Make (String)
module M = Map.Make (String)

type reference = { r_file : string; r_name : string; r_kind : string }

let declared (item : toplevel) : (string * string) list =
  match item with
  | FuncDef f -> [ (f.name, "fn") ]
  | ExternFuncDef (n, _, _, _, _) -> [ (n, "fn") ]
  | ExternSymbolDef (n, _) -> [ (n, "global") ]
  | ConstDef (n, _, _, _) -> [ (n, "const") ]
  | LetDef (n, _, _, _, _, _, _) -> [ (n, "global") ]
  | StructDef (n, _, _, _, _, _) | OwnedStructDef (n, _, _, _, _, _, _, _, _)
  | GenericStructDef (n, _, _, _, _, _, _) | ViewDef (n, _, _, _, _)
  | OpaqueStructDef (n, _, _, _) | EnumDef (n, _, _, _, _)
  | VariantDef (n, _, _, _, _) | GenericVariantDef (n, _, _, _, _, _) ->
      [ (n, "type") ]
  | ProtocolDef p -> [ (p.proto_name, "type") ]
  | VectorTableDef _ | ExceptionEntryDef _ | ExceptionRestoreDef _ | UseDef _ -> []

(* Every (name, kind) one file's items refer to. [types] are names bound as
   generic or static parameters; [locals] are value bindings. *)
let file_references (items : toplevel list) : (string * string) list =
  let acc = ref [] in
  let note name kind = acc := (name, kind) :: !acc in
  let rec static_arg = function
    | StaticGlobal (n, _) -> note n "value"
    | StaticEnum (n, _) -> note n "type"
    | StaticAdd (a, b) | StaticSub (a, b) | StaticMul (a, b) ->
        static_arg a; static_arg b
    | StaticName _ | StaticInt _ -> () in
  let rec ty types (t : type_expr) =
    let named n = if not (S.mem n types) then note n "type" in
    match t with
    | TypeNamed n -> named n
    | TypeView (n, args) | TypeIndexed (n, args) ->
        named n; List.iter static_arg args
    | TypeVariant (n, args, ps) ->
        named n; List.iter static_arg args; List.iter (ty types) ps
    | TypeGenericInst (n, ps) -> named n; List.iter (ty types) ps
    | TypeExists (x, sort, body) -> ty types sort; ty (S.add x types) body
    | TypeSingleton (t, a) -> ty types t; static_arg a
    | TypeFn (ps, r, _) -> List.iter (ty types) ps; ty types r
    | TypeTuple ts -> List.iter (ty types) ts
    | TypePtr t | TypeIo t | TypeArray (t, _) | TypeRefined (_, _, t, _)
    | TypeMultiple (_, t) | TypeSlice (t, _, _) | TypeBorrow t
    | TypeBorrowMut t | TypeSink t | TypeRef t | TypeRefMut t
    | TypeAlignedPtr (_, t) -> ty types t
    | TypeArraySym (t, s) | TypeSliceSym (t, s) -> ty types t; size types s
    | TypeBool | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8 | TypeU16
    | TypeU32 | TypeU64 | TypeU16Be | TypeU32Be | TypeSrcLoc | TypeIsize
    | TypeUsize | TypeVoid | TypeKind | TypeIntLit _ -> ()
  and size types = function
    | ASSizeof t -> ty types t
    | ASAdd (a, b) | ASSub (a, b) | ASMul (a, b) | ASDiv (a, b) ->
        size types a; size types b
    | ASLit _ | ASParam _ -> () in
  let rec expr types locals (e : expr) =
    let sub = expr types locals in
    let value n = if not (S.mem n locals) then note n "value" in
    match e.desc with
    | Var n -> value n
    | Call (n, args) -> value n; List.iter sub args
    | ViewLit (n, args) -> note n "type"; List.iter static_arg args
    | VariantCtor (n, _, x) -> note n "type"; sub x
    | EnumVariant (n, _) -> note n "type"
    | Cast (t, x) -> ty types t; sub x
    | SizeOf t | ContainsStableOwner t | AlignOf t | OffsetOf (t, _) -> ty types t
    | Bnot x | Deref x | AddrOf x | FieldGet (x, _) | Unsafe x -> sub x
    | BinOp (_, a, b) | Index (a, b) | Assign (a, b) -> sub a; sub b
    | SliceOf (a, b, c) -> sub a; sub b; sub c
    | StructLit xs | TupleLit xs -> List.iter sub xs
    | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | EmbedFile _ -> ()
  and stmts types locals ss =
    ignore (List.fold_left (stmt types) locals ss)
  and arms types locals = List.iter (function
    | ArmVariant (n, _, pat, body) ->
        note n "type";
        let locals = match pat with
          | Some (PayloadBind (x, _)) -> S.add x locals | _ -> locals in
        stmts types locals body
    | ArmWild body | ArmMiss body | ArmIntLit (_, body)
    | ArmByteSliceLit (_, body) -> stmts types locals body)
  and stmt types locals (s : stmt) =
    let e = expr types locals in
    let opt_ty = Option.iter (ty types) in
    match s.desc with
    | Return (Some x) | Expr x | Yield x | StaticAssert (x, _) -> e x; locals
    | Return None | Break | Continue -> locals
    | Block b | UnsafeBlock b -> stmts types locals b; locals
    | Let (_, n, t, init, _) -> opt_ty t; Option.iter e init; S.add n locals
    | LetTuple (ns, init) -> e init; List.fold_left (fun l n -> S.add n l) locals ns
    | If (c, a, b) -> e c; stmts types locals a; stmts types locals b; locals
    | While (c, b) -> e c; stmts types locals b; locals
    | For (x, t, lo, hi, b) ->
        opt_ty t; e lo; e hi; stmts types (S.add x locals) b; locals
    | ForEach (x, it, b) -> e it; stmts types (S.add x locals) b; locals
    | Match (subject, ms) -> e subject; arms types locals ms; locals
    | LetMatch (_, n, t, subject, ms) ->
        opt_ty t; e subject; arms types locals ms; S.add n locals
  in
  let static_params types ps =
    List.fold_left (fun types (n, sort) -> ty types sort; S.add n types) types ps in
  List.iter (function
    | FuncDef f ->
        (* A parameter typed `type` is a generic parameter: it names a
           type in the rest of the signature and the body. *)
        let types = List.fold_left (fun s (p, t) ->
          match t with Some TypeKind -> S.add p s | _ -> s) S.empty f.params in
        let locals = List.fold_left (fun s (p, _) -> S.add p s) S.empty f.params in
        List.iter (fun (_, t) -> Option.iter (ty types) t) f.params;
        Option.iter (ty types) f.ret_type;
        List.iter (fun (a, _, b) -> static_arg a; static_arg b) f.where_clauses;
        stmts types locals f.body
    | ExternFuncDef (_, params, ret, _, _) ->
        List.iter (fun (_, t) -> Option.iter (ty S.empty) t) params;
        Option.iter (ty S.empty) ret
    | ConstDef (_, t, init, _) -> ty S.empty t; expr S.empty S.empty init
    | LetDef (_, t, init, _, _, _, _) ->
        Option.iter (ty S.empty) t; Option.iter (expr S.empty S.empty) init
    | StructDef (_, fields, _, _, _, _) ->
        List.iter (fun (_, t) -> ty S.empty t) fields
    | OwnedStructDef (_, _, ps, fields, _, _, _, _, _) ->
        let types = static_params S.empty ps in
        List.iter (fun (_, t) -> ty types t) fields
    | GenericStructDef (_, ps, fields, _, _, _, _) ->
        let types = List.fold_left (fun s (n, k) ->
          (match k with GPValue t -> ty S.empty t | GPType -> ());
          S.add n s) S.empty ps in
        List.iter (fun (_, t) -> ty types t) fields
    | ViewDef (_, _, ps, _, _) -> ignore (static_params S.empty ps)
    | EnumDef (_, base, _, _, _) -> Option.iter (ty S.empty) base
    | VariantDef (_, ps, cases, _, _) ->
        let types = static_params S.empty ps in
        List.iter (fun (_, t) -> Option.iter (ty types) t) cases
    | GenericVariantDef (_, tps, ps, cases, _, _) ->
        let types = static_params (S.of_list tps) ps in
        List.iter (fun (_, t) -> Option.iter (ty types) t) cases
    | VectorTableDef (entries, _) -> List.iter (fun (_, n) -> note n "value") entries
    | ExceptionEntryDef (_, fields, _) | ExceptionRestoreDef (_, fields, _) ->
        List.iter (fun (key, n) ->
          note n (if key = "frame" || key = "syscall_cpu" then "type"
                  else "value")) fields
    | ProtocolDef p ->
        let types = static_params S.empty p.proto_params in
        let (_, region_ty, _) = p.proto_region in
        ty types region_ty;
        List.iter (function
          | PState (_, _, fields) -> List.iter (fun (_, t, _) -> ty types t) fields
          | PTransition (_, _, _, args, _, _, _) | PObserve (_, _, args, _, _) ->
              List.iter (fun a -> ty types a.pv_type) args
          | PInit _ | PProperty _ | PModel _ -> ()) p.proto_items
    | OpaqueStructDef _ | ExternSymbolDef _ | UseDef _ -> ()) items;
  !acc

(* The direct `use` edges of each file, after the `@` rewrite. *)
let direct_uses ?arch_dir (resolved : (string * toplevel list) list) =
  List.map (fun (file, items) ->
    (file, List.filter_map (function
       | UseDef (path, _) ->
           Some (Use_resolver.rewrite_arch_path ~arch_dir ~user:file path)
       | _ -> None) items)) resolved

let canonical = Module_scope.canonical

(* Each file's transitive closure, itself included, by canonical path. *)
let closures uses =
  let edges = List.fold_left (fun m (f, us) ->
    M.add (canonical f) (List.map canonical us) m) M.empty uses in
  let memo = Hashtbl.create 64 in
  let closure f =
    match Hashtbl.find_opt memo f with
    | Some c -> c
    | None ->
        let rec go seen = function
          | [] -> seen
          | x :: rest when S.mem x seen -> go seen rest
          | x :: rest ->
              go (S.add x seen)
                (Option.value ~default:[] (M.find_opt x edges) @ rest) in
        let c = go S.empty [ f ] in
        Hashtbl.replace memo f c; c in
  closure

(* The parser emits no item for a function without a body (Interface_decl),
   so each one is put back into the file that wrote it, as a function with an
   empty body: it then declares its name there, and its signature is walked. *)
let attach_interfaces (interfaces : func list)
    (resolved : (string * toplevel list) list) =
  let by_file = List.fold_left (fun m (f : func) ->
    let file = canonical (source_file_of_loc f.def_loc) in
    M.add file (FuncDef f :: Option.value ~default:[] (M.find_opt file m)) m)
    M.empty interfaces in
  List.map (fun (file, items) ->
    (file, items @ Option.value ~default:[] (M.find_opt (canonical file) by_file)))
    resolved

(* The references outside the closure, sorted and without duplicates:
   (file, name, kind, declaring files). [interfaces] are the program's
   functions declared without a body. A row for one of those names says the
   file that states it, not the files that implement it. *)
let violations ?arch_dir (resolved : (string * toplevel list) list)
    ~(interfaces : func list)
    ~(const_refs : (string * Lexing.position) list) =
  let stated = List.fold_left (fun m (f : func) ->
    M.add f.name (canonical (source_file_of_loc f.def_loc)) m)
    M.empty interfaces in
  let resolved = attach_interfaces interfaces resolved in
  let decls = List.fold_left (fun m (file, items) ->
    List.fold_left (fun m item ->
      List.fold_left (fun m (n, kind) ->
        let prev = Option.value ~default:[] (M.find_opt n m) in
        M.add n ((canonical file, kind) :: prev) m) m (declared item))
      m items) M.empty resolved in
  let closure = closures (direct_uses ?arch_dir resolved) in
  let const_by_file = List.fold_left (fun m (n, pos) ->
    let f = canonical (source_file_of_loc pos) in
    M.add f (n :: Option.value ~default:[] (M.find_opt f m)) m) M.empty const_refs in
  let rows = ref [] in
  List.iter (fun (file, items) ->
    let file = canonical file in
    let reach = closure file in
    let refs = file_references items
      @ List.map (fun n -> (n, "value"))
          (Option.value ~default:[] (M.find_opt file const_by_file)) in
    List.iter (fun (n, used_as) ->
      match M.find_opt n decls with
      | None -> ()
      | Some ds ->
          (* A value use matches a value item, a type use a type item. *)
          let ds = List.filter (fun (_, kind) ->
            (kind = "type") = (used_as = "type")) ds in
          if ds <> [] && not (List.exists (fun (d, _) -> S.mem d reach) ds) then
            let kind = snd (List.hd ds) in
            let files = match M.find_opt n stated with
              | Some file when used_as <> "type" -> [ file ]
              | _ -> List.sort_uniq compare (List.map fst ds) in
            rows := (file, n, kind, String.concat "," files) :: !rows)
      refs) resolved;
  List.sort_uniq compare !rows

(* Protocol_decl.lower keeps every original item physically and puts a
   protocol's generated items where the ProtocolDef stood, so the items
   between two original items are that protocol's. Each file gets its own
   protocols' generated items appended. *)
let attach_generated (resolved : (string * toplevel list) list)
    (lowered : toplevel list) =
  let rec take_until_original acc = function
    | [] -> (List.rev acc, [])
    | (x :: _) as rest when List.exists (fun (_, items) -> List.memq x items) resolved ->
        (List.rev acc, rest)
    | x :: rest -> take_until_original (x :: acc) rest in
  let rest = ref lowered in
  List.map (fun (file, items) ->
    let extra = ref [] in
    List.iter (fun item ->
      (match !rest with
       | x :: tail when x == item -> rest := tail
       | _ -> ());
      match item with
      | ProtocolDef _ ->
          let (gen, tail) = take_until_original [] !rest in
          extra := !extra @ gen; rest := tail
      | _ -> ()) items;
    (file, items @ !extra)) resolved

let write (out : out_channel) ?arch_dir resolved ~interfaces ~const_refs =
  let rel = Call_graph.relative in
  output_string out "# uses\nfile\tuse\n";
  List.iter (fun (file, us) ->
    List.iter (fun u ->
      Printf.fprintf out "%s\t%s\n" (rel (canonical file)) (rel (canonical u))) us)
    (direct_uses ?arch_dir resolved);
  output_string out "# outside-closure\nfile\tname\tkind\tdeclared_in\n";
  List.iter (fun (file, n, kind, decl) ->
    let decl = String.concat "," (List.map rel (String.split_on_char ',' decl)) in
    Printf.fprintf out "%s\t%s\t%s\t%s\n" (rel file) n kind decl)
    (violations ?arch_dir resolved ~interfaces ~const_refs)
