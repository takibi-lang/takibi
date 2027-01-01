(* interrupt_wait and interrupt_notify on riscv32 (GitHub issue #85, D15 and
   D61) and on an AMD64 kernel target (#2700). Neither RISC-V nor x86-64 has a
   retained event, so the two are the kernel's arch_event_wait and
   arch_event_notify there. This pass turns each builtin
   call into a call of that function, before type inference, so that the type
   checker, the effect closure, the call graph, the common IR and codegen all
   see an ordinary call. In particular the function's own effects count
   against its caller.

   A program that does not define the function keeps the builtin, and the type
   checker refuses it with Target_info.interrupt_event_asm's message, which
   names the function and its file. On every other target the program is
   returned as it is.

   Names. The rewritten call must mean the program's function, so on these
   targets nothing inside a function may have that function's name: a parameter, a
   local, a loop variable or a payload is refused where it is bound (a global
   of that name is a duplicate definition). A value named like the builtin is
   not this pass's to judge: the rewritten call keeps its position, [sites]
   records which builtin was written there, and
   Type_inf.check_builtin_not_shadowed judges that name. *)
open Ast

let builtins = ["interrupt_wait"; "interrupt_notify"]

(* The function must stand in for the builtin wherever that may be called: no
   parameters, no result, visible from every file. interrupt_wait blocks, so
   its function has to say so; the builtin's own row in the effect summary is
   no longer consulted for the rewritten call. Where the wait unmasks
   interrupts (AMD64), the function also has to refuse a masked caller. *)
let check_shape builtin (f : func) =
  let refuse what =
    raise (Types.TypeError (f.def_loc, Printf.sprintf
      "%s stands for %s on this target and must %s" f.name builtin what)) in
  if f.params <> [] then refuse "take no parameters";
  (match f.ret_type with
   | None | Some TypeVoid -> ()
   | Some _ -> refuse "return nothing");
  if f.is_private then refuse "not be private";
  let declares effect_ =
    List.mem effect_ (Option.value f.effects ~default:[]) in
  if builtin = "interrupt_wait" && not (declares "may_block") then
    refuse "declare !{may_block}";
  if builtin = "interrupt_wait" && Target_info.interrupt_wait_sets_irq ()
     && not (declares "requires_irq_unmasked") then
    refuse "declare !{requires_irq_unmasked}: the wait unmasks interrupts"

let sites : (Lexing.position, string) Hashtbl.t = Hashtbl.create 8

let refuse_binding targets loc name =
  List.iter (fun (builtin, target) ->
    if name = target then
      raise (Types.TypeError (loc, Printf.sprintf
        "'%s' is the function %s calls on this target; give this binding \
         another name" name builtin))) targets

let rec expr targets e =
  let ex = expr targets in
  let desc = match e.desc with
    | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | Var _
    | EnumVariant _ | EmbedFile _ | ViewLit _ | SizeOf _ | AlignOf _
    | ContainsStableOwner _ | OffsetOf _ as d -> d
    | Call (name, []) when List.mem_assoc name targets ->
        Hashtbl.replace sites e.loc name;
        Call (List.assoc name targets, [])
    | Call (name, args) -> Call (name, List.map ex args)
    | VariantCtor (v, c, payload) -> VariantCtor (v, c, ex payload)
    | BinOp (op, a, b) -> BinOp (op, ex a, ex b)
    | Bnot a -> Bnot (ex a)
    | Deref a -> Deref (ex a)
    | AddrOf a -> AddrOf (ex a)
    | Cast (t, a) -> Cast (t, ex a)
    | FieldGet (a, f) -> FieldGet (ex a, f)
    | StructLit args -> StructLit (List.map ex args)
    | TupleLit args -> TupleLit (List.map ex args)
    | Index (a, i) -> Index (ex a, ex i)
    | SliceOf (a, lo, hi) -> SliceOf (ex a, ex lo, ex hi)
    | Unsafe a -> Unsafe (ex a)
    | Assign (l, r) -> Assign (ex l, ex r)
  in
  { e with desc }

let rec stmt targets s =
  let ex = expr targets and body = List.map (stmt targets) in
  let arms = List.map (arm targets s.loc) in
  let bind = refuse_binding targets s.loc in
  (match s.desc with
   | Let (_, n, _, _, _) | For (n, _, _, _, _) | ForEach (n, _, _)
   | LetMatch (_, n, _, _, _) -> bind n
   | LetTuple (ns, _) -> List.iter bind ns
   | _ -> ());
  let desc = match s.desc with
    | Return e -> Return (Option.map ex e)
    | Expr e -> Expr (ex e)
    | Yield e -> Yield (ex e)
    | Block b -> Block (body b)
    | UnsafeBlock b -> UnsafeBlock (body b)
    | Let (m, n, t, e, a) -> Let (m, n, t, Option.map ex e, a)
    | If (c, t, e) -> If (ex c, body t, body e)
    | While (c, b) -> While (ex c, body b)
    | For (n, t, lo, hi, b) -> For (n, t, ex lo, ex hi, body b)
    | ForEach (n, e, b) -> ForEach (n, ex e, body b)
    | LetTuple (ns, e) -> LetTuple (ns, ex e)
    | Break | Continue as d -> d
    | StaticAssert (c, m) -> StaticAssert (ex c, m)
    | Match (e, a) -> Match (ex e, arms a)
    | LetMatch (m, n, t, e, a) -> LetMatch (m, n, t, ex e, arms a)
  in
  { s with desc }

and arm targets loc a =
  let body = List.map (stmt targets) in
  (match a with
   | ArmVariant (_, _, Some (PayloadBind (n, _)), _) ->
       refuse_binding targets loc n
   | _ -> ());
  match a with
  | ArmVariant (v, c, b, ss) -> ArmVariant (v, c, b, body ss)
  | ArmWild ss -> ArmWild (body ss)
  | ArmMiss ss -> ArmMiss (body ss)
  | ArmIntLit (v, ss) -> ArmIntLit (v, body ss)
  | ArmByteSliceLit (v, ss) -> ArmByteSliceLit (v, body ss)

let run (prog : toplevel list) : toplevel list =
  let defined = List.filter_map (fun builtin ->
    match Target_info.interrupt_event_function builtin with
    | None -> None
    | Some name ->
        List.find_map (function
          | FuncDef f when f.name = name ->
              check_shape builtin f; Some (builtin, name)
          | _ -> None) prog) builtins in
  Hashtbl.reset sites;
  (* A global's initializer is no place for either: say so, rather than that
     the function is missing. A const's has been refused already, as every
     call there is. *)
  if Target_info.interrupt_event_function "interrupt_wait" <> None then begin
    let refuse_in e =
      let named = List.map (fun b -> (b, b)) builtins in
      ignore (expr named e);
      Hashtbl.iter (fun loc builtin ->
        raise (Types.TypeError (loc, builtin ^
          "() cannot be called in the initializer of a global"))) sites in
    List.iter (function
      | LetDef (_, _, Some e, _, _, _, _) -> refuse_in e
      | _ -> ()) prog
  end;
  if defined = [] then prog
  else List.map (function
    | FuncDef f ->
        List.iter (fun (n, _) -> refuse_binding defined f.def_loc n) f.params;
        FuncDef { f with body = List.map (stmt defined) f.body }
    | item -> item) prog
