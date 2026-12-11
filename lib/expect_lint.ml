(* GitHub issue #1669 (D57): `#[expect(<lint>, reason = "...")]`.

   A lint is a static rule the compiler checks on every program. A site the
   rule would reject is accepted only inside the span of an `expect` naming
   that lint: the statement it precedes (nested blocks included), the
   function it precedes, or, for `#![expect(...)]` before a file's first
   item, the whole file. An `expect` whose span holds no such site is itself
   an error, so a reason cannot outlive the code it explained.

   The registry of lint names is closed: an unknown name, a key other than
   `reason`, or a blank reason is a parse error. The check runs once per
   file when the parser reaches its end (finish_file), on the parsed items,
   before any later pass rewrites them.

   Lints:
   - fd_number: a descriptor name (`fd`, or a variable or field whose name
     ends in `_fd`) compared with `==`/`!=` to 0, 1 or 2. The terminal is
     recognised by the object a descriptor names, never by its number, so a
     dup of it behaves as it does (GitHub issues #902, #1222). *)

open Ast

let registry = [ "fd_number" ]

type attribute = { lint : string; reason : string; at : loc }

type span = {
  attr : attribute;
  first : int;  (* pos_cnum, inclusive *)
  last : int;   (* pos_cnum, inclusive; max_int for a whole file *)
}

(* The spans recorded while the current file is parsed. *)
let pending : span list ref = ref []

let reset () = pending := []

let attribute at keyword lint key reason =
  let fail message = raise (Types.TypeError (at, message)) in
  if keyword <> "expect" then
    fail (Printf.sprintf "unknown attribute '%s'; the only attribute is expect(<lint>, reason = \"...\")" keyword);
  if not (List.mem lint registry) then
    fail (Printf.sprintf "unknown lint '%s' in #[expect]; known lints: %s"
            lint (String.concat ", " registry));
  if key <> "reason" then
    fail (Printf.sprintf "#[expect(%s, ...)] takes `reason = \"...\"`, not '%s'" lint key);
  if String.trim reason = "" then
    fail (Printf.sprintf "#[expect(%s, ...)] needs a non-empty reason: an exemption is a reviewed claim" lint);
  { lint; reason; at }

let record attr (first : loc) (last : loc) =
  pending := { attr; first = first.Lexing.pos_cnum; last = last.Lexing.pos_cnum } :: !pending

let record_file attr (_ : loc) =
  pending := { attr; first = 0; last = max_int } :: !pending

(* --- fd_number --- *)

let descriptor_name name = name = "fd" || (String.length name > 3 && String.ends_with ~suffix:"_fd" name)

let is_descriptor (e : expr) = match e.desc with
  | Var n | FieldGet (_, n) -> descriptor_name n
  | _ -> false

let is_standard (e : expr) = match e.desc with
  | IntLit (0L | 1L | 2L) -> true
  | _ -> false

let fd_number_sites (items : toplevel list) : expr list =
  let found = ref [] in
  let visit (e : expr) = match e.desc with
    | BinOp ((Eq | Ne), a, b)
      when (is_descriptor a && is_standard b) || (is_standard a && is_descriptor b) ->
        found := e :: !found
    | _ -> () in
  List.iter (function
    | FuncDef f -> List.iter (Cas_load_rule.iter_stmt visit) f.body
    | ConstDef (_, _, e, _) -> Cas_load_rule.iter_expr visit e
    | LetDef (_, _, Some e, _, _, _, _) -> Cas_load_rule.iter_expr visit e
    | _ -> ()) items;
  List.rev !found

let message lint = match lint with
  | "fd_number" ->
      "compares a descriptor with a standard number (0, 1 or 2); ask what the \
       descriptor names (kernel_syscall_terminal_is_open(fd)) instead (#902, \
       #1222), or state why with #[expect(fd_number, reason = \"...\")]"
  | _ -> assert false

let sites lint items = match lint with
  | "fd_number" -> fd_number_sites items
  | _ -> []

let covers span (e : expr) =
  let c = e.loc.Lexing.pos_cnum in
  span.first <= c && c <= span.last

let finish_file (items : toplevel list) =
  let spans = !pending in
  pending := [];
  List.iter (fun lint ->
    let mine = List.filter (fun s -> s.attr.lint = lint) spans in
    let found = sites lint items in
    List.iter (fun e ->
      if not (List.exists (fun s -> covers s e) mine) then
        raise (Types.TypeError (e.loc, message lint))) found;
    List.iter (fun s ->
      if not (List.exists (covers s) found) then
        raise (Types.TypeError (s.attr.at, Printf.sprintf
          "#[expect(%s)] covers no site the lint would reject; delete it (reason was: %s)"
          lint s.attr.reason))) (List.rev mine)) registry
