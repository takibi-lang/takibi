(* GitHub issue #2866: the places where the compiler reports a compile error.

   Reads the typed trees that a build of lib/ leaves behind (.cmt), lists every
   such place, and rewrites a COPY of the sources so that each place can be
   seen to run and, where it can, be switched off. scripts/rejection_sites.py
   makes the copy and drives the measurement; this program never writes the
   checkout it is run from.

   usage: rejection_sites SOURCE_ROOT OUT.tsv FILE.cmt...

   A site is one of:
   - raise: a `raise` of an error exception;
   - call: a call of a reporting helper, a function whose whole work is to
     report (`fail loc "..."`), whose own body is then not a site;
   - list: a (location, message) pair that a pass collects to report later.

   How a site is switched off, by where it stands:
   - unit: it returns unit, so it becomes `()`;
   - branch: it is a branch of an `if` with both branches, so the condition is
     forced to take the other one;
   - arm: it is a whole match arm and a catch-all arm follows, so the arm's
     guard fails;
   - message: a collected message, which the probe then marks as dropped;
   - none: a value is needed here and nothing else can give it. *)

open Typedtree

(* Exceptions that steer the compiler and report nothing to its user. *)
let control_exceptions =
  [ "Exit"; "Not_found"; "End_of_file"; "Exit_program"; "Overflow";
    "Too_large" ]

let module_name path =
  let base = Path.name path in
  match List.rev (String.split_on_char '.' base) with
  | last :: _ ->
      let prefix = "Takibi__" in
      let n = String.length prefix in
      if String.length last > n && String.sub last 0 n = prefix
      then String.sub last n (String.length last - n) else last
  | [] -> base

type unit_info = {
  name : string;           (* the module, capitalized *)
  source : string;         (* lib/x.ml *)
  structure : structure;
}

let read_unit file =
  let info = Cmt_format.read_cmt file in
  match info.cmt_annots, info.cmt_sourcefile with
  | Cmt_format.Implementation structure, Some source ->
      let name = info.cmt_modname in
      let prefix = "Takibi__" in
      let n = String.length prefix in
      let name =
        if String.length name > n && String.sub name 0 n = prefix
        then String.sub name n (String.length name - n) else name in
      (* A preprocessed or generated module names its build copy. *)
      let source = Filename.basename source in
      let source =
        if Filename.check_suffix source ".pp.ml"
        then Filename.chop_suffix source ".pp.ml" ^ ".ml" else source in
      Some { name; source = "lib/" ^ source; structure }
  | _ -> None

(* -- What a report looks like ------------------------------------------- *)

let stdlib_name (e : expression) =
  match e.exp_desc with
  | Texp_ident (path, _, _) ->
      (match path with
       | Path.Pdot (Path.Pident m, n) when Ident.name m = "Stdlib" -> Some n
       | Path.Pdot (Path.Pdot (Path.Pident m, sub), n)
         when Ident.name m = "Stdlib" -> Some (sub ^ "." ^ n)
       | _ -> None)
  | _ -> None

let args_of args =
  List.filter_map (function
    | _, Arg a -> Some a
    | _, Omitted () -> None) args

(* The error exception that [e] raises, if [e] is such a raise. *)
let raised (e : expression) =
  let of_arg (a : expression) =
    match a.exp_desc with
    | Texp_construct (_, cstr, _) ->
        if List.mem cstr.cstr_name control_exceptions then None
        else Some cstr.cstr_name
    | _ -> None in
  match e.exp_desc with
  | Texp_apply (f, args) ->
      (match stdlib_name f, args_of args with
       | Some ("raise" | "raise_notrace"), [ a ] -> of_arg a
       | Some "@@", [ r; a ] ->
           (match stdlib_name r with
            | Some ("raise" | "raise_notrace") -> of_arg a
            | _ -> None)
       | Some "failwith", [ _ ] -> Some "failwith"
       | Some "invalid_arg", [ _ ] -> Some "invalid_arg"
       | _ -> None)
  | _ -> None

(* `errors := (...) :: !errors` *)
let appends_error (e : expression) =
  match e.exp_desc with
  | Texp_apply (f, args) when stdlib_name f = Some ":=" ->
      (match args_of args with
       | [ { exp_desc = Texp_ident (path, _, _); _ };
           { exp_desc = Texp_construct (_, cstr, _); _ } ] ->
           cstr.cstr_name = "::"
           && (let n = String.lowercase_ascii (Path.last path) in
               let rec has i =
                 i + 5 <= String.length n
                 && (String.sub n i 5 = "error" || has (i + 1)) in
               has 0)
       | _ -> false)
  | _ -> false

(* -- Reporting helpers --------------------------------------------------- *)

(* [file ^ unique name] for every binding, and [Module.name] for the top-level
   ones, mapped to whether it is a reporting helper. *)
let helpers : (string, unit) Hashtbl.t = Hashtbl.create 64

let local_key source id = source ^ "#" ^ Ident.unique_name id

let helper_of source (f : expression) =
  match f.exp_desc with
  | Texp_ident (Path.Pident id, _, _) ->
      if Hashtbl.mem helpers (local_key source id) then Some (Ident.name id)
      else None
  | Texp_ident ((Path.Pdot (m, n) as p), _, _) ->
      if Hashtbl.mem helpers (module_name m ^ "." ^ n)
      then Some (Path.name p) else None
  | _ -> None

let calls_helper source (e : expression) =
  match e.exp_desc with
  | Texp_apply (f, args) ->
      (match helper_of source f with
       | Some n -> Some n
       | None ->
           (match stdlib_name f, args_of args with
            | Some "@@", [ g; _ ] -> helper_of source g
            | _ -> None))
  | _ -> None

let formats (f : expression) =
  match stdlib_name f with
  | Some ("Printf.ksprintf" | "Format.kasprintf" | "Format.kdprintf") -> true
  | _ -> false

let rec only_reports source (e : expression) =
  raised e <> None || appends_error e || calls_helper source e <> None
  || match e.exp_desc with
     | Texp_let (_, _, body) -> only_reports source body
     | Texp_sequence (_, body) -> only_reports source body
     | Texp_ifthenelse (c, t, None) -> fault_guard c && only_reports source t
     | Texp_function (_, Tfunction_body body) -> only_reports source body
     | Texp_apply (f, args) when formats f ->
         (match args_of args with
          | { exp_desc = Texp_function (_, Tfunction_body body); _ } :: _ ->
              only_reports source body
          | _ -> false)
     | _ -> false

(* `not !fault_...`, the compiler's own switch for its controls. *)
and fault_guard (c : expression) =
  match c.exp_desc with
  | Texp_apply (f, args) when stdlib_name f = Some "not" ->
      (match args_of args with
       | [ { exp_desc = Texp_apply (bang, inner); _ } ]
         when stdlib_name bang = Some "!" ->
           (match args_of inner with
            | [ { exp_desc = Texp_ident (p, _, _); _ } ] ->
                let n = Path.last p in
                String.length n > 6 && String.sub n 0 6 = "fault_"
            | _ -> false)
       | _ -> false)
  | _ -> false

let is_helper_body source (e : expression) =
  match e.exp_desc with
  | Texp_function (_, Tfunction_body body) -> only_reports source body
  | Texp_apply (f, args) when formats f ->
      (match args_of args with
       | { exp_desc = Texp_function (_, Tfunction_body body); _ } :: _ ->
           only_reports source body
       | _ -> false)
  | _ -> false

let bound_ident (vb : value_binding) =
  match vb.vb_pat.pat_desc with
  | Tpat_var (id, _, _) -> Some id
  | _ -> None

let iter_bindings (unit : unit_info) f =
  let toplevel = Hashtbl.create 64 in
  List.iter (fun (item : structure_item) ->
    match item.str_desc with
    | Tstr_value (_, vbs) ->
        List.iter (fun vb -> Option.iter (fun id ->
          Hashtbl.replace toplevel (Ident.unique_name id) ()) (bound_ident vb)) vbs
    | _ -> ()) unit.structure.str_items;
  let value_binding sub (vb : value_binding) =
    Option.iter (fun id ->
      f id (Hashtbl.mem toplevel (Ident.unique_name id)) vb) (bound_ident vb);
    Tast_iterator.default_iterator.value_binding sub vb in
  let it = { Tast_iterator.default_iterator with value_binding } in
  it.structure it unit.structure

let find_helpers units =
  let changed = ref true in
  while !changed do
    changed := false;
    List.iter (fun unit ->
      iter_bindings unit (fun id top vb ->
        let key = local_key unit.source id in
        if not (Hashtbl.mem helpers key) && is_helper_body unit.source vb.vb_expr
        then begin
          Hashtbl.replace helpers key ();
          if top then Hashtbl.replace helpers (unit.name ^ "." ^ Ident.name id) ();
          changed := true
        end)) units
  done

(* A helper that nothing calls directly (it is passed around as a value) has no
   call to stand for it, so its own report stays a site. *)
let keep_uncalled units =
  let called = Hashtbl.create 64 in
  List.iter (fun unit ->
    let expr sub (e : expression) =
      (match e.exp_desc with
       | Texp_apply (f, args) ->
           let f = match stdlib_name f, args_of args with
             | Some "@@", [ g; _ ] -> g
             | _ -> f in
           (match f.exp_desc with
            | Texp_ident (Path.Pident id, _, _) ->
                Hashtbl.replace called (local_key unit.source id) ()
            | Texp_ident (Path.Pdot (m, n), _, _) ->
                Hashtbl.replace called (module_name m ^ "." ^ n) ()
            | _ -> ())
       | _ -> ());
      Tast_iterator.default_iterator.expr sub e in
    let it = { Tast_iterator.default_iterator with expr } in
    it.structure it unit.structure) units;
  List.iter (fun unit ->
    iter_bindings unit (fun id top _ ->
      let key = local_key unit.source id in
      let global = unit.name ^ "." ^ Ident.name id in
      if Hashtbl.mem helpers key && not (Hashtbl.mem called key)
         && not (top && Hashtbl.mem called global) then begin
        Hashtbl.remove helpers key;
        if top then Hashtbl.remove helpers global
      end)) units

(* -- Sources and edits --------------------------------------------------- *)

type source = { text : string; lines : int array (* offset of each line *) }

let load path =
  let text = In_channel.with_open_bin path In_channel.input_all in
  let starts = ref [ 0 ] in
  String.iteri (fun i c -> if c = '\n' then starts := (i + 1) :: !starts) text;
  { text; lines = Array.of_list (List.rev !starts) }

(* By line and column: a position inside menhir's output keeps both, and not
   the offset. *)
let offset src (p : Lexing.position) =
  src.lines.(p.pos_lnum - 1) + p.pos_cnum - p.pos_bol

type edit = { at : int; order : int; insert : string }

let edits : (string, edit list ref) Hashtbl.t = Hashtbl.create 64

let add_edit file edit =
  match Hashtbl.find_opt edits file with
  | Some l -> l := edit :: !l
  | None -> Hashtbl.replace edits file (ref [ edit ])

(* Around [a, b). A wider range opens first and closes last. *)
let wrap file a b prefix suffix =
  add_edit file { at = a; order = - (b - a); insert = prefix };
  add_edit file { at = b; order = b - a; insert = suffix }

let apply text list =
  let list = List.stable_sort (fun x y ->
    match compare x.at y.at with 0 -> compare x.order y.order | c -> c) list in
  let out = Buffer.create (String.length text + 4096) in
  let last = List.fold_left (fun from e ->
    Buffer.add_substring out text from (e.at - from);
    Buffer.add_string out e.insert;
    e.at) 0 list in
  Buffer.add_substring out text last (String.length text - last);
  Buffer.contents out

(* -- Sites ---------------------------------------------------------------- *)

(* What the parent of a site offers for switching it off. *)
type place =
  | Nowhere
  | Then_branch of expression   (* the condition *)
  | Else_branch of expression
  | Arm_guard of expression     (* the arm's own guard *)
  | Arm_open of Location.t      (* the arm's pattern, no guard *)

let is_unit ty =
  match Types.get_desc ty with
  | Types.Tconstr (p, [], _) -> Path.same p Predef.path_unit
  | _ -> false

let literal (e : expression) =
  let found = ref None in
  let expr sub (e : expression) =
    (match e.exp_desc with
     | Texp_constant (Asttypes.Const_string (s, _, _))
       when !found = None && String.contains s ' ' -> found := Some s
     | _ -> ());
    Tast_iterator.default_iterator.expr sub e in
  let it = { Tast_iterator.default_iterator with expr } in
  it.expr it e;
  !found

let one_line s =
  let s = String.map (function '\n' | '\t' -> ' ' | c -> c) s in
  let b = Buffer.create 64 in
  String.iteri (fun i c ->
    if not (c = ' ' && i > 0 && s.[i - 1] = ' ') && c <> '\\' then
      Buffer.add_char b c) s;
  let s = Buffer.contents b in
  if String.length s > 150 then String.sub s 0 150 else s

let catch_all (type k) (p : k general_pattern) =
  let rec go : type k. k general_pattern -> bool = fun p ->
    match p.pat_desc with
    | Tpat_any -> true
    | Tpat_var _ -> true
    | Tpat_value v -> go (v :> pattern)
    | Tpat_alias (p, _, _, _, _) -> go p
    | _ -> false in
  go p

let next = ref 0

let position_type (e : expression) =
  let s = Format.asprintf "%a" Printtyp.type_expr e.exp_type in
  Filename.check_suffix s "loc" || Filename.check_suffix s "position"

let string_type (e : expression) =
  match Types.get_desc e.exp_type with
  | Types.Tconstr (p, [], _) -> Path.same p Predef.path_string
  | _ -> false

let message_pair (e : expression) =
  match e.exp_desc with
  | Texp_tuple [ (_, loc); (_, msg) ]
    when position_type loc && string_type msg ->
      (match msg.exp_desc with
       | Texp_ident _ -> None
       | _ -> Some msg)
  | _ -> None

let walk root out unit =
  let src = load (Filename.concat root unit.source) in
  let enclosing = ref "" in
  let emit ~kind ~what ~(e : expression) ~mode ~text =
    let p = e.exp_loc.loc_start in
    incr next;
    Printf.fprintf out "%d\t%s\t%d\t%d\t%s\t%s\t%s\t%s\t%s\n" !next unit.source
      p.pos_lnum (p.pos_cnum - p.pos_bol) kind what mode !enclosing text;
    !next in
  (* A generated module names the file it was made from in its positions. *)
  let own (loc : Location.t) =
    not loc.loc_ghost
    && Filename.basename loc.loc_start.pos_fname = Filename.basename unit.source
  in
  let range (loc : Location.t) =
    let a = offset src loc.loc_start and b = offset src loc.loc_end in
    (* An ocamllex action keeps its braces in the position of its whole
       expression. *)
    if Filename.check_suffix unit.source ".mll" && src.text.[a] = '{' then
      let b = if src.text.[b - 1] = '}' then b else String.index_from src.text b '}' + 1 in
      a + 1, b - 1
    else a, b in
  let site ~kind ~what (e : expression) place =
    let a, b = range e.exp_loc in
    let text = one_line (match literal e with
      | Some s -> s
      | None -> String.sub src.text a (min (b - a) 150)) in
    let mode =
      if is_unit e.exp_type then "unit"
      else match place with
        | Then_branch _ | Else_branch _ -> "branch"
        | Arm_guard _ | Arm_open _ -> "arm"
        | Nowhere -> "none" in
    let n = emit ~kind ~what ~e ~mode ~text in
    let probe f = Printf.sprintf "(Rejection_probe.%s %d (fun () -> " f n in
    if mode = "unit" then wrap unit.source a b (probe "unit") "))"
    else begin
      wrap unit.source a b (probe "any") "))";
      match place with
      | Then_branch c ->
          let a, b = range c.exp_loc in
          wrap unit.source a b "((" (Printf.sprintf ") && Rejection_probe.keep %d)" n)
      | Else_branch c ->
          let a, b = range c.exp_loc in
          wrap unit.source a b "((" (Printf.sprintf ") || Rejection_probe.drop %d)" n)
      | Arm_guard g ->
          let a, b = range g.exp_loc in
          wrap unit.source a b "((" (Printf.sprintf ") && Rejection_probe.keep %d)" n)
      | Arm_open pat ->
          let _, b = range pat in
          add_edit unit.source
            { at = b; order = max_int;
              insert = Printf.sprintf " when Rejection_probe.keep %d" n }
      | Nowhere -> ()
    end in
  let place = ref Nowhere in
  let rec expr sub (e : expression) =
    let here = !place in
    place := Nowhere;
    let visit p (e : expression) = place := p; sub.Tast_iterator.expr sub e in
    let found =
      if not (own e.exp_loc) then None
      else match raised e with
        | Some x -> Some ("raise", x)
        | None ->
            (match calls_helper unit.source e with
             (* A partial application reports nothing yet. *)
             | Some n when (match Types.get_desc e.exp_type with
                            | Types.Tarrow _ -> false
                            | _ -> true) -> Some ("call", n)
             | _ -> if appends_error e then Some ("list", "append") else None) in
    match found with
    | Some ("list", _) when (match e.exp_desc with
                             | Texp_apply (_, args) ->
                                 List.exists (fun a ->
                                   match a.exp_desc with
                                   | Texp_construct (_, c, [ h; _ ])
                                     when c.cstr_name = "::" ->
                                       message_pair h <> None
                                   | _ -> false) (args_of args)
                             | _ -> false) ->
        (* The pair inside is the site. *)
        Tast_iterator.default_iterator.expr sub e
    | Some (kind, what) -> site ~kind ~what e here
    | None ->
        match message_pair e with
        | Some msg when own msg.exp_loc && own e.exp_loc ->
            let a, b = range msg.exp_loc in
            let text = one_line (match literal msg with
              | Some s -> s
              | None -> String.sub src.text a (min (b - a) 150)) in
            let n = emit ~kind:"list" ~what:"pair" ~e ~mode:"message" ~text in
            wrap unit.source a b
              (Printf.sprintf "(Rejection_probe.message %d (fun () -> " n) "))"
        | _ ->
            match e.exp_desc with
            | Texp_ifthenelse (c, t, Some f) when own c.exp_loc ->
                visit Nowhere c;
                visit (Then_branch c) t;
                visit (Else_branch c) f
            | Texp_match (scrutinee, cases, effects, _) ->
                visit Nowhere scrutinee;
                arms sub cases;
                List.iter (sub.Tast_iterator.case sub) effects
            | Texp_function (params, Tfunction_cases { cases; _ }) ->
                List.iter (fun (p : function_param) ->
                  match p.fp_kind with
                  | Tparam_optional_default (_, d) -> visit Nowhere d
                  | Tparam_pat _ -> ()) params;
                arms sub cases
            | _ -> Tast_iterator.default_iterator.expr sub e
  and arms : type k. Tast_iterator.iterator -> k case list -> unit =
    fun sub cases ->
    let last = List.length cases - 1 in
    let open_last =
      last >= 0
      && (let c = List.nth cases last in c.c_guard = None && catch_all c.c_lhs) in
    List.iteri (fun i (c : k case) ->
      Option.iter (fun g -> place := Nowhere; sub.Tast_iterator.expr sub g) c.c_guard;
      (place :=
         match c.c_guard with
         | Some g when own g.exp_loc -> Arm_guard g
         | None when open_last && i < last && own c.c_lhs.pat_loc ->
             Arm_open c.c_lhs.pat_loc
         | _ -> Nowhere);
      sub.Tast_iterator.expr sub c.c_rhs) cases in
  let value_binding sub (vb : value_binding) =
    match bound_ident vb with
    | Some id when Hashtbl.mem helpers (local_key unit.source id) ->
        (* The helper's calls are the sites. *)
        ()
    | ident ->
        let before = !enclosing in
        (match ident with
         | Some id when before = "" -> enclosing := Ident.name id
         | _ -> ());
        place := Nowhere;
        Tast_iterator.default_iterator.value_binding sub vb;
        enclosing := before in
  let it = { Tast_iterator.default_iterator with expr; value_binding } in
  it.structure it unit.structure

let () =
  match Array.to_list Sys.argv with
  | _ :: root :: tsv :: cmts ->
      let units = List.filter_map read_unit cmts in
      let units =
        List.filter (fun u ->
          Sys.file_exists (Filename.concat root u.source)
          || Filename.check_suffix u.source ".ml") units
        (* menhir's and ocamllex's output is read through the file it came
           from, which the positions name. *)
        |> List.map (fun u ->
          match u.source with
          | "lib/parser.ml" -> { u with source = "lib/parser.mly" }
          | "lib/lexer.ml" -> { u with source = "lib/lexer.mll" }
          | _ -> u)
        |> List.filter (fun u ->
          Sys.file_exists (Filename.concat root u.source))
        |> List.sort (fun a b -> compare a.source b.source) in
      find_helpers units;
      keep_uncalled units;
      Out_channel.with_open_bin tsv (fun out ->
        output_string out "id\tfile\tline\tcolumn\tkind\twhat\toff\tin\ttext\n";
        List.iter (walk root out) units);
      Hashtbl.iter (fun file list ->
        let path = Filename.concat root file in
        let text = (load path).text in
        let text = apply text !list in
        Out_channel.with_open_bin path (fun out -> output_string out text)) edits;
      Printf.printf "%d sites in %d files\n" !next (Hashtbl.length edits)
  | _ ->
      prerr_endline "usage: rejection_sites SOURCE_ROOT OUT.tsv FILE.cmt...";
      exit 2
