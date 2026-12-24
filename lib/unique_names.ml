(* One name per binding (GitHub issues #1749, #1750, #2082, #2083, #2108,
   #2157, #2161, #2293, #2330, #2331, #2335).

   Many rules keep a table under the name of a local. A second binding of
   that name in the function read or replaced the entry of the first. This
   pass gives such a binding a name of its own, `x%7`, which no source can
   write, so a name means one binding in every later pass.

   A binder is renamed when its name was bound before in the function, or is
   a global or a function. Parameters keep their names: callers use them.
   Types and static arguments are left alone: a static name is one of the
   signature and `&name` is a global, whatever local has that name.

   Some rules refuse a shadow, and would not see it after a rename:
   - the name of a constant or of a region backing global is never renamed
     (check_const_shadowing, Region_backing);
   - a name written twice in one tuple pattern stays the same name twice;
   - a payload that shadows a value takes the value's present name;
   - [shadowed] gives the binding a renamed one hides (scoped callbacks);
   - [called_beside] gives the binding a called function or builtin has
     beside it (#2340, #2400). *)
module StringMap = Map.Make (String)

(* Keyed by the function and the new name: numbers restart in each function,
   so an edit elsewhere does not change a name in a facts file. *)
let shadowed : (Ast.ident * Ast.loc * string, string) Hashtbl.t = Hashtbl.create 64

let hidden_by (f : Ast.func) name =
  Hashtbl.find_opt shadowed (f.name, f.def_loc, name)
let called : (Ast.loc, string) Hashtbl.t = Hashtbl.create 64

let reset () =
  Hashtbl.reset shadowed;
  Hashtbl.reset called

(* The local that has the written name of this call, by its present name. *)
let called_beside (e : Ast.expr) written =
  match Hashtbl.find_opt called e.loc with
  | Some name -> name
  | None -> written

(* [note] is told each binding, by its present name, with its position. *)
let run_func ?(note = fun _ (_ : Ast.loc) -> ()) ~taken (fdef : Ast.func) : Ast.func =
  let used : (string, int) Hashtbl.t = Hashtbl.create 16 in
  let changed = ref false in
  let look env name =
    match StringMap.find_opt name env with
    | Some name' -> name'
    | None -> name in
  let rec expr env (e : Ast.expr) : Ast.expr =
    let go = expr env in
    let desc = match e.desc with
      | Ast.Var n -> Ast.Var (look env n)
      | Call (n, args) ->
          (* On riscv32 Event_call has put its function in the place of an
             event builtin, whose name is the one written (#85). *)
          let written = match Hashtbl.find_opt Event_call.sites e.loc with
            | Some builtin -> builtin
            | None -> List.hd (String.split_on_char '$' n) in
          let n = match StringMap.find_opt written env with
            | Some n' when StringMap.mem n taken || StringMap.mem written taken
                           || Language_words.is_reserved_function_name n ->
                Hashtbl.replace called e.loc n'; n
            | Some n' -> n'
            | None -> n in
          Call (n, List.map go args)
      | VariantCtor (a, b, p) -> VariantCtor (a, b, go p)
      | BinOp (op, a, b) -> let a = go a in BinOp (op, a, go b)
      | Bnot a -> Bnot (go a)
      | Deref a -> Deref (go a)
      | AddrOf a -> AddrOf (go a)
      | Cast (t, a) -> Cast (t, go a)
      | FieldGet (a, f) -> FieldGet (go a, f)
      | StructLit l -> StructLit (List.map go l)
      | TupleLit l -> TupleLit (List.map go l)
      | Index (a, b) -> let a = go a in Index (a, go b)
      | SliceOf (a, b, c) -> let a = go a in let b = go b in SliceOf (a, b, go c)
      | Unsafe a -> Unsafe (go a)
      | Assign (a, b) -> let a = go a in Assign (a, go b)
      | (ViewLit _ | SizeOf _ | ContainsStableOwner _ | AlignOf _ | OffsetOf _
        | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | EnumVariant _
        | EmbedFile _) as d -> d in
    { e with desc } in
  let bind loc env name =
    let name' =
      if Const_env.find name <> None || Region_backing.is_marked name
         || not (Hashtbl.mem used name || StringMap.mem name taken) then name
      else begin
        changed := true;
        let seen = Option.value ~default:1 (Hashtbl.find_opt used name) in
        let name' = Printf.sprintf "%s%c%d" name Binding_name.separator (seen + 1) in
        name'
      end in
    if name' <> name then
      Option.iter (fun outer ->
          Hashtbl.replace shadowed (fdef.name, fdef.def_loc, name') outer)
        (StringMap.find_opt name env);
    Hashtbl.replace used name
      (1 + Option.value ~default:(if name' = name then 0 else 1)
             (Hashtbl.find_opt used name));
    note name' loc;
    (StringMap.add name name' env, name') in
  let rec stmts env = function
    | [] -> []
    | s :: rest -> let (env, s) = stmt env s in s :: stmts env rest
  (* The put that ends a place_borrow arm was written nowhere: it means the
     names of the place_borrow, not what the arm binds (#2161). *)
  and arm_stmts entry body =
    let rec go env = function
      | [] -> []
      | ({ Ast.desc = Ast.Expr ({ desc = Call _; _ } as put); _ } as s) :: rest
        when Generic_variant.is_place_borrow_put put && put.loc.pos_cnum < -1 ->
          let s = { s with Ast.desc = Ast.Expr (expr entry put) } in
          s :: go env rest
      | s :: rest -> let (env, s) = stmt env s in s :: go env rest in
    go entry body
  and arm loc env (a : Ast.match_arm) : Ast.match_arm = match a with
    | Ast.ArmVariant (v, c, Some (Ast.PayloadBind (n, m)), body) ->
        (match StringMap.find_opt n env with
         | Some outer ->
             ArmVariant (v, c, Some (PayloadBind (outer, m)), arm_stmts env body)
         | None when StringMap.find_opt n taken = Some `Global ->
             (* A payload with a global's name is refused there. *)
             ArmVariant (v, c, Some (PayloadBind (n, m)), arm_stmts env body)
         | None ->
             let (env, n) = bind loc env n in
             ArmVariant (v, c, Some (PayloadBind (n, m)), arm_stmts env body))
    | ArmVariant (v, c, p, body) -> ArmVariant (v, c, p, stmts env body)
    | ArmWild body -> ArmWild (stmts env body)
    | ArmMiss body -> ArmMiss (stmts env body)
    | ArmIntLit (l, body) -> ArmIntLit (l, stmts env body)
    | ArmByteSliceLit (l, body) -> ArmByteSliceLit (l, stmts env body)
  and stmt env (s : Ast.stmt) =
    let go = expr env in
    let same (desc : Ast.stmt_desc) = (env, { s with Ast.desc }) in
    match s.desc with
    | Ast.Return v -> same (Return (Option.map go v))
    | Expr e -> same (Expr (go e))
    | Yield e -> same (Yield (go e))
    | Block body -> same (Block (stmts env body))
    | UnsafeBlock body -> same (UnsafeBlock (stmts env body))
    | Let (m, n, t, init, align) ->
        let init = Option.map go init in
        let (env, n) = bind s.loc env n in
        (env, { s with desc = Let (m, n, t, init, align) })
    | LetTuple (names, rhs) ->
        let rhs = go rhs in
        let (after, _) = List.fold_left (fun (after, seen) n ->
          if List.mem n seen then (after, seen)
          else (fst (bind s.loc after n), n :: seen)) (env, []) names in
        (after, { s with
          desc = LetTuple (List.map (fun n -> StringMap.find n after) names, rhs) })
    | If (c, a, b) ->
        let c = go c in
        let a = stmts env a in
        same (If (c, a, stmts env b))
    | While (c, body) -> let c = go c in same (While (c, stmts env body))
    | For (n, t, lo, hi, body) ->
        let lo = go lo in
        let hi = go hi in
        let (inner, n) = bind s.loc env n in
        same (For (n, t, lo, hi, stmts inner body))
    | ForEach (n, sequence, body) ->
        let sequence = go sequence in
        let (inner, n) = bind s.loc env n in
        same (ForEach (n, sequence, stmts inner body))
    | Match (disc, arms) ->
        let disc = go disc in
        same (Match (disc, List.map (arm s.loc env) arms))
    | LetMatch (m, n, t, disc, arms) ->
        let disc = go disc in
        (* The new binding has no value inside the arms, so a name that is
           visible there already means the outer value (#2082). *)
        let hides = StringMap.mem n env || StringMap.mem n taken in
        let (after, n) = bind s.loc env n in
        let inside = if hides then env else after in
        (after, { s with
          desc = LetMatch (m, n, t, disc, List.map (arm s.loc inside) arms) })
    | Break | Continue -> (env, s)
    | StaticAssert (c, m) -> same (StaticAssert (go c, m)) in
  let env = List.fold_left (fun env (n, _) ->
    Hashtbl.replace used n 1; note n fdef.def_loc; StringMap.add n n env)
    StringMap.empty fdef.params in
  let body = stmts env fdef.body in
  if !changed then { fdef with body } else fdef

let names_taken (prog : Ast.toplevel list) =
  let taken = List.fold_left (fun taken -> function
    | Ast.FuncDef f -> StringMap.add f.name `Function taken
    | ExternFuncDef (n, _, _, _, _) -> StringMap.add n `Function taken
    | LetDef (n, _, _, _, _, _, _) | ExternSymbolDef (n, _) ->
        StringMap.add n `Global taken
    | _ -> taken) StringMap.empty prog in
  Hashtbl.fold (fun n _ taken -> StringMap.add n `Function taken)
    Generic_scope.functions taken

let run (prog : Ast.toplevel list) =
  reset ();
  let taken = names_taken prog in
  List.map (function
    | Ast.FuncDef f -> Ast.FuncDef (run_func ~taken f)
    | item -> item) prog

(* The text of a refusal at [loc], with the names as they were written. When it
   has two bindings of one name, the line of each follows: `&s[i].m vs
   &s[i].m` alone does not say what is different (GitHub issue #2443). The
   lines are looked for here, so that a program with no error pays nothing. *)
let refusal_text prog (loc : Ast.loc) text =
  let plain = Binding_name.source_text text in
  match Binding_name.bound_twice text with
  | [] -> plain
  | pairs ->
      let taken = names_taken prog in
      let lines = Hashtbl.create 16 in
      let here (f : Ast.func) =
        Ast.source_file_of_loc f.def_loc = Ast.source_file_of_loc loc
        && f.def_loc.pos_cnum <= loc.pos_cnum in
      let last = List.fold_left (fun best -> function
        | Ast.FuncDef f when here f
            && Option.fold ~none:true best ~some:(fun (b : Ast.func) ->
                 b.def_loc.pos_cnum <= f.def_loc.pos_cnum) -> Some f
        | _ -> best) None prog in
      Option.iter (fun f ->
        ignore (run_func ~taken f ~note:(fun name at ->
          Hashtbl.replace lines name at.Lexing.pos_lnum))) last;
      List.fold_left (fun plain (a, b) ->
        match Hashtbl.find_opt lines a, Hashtbl.find_opt lines b with
        | Some la, Some lb ->
            Printf.sprintf "%s ('%s' is two variables, from line %d and from line %d)" plain (Binding_name.source_name a) la lb
        | _ -> plain) plain pairs
