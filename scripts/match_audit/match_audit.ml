(* Lists the arms of the compiler's own matches that answer for a form that
   nobody named (GitHub issue #2450).

     usage: match_audit.exe FILE.cmt ...

   OCaml writes a .cmt file for each module: the program after type checking,
   so every pattern carries its type and its place in the source. This reads
   them and prints one line for each finding, tab separated:

     kind  file  line  what  reason

   catch-all   an arm that names no constructor of a watched type and has no
               guard, in a match where another arm that can meet the same
               value names one. A new constructor goes to this arm in silence.
               [what] is the watched type.
   dropped     a `_` in a pattern on a constructor of Ast.type_expr or Types.ty
               that stands for a part which holds a type, or for all parts
               with such a one among them. [what] is the constructor.
   unused      a [@catch_all] at a pattern that has neither of the two.
   no-reason   a [@catch_all] without a text.

   Not seen: an `if` that compares types, a guard that is always true, and an
   arm such as `(TypePtr _, _)`, which names a constructor in one column and
   takes anything in the other.

   [reason] is the text of the [@catch_all "why"] in the arm's pattern, or
   empty. The verdict on the counts is scripts/buildcheck_compiler_matches.py. *)
open Typedtree

(* A type is watched when one of these modules declares it: the source tree
   with its types, the checker's types, and the common IR. *)
let watched_modules = ["Ast"; "Types"; "Ir"]
let type_types = ["Ast.type_expr"; "Types.ty"]

let current_module = ref ""

(* Takibi__Ast is Ast. *)
let short name =
  match String.rindex_opt name '_' with
  | Some i when i > 0 && name.[i - 1] = '_' ->
      String.sub name (i + 1) (String.length name - i - 1)
  | _ -> name

(* "Ast.type_expr", however the path was written: Takibi.Ast, Takibi__Ast,
   or no module inside ast.ml itself. *)
let type_name path =
  match path with
  | Path.Pident id when Ident.is_predef id -> Ident.name id
  | Path.Pident id -> !current_module ^ "." ^ Ident.name id
  | Path.Pdot (parent, name) -> short (Path.last parent) ^ "." ^ name
  | _ -> Path.last path

let watched name =
  List.exists (fun m -> String.starts_with ~prefix:(m ^ ".") name) watched_modules

let result_name (c : Data_types.constructor_description) =
  match Types.get_desc c.cstr_res with
  | Types.Tconstr (path, _, _) -> type_name path
  | _ -> ""

let rec holds_type ty =
  match Types.get_desc ty with
  | Types.Tconstr (path, args, _) ->
      List.mem (type_name path) type_types || List.exists holds_type args
  | Types.Ttuple parts -> List.exists (fun (_, part) -> holds_type part) parts
  | _ -> false

(* What a pattern can match, without the names it binds. *)
type shape =
  | Any
  | Or of shape * shape
  | Node of { key : string; watched : string option; parts : (string * shape) list }

let numbered parts = List.mapi (fun i part -> (string_of_int i, part)) parts

let rec shape : type k. k general_pattern -> shape = fun p ->
  match p.pat_desc with
  | Tpat_any | Tpat_var _ -> Any
  | Tpat_alias (inner, _, _, _, _) -> shape inner
  | Tpat_or (a, b, _) -> Or (shape a, shape b)
  | Tpat_value v -> shape (v :> value general_pattern)
  | Tpat_exception e -> Node { key = "exception"; watched = None; parts = numbered [shape e] }
  | Tpat_construct (_, c, args, _) ->
      let name = result_name c in
      let choice = c.cstr_consts + c.cstr_nonconsts > 1 in
      Node { key = c.cstr_name;
             watched = if choice && watched name then Some name else None;
             parts = numbered (List.map shape args) }
  | Tpat_tuple parts ->
      Node { key = "tuple"; watched = None;
             parts = numbered (List.map (fun (_, part) -> shape part) parts) }
  | Tpat_record (fields, _) ->
      Node { key = "record"; watched = None;
             parts = List.map (fun (_, (l : Data_types.label_description), part) ->
               (l.lbl_name, shape part)) fields }
  | Tpat_constant c ->
      Node { key = Printpat.pretty_const c;
             watched = None; parts = [] }
  | Tpat_variant (label, arg, _) ->
      Node { key = "`" ^ label; watched = None;
             parts = numbered (List.map shape (Option.to_list arg)) }
  | Tpat_array (_, parts) ->
      Node { key = Printf.sprintf "array%d" (List.length parts); watched = None;
             parts = numbered (List.map shape parts) }
  | Tpat_lazy inner -> shape inner

(* A record pattern may leave fields out: those match anything. *)
let paired a b =
  let part name parts = Option.value ~default:Any (List.assoc_opt name parts) in
  let names = List.sort_uniq compare (List.map fst a @ List.map fst b) in
  List.map (fun name -> (part name a, part name b)) names

let rec meet a b =
  match a, b with
  | Any, _ | _, Any -> true
  | Or (x, y), other | other, Or (x, y) -> meet x other || meet y other
  | Node a, Node b ->
      a.key = b.key && List.for_all (fun (x, y) -> meet x y) (paired a.parts b.parts)

let rec first_watched = function
  | Any -> None
  | Or (a, b) ->
      (match first_watched a with Some _ as found -> found | None -> first_watched b)
  | Node { watched = Some _ as found; _ } -> found
  | Node { parts; _ } -> List.find_map (fun (_, part) -> first_watched part) parts

(* The watched type that [b] names where [a] takes anything. *)
let rec swallows a b =
  match a, b with
  | Any, _ -> first_watched b
  | Or (x, y), _ ->
      (match swallows x b with Some _ as found -> found | None -> swallows y b)
  | Node _, Any -> None
  | Node _, Or (x, y) ->
      (match swallows a x with Some _ as found -> found | None -> swallows a y)
  | Node na, Node nb ->
      if meet a b then
        List.find_map (fun (x, y) -> swallows x y) (paired na.parts nb.parts)
      else None

let rec alternatives = function
  | Or (a, b) -> alternatives a @ alternatives b
  | (Any | Node _) as one -> [one]

let print kind (loc : Location.t) what reason =
  let start = loc.loc_start in
  Printf.printf "%s\t%s\t%d\t%s\t%s\n" kind start.pos_fname start.pos_lnum what
    (String.map (function '\t' | '\n' -> ' ' | c -> c) reason)

let is_mark (a : Parsetree.attribute) = a.attr_name.txt = "catch_all"

let reason_of (a : Parsetree.attribute) =
  match a.attr_payload with
  | PStr [{ pstr_desc = Pstr_eval
      ({ pexp_desc = Pexp_constant { pconst_desc = Pconst_string (text, _, _); _ }; _ }, _);
      _ }] when String.trim text <> "" -> Some text
  | _ -> None

let marks : type k. k general_pattern -> Parsetree.attribute list = fun pattern ->
  let found = ref [] in
  let add attributes = found := List.filter is_mark attributes @ !found in
  let pat : type k. Tast_iterator.iterator -> k general_pattern -> unit = fun self p ->
    add p.pat_attributes;
    List.iter (fun (_, _, attributes) -> add attributes) p.pat_extra;
    Tast_iterator.default_iterator.pat self p in
  let iterator = { Tast_iterator.default_iterator with pat } in
  iterator.pat iterator pattern;
  !found

(* The parts dropped inside one pattern. *)
let dropped : type k. k general_pattern -> (Location.t * string) list = fun pattern ->
  let found = ref [] in
  let pat : type k. Tast_iterator.iterator -> k general_pattern -> unit = fun self p ->
    (match p.pat_desc with
     | Tpat_construct (_, c, args, _) when List.mem (result_name c) type_types ->
         (* The type checker writes the one `_` of `TypeFn _` once for each
            part, all at one place: that is one finding. *)
         List.iter2 (fun declared arg ->
           match arg.pat_desc with
           | Tpat_any when holds_type declared
                           && not (List.mem_assoc arg.pat_loc !found) ->
               found := (arg.pat_loc, c.cstr_name) :: !found
           | _ -> ())
           c.cstr_args args
     | _ -> ());
    Tast_iterator.default_iterator.pat self p in
  let iterator = { Tast_iterator.default_iterator with pat } in
  iterator.pat iterator pattern;
  List.rev !found

(* One pattern with its marks: an arm, a parameter, or the left of a `let`. *)
let report : type k. k general_pattern -> string option -> unit = fun pattern catches ->
  let marks = marks pattern and dropped = dropped pattern in
  let reason = Option.value ~default:"" (List.find_map reason_of marks) in
  List.iter (fun mark ->
    if reason_of mark = None then print "no-reason" pattern.pat_loc "" "") marks;
  if marks <> [] && catches = None && dropped = [] then
    print "unused" pattern.pat_loc "" reason;
  Option.iter (fun what -> print "catch-all" pattern.pat_loc what reason) catches;
  List.iter (fun (loc, what) -> print "dropped" loc what reason) dropped

let arms : type k. k case list -> unit = fun cases ->
  let shapes = List.mapi (fun i case -> (i, shape case.c_lhs)) cases in
  List.iteri (fun i case ->
    let mine = List.assoc i shapes in
    let catches =
      if case.c_guard <> None then None
      else List.find_map (fun alternative ->
        if first_watched alternative <> None then None
        else List.find_map (fun (j, other) ->
          if i = j then None else swallows alternative other) shapes)
        (alternatives mine) in
    report case.c_lhs catches) cases

let iterator =
  let default = Tast_iterator.default_iterator in
  let expr self e =
    (match e.exp_desc with
     | Texp_match (_, cases, effects, _) -> arms cases; arms effects
     | Texp_try (_, cases, effects) -> arms cases; arms effects
     | Texp_function (params, body) ->
         List.iter (fun param -> match param.fp_kind with
           | Tparam_pat p | Tparam_optional_default (p, _) -> report p None) params;
         (match body with
          | Tfunction_cases { cases; _ } -> arms cases
          | Tfunction_body _ -> ())
     | Texp_letop { body; _ } -> arms [body]
     | _ -> ());
    default.expr self e in
  let value_binding self b = report b.vb_pat None; default.value_binding self b in
  { default with expr; value_binding }

let () =
  let files = List.tl (Array.to_list Sys.argv) in
  if files = [] then (prerr_endline "usage: match_audit.exe FILE.cmt ..."; exit 2);
  List.iter (fun file ->
    let cmt = Cmt_format.read_cmt file in
    let name = cmt.cmt_modname in
    current_module := short name;
    match cmt.cmt_annots with
    | Implementation structure ->
        Printf.printf "module\t%s\t0\t%s\t\n"
          (Option.value ~default:"" cmt.cmt_sourcefile) name;
        iterator.structure iterator structure
    | _ -> Printf.eprintf "match_audit: %s holds no implementation\n" file; exit 2)
    files
