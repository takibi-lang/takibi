(* GitHub issue #55: lightweight `use "path/to/file.tkb";` file
   dependencies, replacing hand-maintained Makefile file lists with a
   compiler-computed closure.

   Deliberately NOT real separate compilation (no per-file .o output, no
   exported "interface" of any kind, no change to type_inf.ml/llvm_gen.ml
   at all): every `.tkb` file this resolves is still concatenated into
   ONE flat AST list and type-checked/codegen'd as a single whole-program
   unit, exactly as `bin/main.ml` already did before this module existed.
   This module's only job is computing WHICH files belong in that list
   and in WHAT ORDER, a job a human previously did by hand in the
   Makefile (see e.g. COMMON_STM32_UART/COMMON_STM32_ETH's file lists).
   Real separate compilation is a much bigger, deliberately separate
   follow-up -- see HISTORY.md's issue #55 entry for the design memo on
   why it's a different scale of problem (this project's whole-program
   refinement-type proof machinery, sizeof(...)/offsetof(...)'s reliance
   on seeing every struct definition, Const_env's cross-file constant
   folding, etc. all currently depend on exactly the whole-program
   visibility this module deliberately preserves).

   Order: a file's `use`d dependencies are fully resolved -- including
   THEIR OWN transitive `use`s -- before the file itself is appended to
   the result. This is a post-order DFS, matching the "dependencies
   first, dependents last" convention every hand-written Makefile file
   list already followed (COMMON_* files first, the example's own file
   last) -- not a style choice, but a genuine correctness requirement:
   Const_env's array-size/for-loop-bound constant resolution happens
   *during parsing* and requires "no forward references" (a name must be
   defined, textually earlier, before anything references it). Getting
   this order right by hand was exactly the toil this feature exists to
   remove; getting it right automatically requires actually preserving
   the same ordering discipline the human convention encoded, not just
   assembling "some list of the right files".

   Cycles are broken, not rejected: a file already being visited (started
   but not yet fully resolved) is treated as already available when
   `use`d again, rather than re-entered or reported as an error. Two
   files whose functions call each other are an ordinary, already-working
   pattern in this compiler's flat-concatenation model (function/struct/
   enum resolution is NOT order-sensitive -- only Const_env-recognized
   constants are), so a strict DAG requirement would reject working code
   for no correctness benefit; the one thing a cycle genuinely cannot
   support -- two files each needing the OTHER's Const_env constant
   defined first -- was already impossible before this feature existed
   (no ordering of a flat concatenation can satisfy it either), so
   nothing already-sound becomes unsound by tolerating the cycle here. *)

exception Use_error of string

(* Lex-only prescan for LEADING `use "path";` declarations, deliberately
   NOT invoking the real parser: parser.mly's grammar actions have
   ordering-sensitive side effects (Const_env.define_if_literal,
   Type_layout.begin_struct/finish_struct/register_enum), so a `use`d
   file's own declarations must be FULLY parsed -- registering all of
   those side effects -- before the file that `use`s it undergoes its
   own real parse. This scan finds just enough to make that recursion
   possible, without triggering any of them itself.

   Deliberately lenient on malformed syntax: on anything unexpected (a
   `use` not followed by a string and a semicolon, or a non-`use` token
   ending the leading run), this simply stops and returns whatever full
   `use` declarations were found before that point. It does not try to
   diagnose the malformed syntax itself -- the real parser, which this
   file will still go through in full via parse_file, is the authoritative
   source of syntax errors and already reports them with an exact
   position; duplicating that here would be redundant and could disagree
   with the real parser's own judgment about what's malformed. *)
let prescan_uses (lexbuf : Lexing.lexbuf) : string list =
  (* GitHub issue #1669: a file-level `#![expect(...)]` may precede the
     `use` run; skip it to its closing bracket. *)
  let rec skip_attribute depth =
    match Lexer.read lexbuf with
    | Parser.LBRACKET | Parser.HASH_LBRACKET | Parser.HASH_BANG_LBRACKET ->
        skip_attribute (depth + 1)
    | Parser.RBRACKET -> if depth > 1 then skip_attribute (depth - 1) else true
    | Parser.EOF -> false
    | _ -> skip_attribute depth
  in
  let rec loop acc =
    match Lexer.read lexbuf with
    | Parser.HASH_BANG_LBRACKET when acc = [] ->
        if skip_attribute 1 then loop acc else List.rev acc
    | Parser.USE ->
        (match Lexer.read lexbuf with
         | Parser.STRING path ->
             (match Lexer.read lexbuf with
              | Parser.SEMI -> loop (path :: acc)
              | _ -> List.rev acc)
         | _ -> List.rev acc)
    | _ -> List.rev acc
    | exception _ -> List.rev acc
  in
  loop []

(* Every UseDef item in a fully-parsed file's AST must be a prefix of the
   item list -- a `use` appearing after any other item would otherwise be
   silently ineffective (prescan_uses only ever looks at LEADING tokens,
   so a later `use` would still parse successfully as an ordinary item
   but never actually be pulled into the resolved file set). Rejecting
   this outright, rather than accepting it as a no-op, is this project's
   usual "detect errors at compile time" discipline applied to this
   feature's one way of failing silently instead of loudly. *)
let check_uses_are_leading ~scanned (items : Ast.toplevel list) =
  (* [scanned] uses were read ahead. A module declaration makes no item, but
     ends that run as an item does, and a `use` below it did nothing. *)
  let rec go scanned = function
    | [] -> ()
    | Ast.UseDef (_, at) :: _ when scanned = 0 ->
        raise (Types.TypeError (at,
          "`use` declarations must appear before any other item in the file"))
    | Ast.UseDef _ :: rest -> go (scanned - 1) rest
    | _ :: rest -> go 0 rest
  in
  go scanned items

(* GitHub issue #1561 (decision D12, option B): one reserved path segment,
   `@`, names "the architecture directory this build selects". A neutral
   file writes `use "kernel/arch/@/kernel/timer.tkb";` and the compile's
   `--arch-dir kernel/arch/arm64` turns it into
   `kernel/arch/arm64/kernel/timer.tkb` before the file is visited, so the
   resolved closure, depfiles, source locations and fact files name only
   the real file and stay byte-identical to a build that spelled the path
   out. The part before `@` must be the parent of --arch-dir, so a
   `use "lib/@/x.tkb"` cannot silently land in a directory the author did
   not name. A path without the segment is returned unchanged; one with
   `@` but no --arch-dir, or with `@` twice, is an error naming the file
   that wrote it. *)
let arch_segment = "@"

let rewrite_arch_path ~(arch_dir : string option) ~(user : string)
    (path : string) : string =
  let segments = String.split_on_char '/' path in
  match List.filter (( = ) arch_segment) segments with
  | [] -> path
  | [_] ->
      let rec split before = function
        | seg :: rest when seg = arch_segment -> (List.rev before, rest)
        | seg :: rest -> split (seg :: before) rest
        | [] -> assert false
      in
      let (before, rest) = split [] segments in
      (match arch_dir with
       | None ->
           raise (Use_error (Printf.sprintf
             "%s: `use \"%s\"` names the reserved architecture segment `%s`, \
              but no --arch-dir was given"
             user path arch_segment))
       | Some dir ->
           let dir =
             if String.length dir > 1 && dir.[String.length dir - 1] = '/'
             then String.sub dir 0 (String.length dir - 1) else dir
           in
           let parent =
             match Filename.dirname dir with "." -> "" | d -> d in
           let prefix = String.concat "/" before in
           if prefix <> parent then
             raise (Use_error (Printf.sprintf
               "%s: `use \"%s\"` puts `%s` under %s, but --arch-dir %s \
                is a directory of %s"
               user path arch_segment
               (if prefix = "" then "the working directory" else prefix)
               dir parent));
           String.concat "/" (dir :: rest))
  | _ ->
      raise (Use_error (Printf.sprintf
        "%s: `use \"%s\"` names the reserved architecture segment `%s` \
         more than once"
        user path arch_segment))

(* resolve ~parse_file ~prescan entry_paths: the full DFS closure
   described above. parse_file/prescan are dependency-injected (rather
   than doing file I/O directly in this module) so the ordering algorithm
   itself is unit-testable against an in-memory fake filesystem, without
   needing real files on disk -- see test_takibi.ml's use_resolver_tests. *)
let resolve
    ?(arch_dir : string option)
    ~(parse_file : string -> Ast.toplevel list)
    ~(prescan : string -> string list)
    (entry_paths : string list)
    : (string * Ast.toplevel list) list =
  let visited = Hashtbl.create 16 in
  let in_progress = Hashtbl.create 16 in
  let order = ref [] in
  let rec visit ?user path =
    let source_loc = { Lexing.dummy_pos with Lexing.pos_fname = path } in
    if Ast.source_file_of_loc source_loc = Ast.builtin_region_file then
      raise (Types.TypeError (source_loc,
        "source file name is reserved for compiler-generated region authorities"));
    if Hashtbl.mem visited path || Hashtbl.mem in_progress path then ()
    else begin
      Hashtbl.add in_progress path ();
      (* GitHub issue #1841: a path that cannot be read (most often an
         `@` file the selected --arch-dir does not provide yet) is a
         Use_error naming the file that wrote the `use`, not an uncaught
         Sys_error from the reader. *)
      let uses =
        try prescan path with Sys_error msg ->
          raise (Use_error (match user with
            | Some u -> Printf.sprintf "%s: `use` names %s, which cannot be read: %s"
                          u path msg
            | None -> Printf.sprintf "cannot read %s: %s" path msg))
      in
      List.iter (visit ~user:path)
        (List.map (rewrite_arch_path ~arch_dir ~user:path) uses);
      let items = parse_file path in
      check_uses_are_leading ~scanned:(List.length uses) items;
      Hashtbl.remove in_progress path;
      Hashtbl.add visited path ();
      order := (path, items) :: !order
    end
  in
  List.iter (fun p -> visit p) entry_paths;
  List.rev !order

(* GitHub issue #306: `resolve` above already computes the exact, ordered
   `use` closure a Make target actually depends on -- this renders that
   closure as a single gcc -MMD/-MF-style depfile line (`<output>: <dep1>
   <dep2> ...\n`) for the Makefile to `-include`. Kept as a pure
   string-building function, separate from `write_depfile`'s file I/O, so
   it is unit-testable the same dependency-injected way `resolve` itself
   is (see this file's own header comment and test_takibi.ml's
   `use_resolver_tests`). *)
(* GitHub issue #549: then one empty rule per prerequisite, as gcc's -MP
   adds. Without them a prerequisite that has been deleted is, to make, a
   target with no rule to build it, and every existing tree stopped with
   "No rule to make target" until `make clean` -- which is what happened
   after 94f1c36 removed a used file. With them a deleted prerequisite is
   simply out of date, and the rebuild that follows writes a depfile that
   no longer names it. *)
let depfile_contents ?(policy = []) (output : string) (deps : string list)
    : string =
  let buf = Buffer.create 256 in
  Buffer.add_string buf output;
  Buffer.add_char buf ':';
  List.iter (fun dep -> Buffer.add_char buf ' '; Buffer.add_string buf dep) deps;
  Buffer.add_char buf '\n';
  if policy <> [] then begin
    Buffer.add_string buf output;
    Buffer.add_char buf ':';
    List.iter (fun dep -> Buffer.add_char buf ' '; Buffer.add_string buf dep)
      policy;
    Buffer.add_char buf '\n'
  end;
  List.iter (fun dep ->
    Buffer.add_char buf '\n';
    Buffer.add_string buf dep;
    Buffer.add_string buf ":\n") (deps @ policy);
  Buffer.contents buf

(* GitHub issue #1214: the prerequisites a compile reads besides its `use`
   closure -- the policy files named by --device-semantics-file,
   --raw-mint-file and --require-execution-model. Each is a real input: a
   device-semantics file's protocols are checked and its rows change what
   another file may do, so a change to one alone must rebuild every object
   that named it (the QEMU kernel was left stale by an edit to
   usb_xhci_rings.tkb, which only the RPi5 kernel compiles). They go on a
   rule line of their own, after the closure's: the first line stays the
   compiled set, which build checks read as such
   (scripts/measure_trusted_base.py, inventory_kernel_globals.py), and Make
   merges the two. In the order given; a file in the closure, or named
   twice, is listed once. *)
let policy_inputs ~(closure : string list) ~(policy_files : string list)
    : string list =
  List.fold_left (fun deps file ->
    if List.mem file deps || List.mem file closure then deps
    else deps @ [file]) [] policy_files

let write_depfile ?(policy = []) (path : string) (output : string)
    (deps : string list) : unit =
  let chan = open_out path in
  output_string chan (depfile_contents ~policy output deps);
  close_out chan
