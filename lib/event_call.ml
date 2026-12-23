(* interrupt_wait and interrupt_notify on riscv32 (GitHub issue #85, D15 and
   D61). RISC-V has no retained event, so the two are the kernel's
   arch_event_wait and arch_event_notify there. This pass turns each builtin
   call into a call of that function, before type inference, so that the type
   checker, the effect closure, the call graph, the common IR and codegen all
   see an ordinary call. In particular the function's own effects count
   against its caller.

   A program that does not define the function keeps the builtin, and the type
   checker refuses it with Target_info.interrupt_event_asm's message, which
   names the function and its file. On every other target the program is
   returned as it is. *)
open Ast

let builtins = ["interrupt_wait"; "interrupt_notify"]

(* The function must stand in for the builtin wherever that may be called: no
   parameters, no result, visible from every file. interrupt_wait blocks, so
   its function has to say so; the builtin's own row in the effect summary is
   no longer consulted for the rewritten call. *)
let check_shape builtin (f : func) =
  let refuse what =
    raise (Types.TypeError (f.def_loc, Printf.sprintf
      "%s stands for %s on this target and must %s" f.name builtin what)) in
  if f.params <> [] then refuse "take no parameters";
  (match f.ret_type with
   | None | Some TypeVoid -> ()
   | Some _ -> refuse "return nothing");
  if f.is_private then refuse "not be private";
  if builtin = "interrupt_wait"
     && not (List.mem "may_block" (Option.value f.effects ~default:[])) then
    refuse "declare !{may_block}"

let rec expr targets e =
  let ex = expr targets in
  let desc = match e.desc with
    | IntLit _ | BoolLit _ | StringLit _ | ByteSliceLit _ | Var _
    | EnumVariant _ | EmbedFile _ | ViewLit _ | SizeOf _ | AlignOf _
    | ContainsStableOwner _ | OffsetOf _ as d -> d
    | Call (name, []) ->
        Call (Option.value (List.assoc_opt name targets) ~default:name, [])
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
  let arms = List.map (arm targets) in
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

and arm targets a =
  let body = List.map (stmt targets) in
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
  if defined = [] then prog
  else List.map (function
    | FuncDef f -> FuncDef { f with body = List.map (stmt defined) f.body }
    | item -> item) prog
