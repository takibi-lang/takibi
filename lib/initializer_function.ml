(* GitHub issue #2272: a function that gives a global its first value.

   A type with private fields has no literal outside its file, so another
   file could only start a global of the type at zero. A function whose whole
   body is `return { ... };` is such a value written in the type's own file.
   The compiler works it out where a global's initializer calls it: the
   parameters are replaced by the arguments, and what is left is a literal
   that the evaluators of global initializers already know. The function has
   no run-time code, so a `no_copy` struct is never copied out of it. *)
open Ast

let table : (string, func) Hashtbl.t = Hashtbl.create 8

let literal (f : func) = match f.body with
  | [ { desc = Return (Some ({ desc = StructLit _; _ } as value)); _ } ] -> Some value
  | _ -> None

let is f = literal f <> None

let reset () = Hashtbl.reset table

let register prog =
  reset ();
  List.iter (function
    | FuncDef f when is f -> Hashtbl.replace table f.name f
    | _ -> ()) prog

let mem name = Hashtbl.mem table name

(* The first expression in the literal that is not a constant form, given the
   names whose value is known: the parameters and what [constant] accepts. *)
let first_variable ~constant (f : func) =
  let rec visit (e : expr) = match e.desc with
    | IntLit _ | BoolLit _ | EnumVariant _ -> None
    | Var name when List.mem_assoc name f.params || constant name -> None
    | StructLit parts -> List.find_map visit parts
    | Call (name, args) when mem name -> List.find_map visit args
    | BinOp (Sub, { desc = IntLit 0L; _ }, { desc = IntLit _; _ }) -> None
    | _ -> Some e in
  Option.bind (literal f) visit

(* The literal that a call stands for. The arguments keep their own nodes and
   locations; a parameter hides a global of its name. *)
let value name args =
  match Hashtbl.find_opt table name with
  | None -> None
  | Some f ->
      let given = List.combine (List.map fst f.params) args in
      let rec put (e : expr) = match e.desc with
        | Var name -> Option.value (List.assoc_opt name given) ~default:e
        | StructLit parts -> { e with desc = StructLit (List.map put parts) }
        | Call (callee, inner) -> { e with desc = Call (callee, List.map put inner) }
        | _ -> e in
      Option.map put (literal f)
