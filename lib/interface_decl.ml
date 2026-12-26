(* GitHub issue #2209 (maintainer decision 2026-12-24, option A): a function
   declaration without a body states an interface once, and every
   implementation in the program must state the same one:

       fn mmu_pte_clear(leaf: usize, asid: usize) !{changes_witness_W};

   The kernel's neutral side declares the architecture operations it calls;
   kernel/arch/<arch> implements them. A call is checked against the
   implementation's own signature, so an implementation that dropped an
   effect, a `requires` clause or a `sink` used to weaken what its callers
   rely on without a word from the compiler.

   The rule is equality, not an ordering. An added `unsafe` asks more of a
   caller and a dropped `changes_witness_` tells it less, so no one direction
   is "weaker" for every part, and an implementation that says more than the
   declaration means that the declaration is out of date.

   Compared: the parameter types with their modes (`borrow`, `sink`,
   `borrow init`, ...) and static indices, the result type, the written
   effect words in any order, and the `where`, `borrows`, `requires` and
   `ensures` clauses. Parameter names and static names may differ; they are
   replaced by their positions first. `inline`, `noinline` and `private` say
   nothing to a caller and are not compared.

   The parser records declarations here and emits no item for them, as it
   does for `module M;`, so no later stage sees one. [check] compares the
   parsed signatures, before monomorphization rewrites them. *)

open Ast

let declared : func list ref = ref []

let reset () = declared := []

let fail loc msg = raise (Types.TypeError (loc, msg))

let at (loc : loc) =
  Printf.sprintf "%s:%d" (source_file_of_loc loc) loc.Lexing.pos_lnum

let record (f : func) =
  (match List.find_opt (fun d -> d.name = f.name) !declared with
   | Some first -> fail f.def_loc (Printf.sprintf
       "function '%s' is already declared at %s; state an interface once"
       f.name (at first.def_loc))
   | None -> ());
  List.iter (fun (param, ty) -> match ty with
    | None -> fail f.def_loc (Printf.sprintf
        "parameter '%s' of the declaration of '%s' needs a type" param f.name)
    | Some TypeKind -> fail f.def_loc (Printf.sprintf
        "a declaration without a body cannot be generic ('%s')" f.name)
    | Some _ -> ()) f.params;
  declared := f :: !declared

(* ---- Names replaced by positions ------------------------------------------ *)

type names = {
  values : (string * string) list;            (* parameters, arm binders *)
  statics : (string * string) list ref;       (* in order of appearance *)
  fresh : int ref;
}

(* No source identifier contains '#'. *)
let static_name names n =
  match List.assoc_opt n !(names.statics) with
  | Some position -> position
  | None ->
      let position = Printf.sprintf "#s%d" !(names.fresh) in
      incr names.fresh;
      names.statics := (n, position) :: !(names.statics);
      position

let value_name names n =
  match List.assoc_opt n names.values with
  | Some position -> position
  | None ->
      (* A static index may stand in a clause; anything else is a global. *)
      Option.value (List.assoc_opt n !(names.statics)) ~default:n

let rec static names = function
  | StaticName n -> StaticName (static_name names n)
  | StaticGlobal (n, _) -> StaticGlobal (n, Lexing.dummy_pos)
  | (StaticInt _ | StaticEnum _) as arg -> arg
  | StaticAdd (a, b) -> let a = static names a in StaticAdd (a, static names b)
  | StaticSub (a, b) -> let a = static names a in StaticSub (a, static names b)
  | StaticMul (a, b) -> let a = static names a in StaticMul (a, static names b)

let rec ty names t =
  let go = ty names in
  match t with
  | TypeBool | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8 | TypeU16
  | TypeU32 | TypeU64 | TypeU16Be | TypeU32Be | TypeSrcLoc | TypeIsize
  | TypeUsize | TypeVoid | TypeNamed _ | TypeKind | TypeIntLit _
  (* Symbolic sizes stand only in a generic, which has no declaration. *)
  | TypeArraySym _ | TypeSliceSym _ -> t
  | TypePtr t -> TypePtr (go t)
  | TypeIo t -> TypeIo (go t)
  | TypeArray (t, n) -> TypeArray (go t, n)
  | TypeFn (args, ret, row) ->
      let args = List.map go args in
      TypeFn (args, go ret,
        { row with row_effects =
            Option.map (List.sort_uniq compare) row.row_effects })
  | TypeView (n, args) -> TypeView (n, List.map (static names) args)
  | TypeIndexed (n, args) -> TypeIndexed (n, List.map (static names) args)
  | TypeVariant (n, args, payloads) ->
      let args = List.map (static names) args in
      TypeVariant (n, args, List.map go payloads)
  | TypeExists (n, sort, body) ->
      let sort = go sort in
      let outer = !(names.statics) in
      names.statics := List.remove_assoc n outer;
      let bound = static_name names n in
      let body = go body in
      (* The names that the body introduced stay known; the binder does not. *)
      names.statics :=
        List.remove_assoc n !(names.statics)
        @ (match List.assoc_opt n outer with Some p -> [(n, p)] | None -> []);
      TypeExists (bound, sort, body)
  | TypeGenericInst (n, args) -> TypeGenericInst (n, List.map go args)
  | TypeSingleton (t, arg) -> let t = go t in TypeSingleton (t, static names arg)
  (* The bound counts, not the constant that spelled it. *)
  | TypeRefined (lo, hi, t, _) -> TypeRefined (lo, hi, go t, None)
  | TypeMultiple (n, t) -> TypeMultiple (n, go t)
  | TypeSlice (t, n, access) -> TypeSlice (go t, n, access)
  | TypeBorrow t -> TypeBorrow (go t)
  | TypeBorrowMut t -> TypeBorrowMut (go t)
  | TypeSink t -> TypeSink (go t)
  | TypeRef t -> TypeRef (go t)
  | TypeRefMut t -> TypeRefMut (go t)
  | TypeTuple ts -> TypeTuple (List.map go ts)
  | TypeAlignedPtr (n, t) -> TypeAlignedPtr (n, go t)

let rec expr names (e : expr) : expr =
  let go = expr names in
  let desc = match e.desc with
    | (IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | EnumVariant _
      | EmbedFile _) as d -> d
    | Var n -> Var (value_name names n)
    | ViewLit (n, args) -> ViewLit (n, List.map (static names) args)
    | Call (n, args) -> Call (n, List.map go args)
    | VariantCtor (n, case, x) -> VariantCtor (n, case, go x)
    | BinOp (op, a, b) -> let a = go a in BinOp (op, a, go b)
    | Bnot x -> Bnot (go x)
    | Deref x -> Deref (go x)
    | AddrOf x -> AddrOf (go x)
    | Cast (t, x) -> let t = ty names t in Cast (t, go x)
    | FieldGet (x, field) -> FieldGet (go x, field)
    | StructLit xs -> StructLit (List.map go xs)
    | TupleLit xs -> TupleLit (List.map go xs)
    | Index (a, b) -> let a = go a in Index (a, go b)
    | SliceOf (a, lo, hi) -> let a = go a in let lo = go lo in SliceOf (a, lo, go hi)
    | Unsafe x -> Unsafe (go x)
    | SizeOf t -> SizeOf (ty names t)
    | ContainsStableOwner t -> ContainsStableOwner (ty names t)
    | AlignOf t -> AlignOf (ty names t)
    | OffsetOf (t, field) -> OffsetOf (ty names t, field)
    | Assign (a, b) -> let a = go a in Assign (a, go b) in
  { desc; loc = Lexing.dummy_pos }

let pred names = function
  | Init_state.PInit e -> Init_state.PInit (expr names e)
  | Init_state.PFields e -> Init_state.PFields (expr names e)
  | Init_state.PLinked (a, b) ->
      let a = expr names a in Init_state.PLinked (a, expr names b)
  | Init_state.PTrue -> Init_state.PTrue

let clause names (c : Init_state.clause) =
  let body = match c.body with
    | Init_state.CPlain p -> Init_state.CPlain (pred names p)
    | Init_state.CIf (cond, p) ->
        let cond = expr names cond in Init_state.CIf (cond, pred names p)
    | Init_state.CMatch arms ->
        Init_state.CMatch (List.map (fun ((pat : Init_state.arm_pat), p) ->
          match pat.bind with
          | None -> (pat, pred names p)
          | Some b ->
              ({ pat with Init_state.bind = Some "#bind" },
               pred { names with values = (b, "#bind") :: names.values } p)) arms) in
  { c with Init_state.body; cloc = Lexing.dummy_pos }

(* ---- One signature --------------------------------------------------------- *)

type signature = {
  asks : bool;   (* `unsafe fn` *)
  parameters : (type_expr option * Init_state.qual option) list;
  result : type_expr option;
  effects : string list option;
  lock : Projected_lock_decl.contract option;
  where : where_clause list;
  borrows : borrow_contract option;
  clauses : Init_state.clause list;
}

let signature (f : func) =
  let names = {
    values = List.mapi (fun i (n, _) -> (n, Printf.sprintf "#p%d" i)) f.params;
    statics = ref []; fresh = ref 0 } in
  let value = value_name names in
  (* In source order: a static name is numbered where it first appears. *)
  let parameters = List.map (fun (n, t) ->
    (Option.map (ty names) t, Init_state.param_qual f.def_loc n)) f.params in
  let result = Option.map (ty names) f.ret_type in
  let where = List.map (fun (a, cmp, b) ->
    let a = static names a in (a, cmp, static names b)) f.where_clauses in
  { asks = f.is_unsafe; parameters; result; where;
    effects = Option.map (List.sort_uniq compare) f.effects;
    lock = Option.map (fun (c : Projected_lock_decl.contract) ->
      { c with parameter = value c.parameter })
      (Projected_lock_decl.contract f.def_loc);
    borrows = Option.map (fun c ->
      { borrow_inputs = List.map value c.borrow_inputs;
        borrow_outputs = List.map value c.borrow_outputs }) f.borrow_contract;
    clauses = List.map (clause names) (Init_state.contracts_of f.def_loc) }

(* The first part in which [found] differs from [stated], in words. *)
let difference (declaration : func) stated found =
  let missing_words have want =
    List.filter (fun w -> not (List.mem w have)) want in
  let words = Option.value ~default:[] in
  let quoted ws = String.concat ", " (List.map (Printf.sprintf "'%s'") ws) in
  let parameter =
    if List.compare_lengths stated.parameters found.parameters <> 0 then
      Some (Printf.sprintf "it has %d parameter(s), the declaration has %d"
              (List.length found.parameters) (List.length stated.parameters))
    else
      List.combine (List.map fst declaration.params)
        (List.combine stated.parameters found.parameters)
      |> List.find_opt (fun (_, (want, have)) -> want <> have)
      |> Option.map (fun (n, _) -> Printf.sprintf
           "the type, mode or index of parameter '%s' differs" n) in
  let when_ differs text = if differs then Some text else None in
  let gone = missing_words (words found.effects) (words stated.effects)
  and added = missing_words (words stated.effects) (words found.effects) in
  List.find_map Fun.id [
    when_ (found.asks && not stated.asks)
      "it is an `unsafe fn` and the declaration is not, so a caller of the \
       declaration would not show its condition";
    when_ (stated.asks && not found.asks)
      "the declaration is an `unsafe fn` and it is not";
    parameter;
    when_ (stated.result <> found.result) "its result type differs";
    when_ (gone <> []) ("it does not state the effect " ^ quoted gone);
    when_ (added <> [])
      ("it states the effect " ^ quoted added ^ ", which the declaration does not");
    (* `!{}` is a contract; no effect list is none. *)
    when_ (stated.effects <> found.effects) "only one of the two has an effect list";
    when_ (stated.lock <> found.lock) "its 'acquires' or 'releases' effect differs";
    when_ (stated.where <> found.where) "its 'where' clause differs";
    when_ (stated.borrows <> found.borrows) "its 'borrows' contract differs";
    when_ (stated.clauses <> found.clauses)
      "its 'requires' and 'ensures' clauses differ" ]

(* An assembly implementation is a function without clauses. A call of it
   needs `unsafe` by its own rule, so it agrees with either declaration. *)
let implementation (d : func) = function
  | FuncDef f when f.name = d.name -> Some f
  | ExternFuncDef (name, params, ret_type, effects, def_loc)
    when name = d.name ->
      Some { name; params; ret_type; effects; body = []; is_inline = false;
             is_noinline = false; is_private = false;
             is_unsafe = d.is_unsafe; where_clauses = [];
             borrow_contract = None; def_loc }
  | _ -> None

let check (prog : toplevel list) =
  if !declared <> [] then begin
    let errors = List.concat_map (fun d ->
      match List.filter_map (implementation d) prog with
      | [] -> [(d.def_loc, Printf.sprintf
          "function '%s' is declared here, but nothing in the program implements it"
          d.name)]
      | found ->
          (* Every overload: a neutral call could select any of them. *)
          let stated = signature d in
          List.filter_map (fun f ->
            Option.map (fun what -> (f.def_loc, Printf.sprintf
              "'%s' does not state the interface declared at %s: %s"
              d.name (at d.def_loc) what))
              (difference d stated (signature f))) found)
      (List.rev !declared) in
    match errors with
    | [] -> ()
    | [(loc, msg)] -> fail loc msg
    | errors -> raise (Types.MultiTypeError errors)
  end
