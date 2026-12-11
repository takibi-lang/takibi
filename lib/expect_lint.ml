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
     dup of it behaves as it does (GitHub issues #902, #1222).
   - unbounded_poll: a `while` whose condition or body names
     WORKLOAD_PROGRESS_SYSCALL (an EL0 fixture asking the kernel for a
     verdict or a turn) and does not count: no `n = n + 1` (or `n += 1`)
     in its body with `n < BOUND` or `n >= BOUND` in its condition or
     body, BOUND an UPPER_CASE name. A lost report then stalls the boot
     with no line naming the fixture (GitHub issues #841, #843, #844).
   - silent_poll_end: such a counted loop whose exhaustion names no
     failure: neither an `if (n >= BOUND)` in the body nor an `if` right
     after the loop has, in its then-block, a call with a bs"..." literal
     argument (GitHub issue #904). *)

open Ast

let registry = [ "fd_number"; "unbounded_poll"; "silent_poll_end" ]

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

(* --- unbounded_poll / silent_poll_end --- *)

let progress_syscall = "WORKLOAD_PROGRESS_SYSCALL"

let bound_name n =
  n <> "" && (match n.[0] with 'A' .. 'Z' -> true | _ -> false)
  && String.for_all (function 'A' .. 'Z' | '0' .. '9' | '_' -> true | _ -> false) n

let exprs_of_stmts stmts =
  let acc = ref [] in
  List.iter (Cas_load_rule.iter_stmt (fun e -> acc := e :: !acc)) stmts;
  !acc

let mentions_syscall cond body =
  List.exists (fun (e : expr) -> match e.desc with Var n -> n = progress_syscall | _ -> false)
    (exprs_of_stmts ({ desc = Expr cond; loc = cond.loc } :: body))

(* Counter names: `n = n + 1` (also spelled `n += 1`) in the body. *)
let counters body =
  List.filter_map (fun (e : expr) -> match e.desc with
    | Assign ({ desc = Var n; _ }, { desc = BinOp (Add, { desc = Var m; _ }, { desc = IntLit 1L; _ }); _ })
      when n = m -> Some n
    | _ -> None) (exprs_of_stmts body)

let bound_test ops n (e : expr) = match e.desc with
  | BinOp (op, { desc = Var a; _ }, { desc = Var b; _ }) -> List.mem op ops && a = n && bound_name b
  | _ -> false

let counted_by cond body =
  let all = exprs_of_stmts ({ desc = Expr cond; loc = cond.loc } :: body) in
  List.filter (fun n -> List.exists (bound_test [ Lt; Ge ] n) all) (counters body)

let says_bytes stmts =
  List.exists (fun (e : expr) -> match e.desc with
    | Call (_, args) -> List.exists (fun (a : expr) -> match a.desc with ByteSliceLit _ -> true | _ -> false) args
    | _ -> false) (exprs_of_stmts stmts)

let rec ifs_in stmts =
  List.concat_map (fun (s : stmt) -> match s.desc with
    | If (c, t, e) -> (c, t) :: ifs_in t @ ifs_in e
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> ifs_in b
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.concat_map (fun a -> ifs_in (Cas_load_rule.arm_body a)) arms
    | _ -> []) stmts

let names_failure names body next =
  List.exists (fun (c, t) -> List.exists (fun n -> bound_test [ Ge ] n c) names && says_bytes t) (ifs_in body)
  || (match next with
      | Some { desc = If (_, t, _); _ } -> says_bytes t
      | _ -> false)

(* (lint, loc) for every poll loop either rule rejects. *)
let poll_sites (items : toplevel list) =
  let found = ref [] in
  let rec list stmts = match stmts with
    | [] -> ()
    | (s : stmt) :: rest ->
        (match s.desc with
         | While (c, b) when mentions_syscall c b ->
             (match counted_by c b with
              | [] -> found := ("unbounded_poll", s.loc) :: !found
              | names ->
                  let next = match rest with n :: _ -> Some n | [] -> None in
                  if not (names_failure names b next) then
                    found := ("silent_poll_end", s.loc) :: !found)
         | _ -> ());
        inner s; list rest
  and inner (s : stmt) = match s.desc with
    | Block b | UnsafeBlock b | While (_, b) | For (_, _, _, _, b) | ForEach (_, _, b) -> list b
    | If (_, t, e) -> list t; list e
    | Match (_, arms) | LetMatch (_, _, _, _, arms) ->
        List.iter (fun a -> list (Cas_load_rule.arm_body a)) arms
    | _ -> () in
  List.iter (function FuncDef f -> list f.body | _ -> ()) items;
  List.rev !found

let message lint = match lint with
  | "fd_number" ->
      "compares a descriptor with a standard number (0, 1 or 2); ask what the \
       descriptor names (kernel_syscall_terminal_is_open(fd)) instead (#902, \
       #1222), or state why with #[expect(fd_number, reason = \"...\")]"
  | "unbounded_poll" ->
      "a loop polls WORKLOAD_PROGRESS_SYSCALL with no count bound: count it \
       (n = n + 1 with n < BOUND or n >= BOUND, BOUND an UPPER_CASE name) so a \
       lost report ends it (#844), or state what ends it with \
       #[expect(unbounded_poll, reason = \"...\")]"
  | "silent_poll_end" ->
      "a counted WORKLOAD_PROGRESS_SYSCALL poll ends silently at its bound: \
       name the failure with a bs\"...\" call in an `if (n >= BOUND)` branch \
       or in an `if` right after the loop (#904), or state why a quiet end is \
       right with #[expect(silent_poll_end, reason = \"...\")]"
  | _ -> assert false

let sites lint items : loc list = match lint with
  | "fd_number" -> List.map (fun (e : expr) -> e.loc) (fd_number_sites items)
  | _ -> List.filter_map (fun (l, loc) -> if l = lint then Some loc else None) (poll_sites items)

let covers span (loc : loc) =
  let c = loc.Lexing.pos_cnum in
  span.first <= c && c <= span.last

let finish_file (items : toplevel list) =
  let spans = !pending in
  pending := [];
  List.iter (fun lint ->
    let mine = List.filter (fun s -> s.attr.lint = lint) spans in
    let found = sites lint items in
    List.iter (fun loc ->
      if not (List.exists (fun s -> covers s loc) mine) then
        raise (Types.TypeError (loc, message lint))) found;
    List.iter (fun s ->
      if not (List.exists (covers s) found) then
        raise (Types.TypeError (s.attr.at, Printf.sprintf
          "#[expect(%s)] covers no site the lint would reject; delete it (reason was: %s)"
          lint s.attr.reason))) (List.rev mine)) registry
