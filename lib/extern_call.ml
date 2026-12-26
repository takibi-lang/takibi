(* Calls of an `extern fn` under `unsafe` (GitHub issue #2137).

   The compiler sees no body of an extern function, so each call of one is an
   obligation of the `unsafe` around it. Two other stages ask whether an
   `unsafe` holds such a call and nothing else:

   - Raw_authority_policy: a file listed for extern calls only may not use
     its `unsafe` for anything else;
   - Llvm_gen: an `inline` function that is only such a call is inlined in -g
     builds too, because the assembly behind it may read its return address
     or its caller's frame. *)
module Names = Set.Make (String)

let declared program = List.fold_left (fun names -> function
  | Ast.ExternFuncDef (name, _, _, _, _) -> Names.add name names
  | _ -> names) Names.empty program

(* An argument that `unsafe` changes nothing about: no index, no cast and no
   call. A field reached through a raw pointer, and its address, are raw sites
   of their own wherever they stand. *)
let rec plain (e : Ast.expr) = match e.desc with
  | Ast.Var _ | IntLit _ | BoolLit _ | EnumVariant _ | SizeOf _ -> true
  | FieldGet (inner, _) | AddrOf inner -> plain inner
  | _ -> false

(* One call of what [named] picks. *)
let is_call named (e : Ast.expr) = match e.desc with
  | Ast.Call (name, args) -> named name && List.for_all plain args
  | _ -> false

(* The body of the block form, `unsafe { e; }`. *)
let only_call_block named (body : Ast.stmt list) = match body with
  | [{ desc = Ast.Expr e; _ }] -> is_call named e
  | _ -> false

let is_wrapper externs (f : Ast.func) =
  let named name = Names.mem name externs in
  f.is_inline && match f.body with
  | [{ desc = Ast.UnsafeBlock body; _ }] -> only_call_block named body
  | [{ desc = Ast.Expr { desc = Ast.Unsafe e; _ }; _ }]
  | [{ desc = Ast.Return (Some { desc = Ast.Unsafe e; _ }); _ }] -> is_call named e
  | _ -> false
