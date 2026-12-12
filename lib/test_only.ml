(* GitHub issue #1638 (maintainer decision D65 (B)): `#[test_only]` before a
   function marks it as test machinery that stays in its production file,
   with its private access, and is dropped from the production root.

   A program whose `main` is #[test_only] is a test program (the kernel's
   test roots, kernel/platform/*/init.tkb): there a test_only function is an
   ordinary function, and the unused check reports one nothing calls. In any
   other program a test_only function is never reported unused, and one the
   program's roots reach is an error: production code must not call test
   machinery. The attribute is a claim the compiler checks both ways, so it
   cannot mark a production function, and it replaces the per-file unused
   counts scripts/production_unused.tsv used to hold. *)

module Locs = Set.Make (struct
  type t = string * int
  let compare = compare
end)

let marked : Locs.t ref = ref Locs.empty

let reset () = marked := Locs.empty

let key (f : Ast.func) =
  (Ast.source_file_of_loc f.Ast.def_loc, f.Ast.def_loc.Lexing.pos_cnum)

let record at (it : Ast.toplevel) =
  match it with
  | Ast.FuncDef f -> marked := Locs.add (key f) !marked
  | _ -> raise (Types.TypeError (at,
      "#[test_only] attaches to a function"))

let is_test_only (f : Ast.func) = Locs.mem (key f) !marked

(* A test program's main is itself #[test_only]. *)
let test_program (prog : Ast.toplevel list) =
  List.exists (function
    | Ast.FuncDef f -> f.Ast.name = "main" && is_test_only f
    | _ -> false) prog
