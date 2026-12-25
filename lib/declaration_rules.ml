(* The questions that every declaration form has to answer (GitHub issue #2452).

   Each new form used to find the same questions again: may a name stand twice,
   does a constant fit its type, is every word checked. [row] answers them for
   every form, [repeats] is the part of the answers that is data, and
   [markdown] prints the rows into DECLARATIONS.md. test/test_takibi.ml holds a
   program that is accepted, and one that is refused, for each rule.

   A new constructor of [Ast.toplevel] does not compile until [form_of] and
   [repeats] name it, a new form not until [row] has its answers, and a new
   question not until every row answers it: the two warnings below are errors. *)
[@@@ocaml.warnerror "+4+9"]

open Ast

type form =
  | Constant | Global | Function | Interface | Extern_function | Extern_symbol
  | Enum | Variant | Generic_variant
  | Struct | Indexed_struct | Generic_struct | Opaque_struct | View
  | Protocol | Vector_table | Exception_entry | Exception_restore
  | Module | Use
  (* Lists of their own inside a declaration or a function. *)
  | Lockword | Effect_row
  | Enum_arms | Variant_arms | Integer_arms | Bytes_arms | Conversion_arms
  | Contract_arms

(* Every form, in the order of the document. [row_of] refuses one that is
   missing here, so a form without its place stops the first program with it. *)
let forms = [
  Constant; Global; Function; Interface; Extern_function; Extern_symbol;
  Enum; Variant; Generic_variant;
  Struct; Indexed_struct; Generic_struct; Opaque_struct; View;
  Protocol; Vector_table; Exception_entry; Exception_restore; Module; Use;
  Lockword; Effect_row;
  Enum_arms; Variant_arms; Integer_arms; Bytes_arms; Conversion_arms;
  Contract_arms ]

type answer =
  | Rule of string       (* what is refused otherwise *)
  | Free of string       (* the answer is yes, and nothing is refused *)
  | Not_asked of string  (* why the question does not apply *)
  | Open of { rule : string; undecided : string }
      (* a rule that holds, and a part that the language has not decided *)

type row = {
  name : string;
  twice : answer;    (* may a name, key, case or value stand twice? *)
  fits : answer;     (* does each constant fit its type and meaning? *)
  each : answer;     (* if several words apply, is each one checked? *)
  request : answer;  (* does a witness name the request that it ends? *)
  inside : answer;   (* is a type followed into structs, variants, owners? *)
  order : answer;    (* does every order that SPEC allows compile? *)
}

let one_name = Rule "one declaration for a name of the program"
let no_constant = Not_asked "it holds no constant"
let one_word = Not_asked "no two words of it apply together"
let no_witness = Not_asked "only a protocol state ends on a witness"
let no_type = Not_asked "it holds no type of a value"
let below = Free "it may stand below its first use"
let arms_order = Free "the arms, and `_` or `miss` among them, stand in any order"
let one_pattern = Not_asked "an arm has one pattern, or literals that all count"
let arms_once = Rule "each pattern once, and `_` or `miss` once"

let row = function
  | Constant ->
      { name = "`const`"; twice = one_name;
        fits = Rule "the value fits the declared integer type";
        each = one_word; request = no_witness;
        inside = Not_asked "its type is an integer type";
        order = Rule "a constant that another one reads stands above it" }
  | Global ->
      { name = "global `let`"; twice = one_name;
        fits = Rule "the initializer fits the declared type";
        each = Rule "`owned_by`, `region` and `scratch` each ask for the `mut`, \
                     the type and the initializer that they need";
        request = no_witness;
        inside = Rule "a linear value is refused also inside an array";
        order = below }
  | Function ->
      { name = "`fn`";
        twice = Rule "each parameter once, and one body for a name and its parameter types";
        fits = Not_asked "a bound belongs to a type, not to the function";
        each = Not_asked "its effect words have a row of their own";
        request = no_witness;
        inside = Rule "the CPU authority is refused also inside a variant";
        order = below }
  | Interface ->
      { name = "`fn` without a body"; twice = Rule "one interface for a name";
        fits = no_constant;
        each = Rule "the implementation states every effect of the interface";
        request = no_witness;
        inside = Not_asked "its implementation is checked, and states the same types";
        order = below }
  | Extern_function ->
      { name = "`extern fn`"; twice = Rule "each parameter once, and one declaration for a name";
        fits = no_constant; each = Not_asked "its effect words have a row of their own";
        request = no_witness;
        inside = Rule "a DMA token, the CPU authority, per-CPU storage, the owner of a \
                       protected lock and an owner prefix are refused also behind a \
                       reference and inside another type";
        order = below }
  | Extern_symbol ->
      { name = "`extern symbol`"; twice = one_name; fits = no_constant;
        each = one_word; request = no_witness; inside = no_type; order = below }
  | Enum ->
      { name = "`enum`"; twice = Rule "each case, each value and `_` once";
        fits = Rule "each value, written or counted, fits the base type";
        each = one_word; request = no_witness;
        inside = Not_asked "a case has no payload";
        order = Free "the cases and `_` stand in any order" }
  | Variant ->
      { name = "`variant`";
        twice = Rule "each case, each static parameter and each name of an `exists` once";
        fits = Not_asked "the compiler numbers the cases";
        each = one_word; request = no_witness;
        inside = Rule "a borrow and a register block are refused also inside a payload";
        order = Free "the cases stand in any order, and a payload may name a later type" }
  | Generic_variant ->
      { name = "`generic variant`";
        twice = Rule "each type parameter and each case once";
        fits = no_constant; each = one_word; request = no_witness;
        inside = Rule "a type argument is held to the rules for a payload";
        order = below }
  | Struct ->
      { name = "`struct`"; twice = Rule "each field once";
        fits = Rule "an `align` is a power of two; the offsets of an `io struct` are \
                     aligned and do not overlap";
        each = Not_asked "the grammar takes one word such as `publish` or `per_cpu`";
        request = no_witness;
        inside = Rule "a linear value is refused also inside an array field";
        order = Free "the fields stand in any order, and may name a later type" }
  | Indexed_struct ->
      { name = "`affine`, `linear` or indexed `struct`";
        twice = Rule "each field and each static parameter once";
        fits = no_constant; each = one_word; request = no_witness;
        inside = Rule "the CPU authority is refused also inside an array field";
        order = below }
  | Generic_struct ->
      { name = "`generic struct`";
        twice = Rule "each parameter and each field once, and no other declaration of the name";
        fits = Rule "a value argument fits the type of its parameter";
        each = one_word; request = no_witness;
        inside = Rule "a type argument is held to the rules for a field";
        order = below }
  | Opaque_struct ->
      { name = "`opaque struct`"; twice = one_name; fits = no_constant;
        each = one_word; request = no_witness; inside = no_type; order = below }
  | View ->
      { name = "`view`"; twice = Rule "each static parameter once"; fits = no_constant;
        each = one_word; request = no_witness; inside = no_type; order = below }
  | Protocol ->
      { name = "`protocol`";
        twice = Rule "each state, action, outcome, result, property, field, parameter and \
                      argument once, and one `init` and one `model`";
        fits = Rule "the first value of a field fits its type, and `model cells` is 1 to 3";
        each = Rule "`init` is no `device` state, and a transition leaves a `device` state \
                     only with a witness";
        request = Rule "a witness names the request that its observation is about, and a \
                        new publication has a `fresh` one";
        inside = Rule "a region that reaches `P_init` is followed also inside a struct, a \
                       variant or an owner";
        order = Free "the items stand in any order" }
  | Vector_table ->
      { name = "`vector_table`"; twice = Rule "each slot once, and one table in a program";
        fits = Rule "a slot is one that the target has";
        each = Rule "each slot is given, and names a function or an extern symbol";
        request = no_witness; inside = no_type;
        order = Free "the slots stand in any order" }
  | Exception_entry ->
      { name = "`exception_entry`"; twice = Rule "each key once, and one body for the name";
        fits = Rule "`stack_guard_shift` is a bit of an address";
        each = Rule "each target has the signature of its key, and keys that need or \
                     exclude each other are checked together";
        request = no_witness; inside = no_type;
        order = Free "the keys and the fields of the frame stand in any order" }
  | Exception_restore ->
      { name = "`exception_restore`"; twice = Rule "each key once, and one body for the name";
        fits = no_constant; each = Rule "the target of `after_switch` has its signature";
        request = no_witness; inside = no_type;
        order = Free "the keys and the fields of the frame stand in any order" }
  | Module ->
      { name = "`module`"; twice = Rule "a file names its module once"; fits = no_constant;
        each = one_word; request = no_witness; inside = no_type;
        order = Not_asked "it stands alone" }
  | Use ->
      { name = "`use`"; twice = Free "a file that is named twice is read once";
        fits = no_constant; each = one_word; request = no_witness; inside = no_type;
        order = Rule "it stands above every other item" }
  | Lockword ->
      { name = "`lockword`"; twice = Rule "one in a struct";
        fits = Rule "the free and the held value differ and fit the word, and with `owner` \
                     the free value is 0";
        each = one_word;
        request = Not_asked "the owner names its lock, and a lock has no request";
        inside = Rule "the owner of a lock is refused in an `extern fn` also inside a variant";
        order = Not_asked "it is one clause of a field" }
  | Effect_row ->
      { name = "effect row `!{...}`"; twice = Rule "each word once"; fits = no_constant;
        each = Rule "each root word is checked, also beside another one";
        request = no_witness; inside = no_type;
        order = Free "the words stand in any order" }
  | Enum_arms ->
      { name = "arms on an enum"; twice = arms_once;
        fits = Not_asked "an arm names a case";
        each = one_pattern; request = no_witness; inside = no_type; order = arms_order }
  | Variant_arms ->
      { name = "arms on a variant"; twice = arms_once;
        fits = Not_asked "an arm names a case";
        each = one_pattern; request = no_witness;
        inside = Rule "`_` cannot hide a linear payload"; order = arms_order }
  | Integer_arms ->
      { name = "arms on an integer"; twice = arms_once;
        fits = Open { rule = "a literal fits the base type of the value";
                      undecided = "a literal outside the refinement of the value, as `9` for \
                                   `{0..<4 as u8}`, is accepted" };
        each = one_pattern; request = no_witness; inside = no_type; order = arms_order }
  | Bytes_arms ->
      { name = "arms on a byte slice"; twice = arms_once;
        fits = Rule "a pattern is as long as the slice is known to be";
        each = one_pattern; request = no_witness; inside = no_type; order = arms_order }
  | Conversion_arms ->
      { name = "arms of `match n as Enum`"; twice = arms_once;
        fits = Rule "each value of the enum fits the type of `n`";
        each = one_pattern; request = no_witness; inside = no_type; order = arms_order }
  | Contract_arms ->
      { name = "arms of `ensures match result`"; twice = arms_once;
        fits = Not_asked "an arm names a case";
        each = one_pattern; request = no_witness;
        inside = Not_asked "an arm states initialization, not a type"; order = arms_order }

let row_of form =
  if not (List.mem form forms) then
    invalid_arg ("Declaration_rules.forms does not list " ^ (row form).name);
  row form

let form_of = function
  | FuncDef _ -> Function
  | ConstDef _ -> Constant
  | LetDef _ -> Global
  | ExternFuncDef _ -> Extern_function
  | ExternSymbolDef _ -> Extern_symbol
  | VectorTableDef _ -> Vector_table
  | ExceptionEntryDef _ -> Exception_entry
  | ExceptionRestoreDef _ -> Exception_restore
  | StructDef _ -> Struct
  | OwnedStructDef _ -> Indexed_struct
  | GenericStructDef _ -> Generic_struct
  | ViewDef _ -> View
  | OpaqueStructDef _ -> Opaque_struct
  | EnumDef _ -> Enum
  | VariantDef _ -> Variant
  | GenericVariantDef _ -> Generic_variant
  | ProtocolDef _ -> Protocol
  | UseDef _ -> Use

let fail loc fmt = Printf.ksprintf (fun m -> raise (Types.TypeError (loc, m))) fmt

(* Names that must differ. Two entries are the same if their keys are;
   [message] is told both. *)
type entry = { key : string; label : string; at : loc }
type distinct = { entries : entry list; message : entry -> entry -> string }

(* The first entry whose key an earlier one has, with that one. *)
let repeated entries =
  let rec find seen = function
    | [] -> None
    | entry :: rest ->
        match List.find_opt (fun first -> first.key = entry.key) seen with
        | Some first -> Some (first, entry)
        | None -> find (entry :: seen) rest in
  find [] entries

let refuse_repeated { entries; message } =
  Option.iter (fun (first, again) ->
    fail again.at "%s" (message first again)) (repeated entries)

let named at message names =
  { entries = List.map (fun name -> { key = name; label = name; at }) names;
    message = fun _ again -> message again.label }

let fields_once at owner fields =
  named at (Printf.sprintf "duplicate field '%s.%s'" owner) (List.map fst fields)

let statics_once at owner params =
  named at (fun name -> Printf.sprintf "duplicate static parameter '%s' on %s" name owner)
    (List.map fst params)

let cases_once at owner cases =
  named at (Printf.sprintf "duplicate case '%s::%s'" owner) (List.map fst cases)

let params_once at owner params =
  named at (fun name -> Printf.sprintf "duplicate parameter '%s' of '%s'" name owner)
    (List.map fst params)

let keys_once at owner keys =
  named at (fun key -> Printf.sprintf "%s gives the key '%s' more than once" owner key)
    (List.map fst keys)

let enum_once name base cases locs =
  let base = Option.value base ~default:TypeU32 in
  [ { entries = List.map2 (fun (case, _) at -> { key = case; label = case; at }) cases locs;
      message = fun _ again -> Printf.sprintf "duplicate case '%s::%s'" name again.label };
    (* GitHub issue #2073: two cases of one value are one case for a match. *)
    { entries = List.concat (List.map2 (fun (case, value) at -> match value with
        | Some value -> [ { key = Exact_int.to_string value; label = case; at } ]
        | None -> []) (Const_env.enum_case_values base cases) locs);
      message = fun first again ->
        Printf.sprintf "'%s::%s' has the value %s of '%s::%s' (GitHub issue #2073)"
          name again.label again.key name first.label } ]

let protocol_once (p : protocol_decl) =
  let duplicate what name = Printf.sprintf "duplicate %s '%s'" what name in
  let each what refs = { entries = refs; message = fun _ again -> duplicate what again.label } in
  let at_ref (r : proto_ref) = { key = r.pr_name; label = r.pr_name; at = r.pr_loc } in
  let arguments what (r : proto_ref) = named r.pr_loc (duplicate what) (List.map fst r.pr_args) in
  let items f = List.concat_map f p.proto_items in
  let base = match p.proto_region with
    | _, _, base :: _ -> [ base ]
    | _, _, [] -> [] in
  let actions = items (function
    | PTransition (name, _, _, _, _, _, at) | PObserve (name, _, _, _, at) ->
        [ { key = name; label = name; at } ]
    | PState _ | PInit _ | PProperty _ | PModel _ -> []) in
  named p.proto_loc (fun name ->
      Printf.sprintf "protocol '%s' names '%s' twice before its body" p.proto_name name)
    (List.map fst p.proto_params @ base)
  :: each "state" (items (function
       | PState (r, _, _) -> [ at_ref r ]
       | PInit _ | PTransition _ | PObserve _ | PProperty _ | PModel _ -> []))
  :: each "transition or observation" actions
  :: each "observation outcome" (items (function
       | PObserve (_, _, _, outcomes, _) -> List.map (fun (r, _) -> at_ref r) outcomes
       | PState _ | PInit _ | PTransition _ | PProperty _ | PModel _ -> []))
  :: each "property" (items (function
       | PProperty (name, at) -> [ { key = name; label = name; at } ]
       | PState _ | PInit _ | PTransition _ | PObserve _ | PModel _ -> []))
  :: items (function
       | PState (r, _, fields) ->
           [ arguments "state parameter" r;
             (* The region's base is a static name of every state. *)
             named r.pr_loc (fun name -> Printf.sprintf
                 "state parameter '%s' has the name of the region's base" name)
               (base @ List.map fst r.pr_args);
             named r.pr_loc (duplicate "state field")
               (List.map (fun (field, _, _) -> field) fields) ]
       | PTransition (name, input, _, values, results, _, at) ->
           [ arguments "input parameter" input;
             each (Printf.sprintf "value argument of '%s'" name)
               (List.map (fun v -> { key = v.pv_name; label = v.pv_name; at = v.pv_loc }) values);
             (* A result without a label has the name of its state. *)
             named at (fun name -> Printf.sprintf
                 "duplicate result label '%s': label each result, as in `First(State) | \
                  Second(State)`" name)
               (List.map (fun a -> Option.value a.pa_label ~default:a.pa_state.pr_name)
                  results) ]
       | PObserve (name, subject, values, _, _) ->
           [ arguments "observed parameter" subject;
             each (Printf.sprintf "value argument of '%s'" name)
               (List.map (fun v -> { key = v.pv_name; label = v.pv_name; at = v.pv_loc }) values) ]
       | PInit _ | PProperty _ | PModel _ -> [])

(* The names of one declaration that must differ. The name of the declaration
   itself is judged with those of the whole program. *)
let repeats = function
  | FuncDef f -> [ params_once f.def_loc f.name f.params ]
  | ExternFuncDef (name, params, _, _, at) -> [ params_once at name params ]
  | StructDef (name, fields, _, _, _, at) -> [ fields_once at name fields ]
  | OwnedStructDef (name, _, params, fields, _, _, _, _, at) ->
      [ fields_once at name fields;
        statics_once at (Printf.sprintf "struct '%s'" name) params ]
  | GenericStructDef (name, params, fields, _, _, _, at) ->
      [ named at (fun p -> Printf.sprintf "duplicate parameter '%s' on struct '%s'" p name)
          (List.map fst params);
        fields_once at name fields ]
  | ViewDef (name, _, params, _, at) ->
      [ statics_once at (Printf.sprintf "view '%s'" name) params ]
  | EnumDef (name, base, cases, _, locs) -> enum_once name base cases locs.case_locs
  | VariantDef (name, params, cases, _, at) ->
      [ statics_once at (Printf.sprintf "variant '%s'" name) params;
        cases_once at name cases ]
  | GenericVariantDef (name, types, params, cases, _, at) ->
      [ named at (fun p -> Printf.sprintf "duplicate type parameter '%s' on variant '%s'" p name)
          types;
        statics_once at (Printf.sprintf "variant '%s'" name) params;
        cases_once at name cases ]
  | VectorTableDef (entries, at) ->
      [ named at (Printf.sprintf "vector_table slot %s is listed more than once")
          (List.map (fun (slot, _) -> string_of_int slot) entries) ]
  | ExceptionEntryDef (name, keys, at) ->
      [ keys_once at (Printf.sprintf "exception_entry '%s'" name) keys ]
  | ExceptionRestoreDef (name, keys, at) ->
      [ keys_once at (Printf.sprintf "exception_restore '%s'" name) keys ]
  | ProtocolDef p -> protocol_once p
  | ConstDef _ | LetDef _ | ExternSymbolDef _ | OpaqueStructDef _ | UseDef _ -> []

(* The compiler defines the symbol of an exception entry or restore, so no
   function with a body may have the name; an `extern fn` of the name is how a
   program calls it. A generic struct leaves the program before the type
   checker compares the other names. *)
let check_shared_names program =
  let bodies = Hashtbl.create 64 and types = Hashtbl.create 64 in
  let claim table name what at =
    match Hashtbl.find_opt table name with
    | Some "function" when what = "function" -> ()
    | Some first -> fail at "'%s' is already defined as %s %s" name
        (if List.mem first.[0] ['a'; 'e'; 'i'; 'o'; 'u'] then "an" else "a") first
    | None -> Hashtbl.replace table name what in
  let generic = List.filter_map (fun d -> match d with
    | GenericStructDef (name, _, _, _, _, _, _) -> Some name
    | _ [@catch_all "only a generic struct is asked about"] -> None) program in
  List.iter (fun d ->
    let any name what at =
      if List.mem name generic then claim types name what at in
    match d with
    | FuncDef f -> claim bodies f.name "function" f.def_loc; any f.name "function" f.def_loc
    | ExceptionEntryDef (name, _, at) -> claim bodies name "exception_entry" at;
        any name "exception_entry" at
    | ExceptionRestoreDef (name, _, at) -> claim bodies name "exception_restore" at;
        any name "exception_restore" at
    | GenericStructDef (name, _, _, _, _, _, at) -> any name "generic struct" at
    | ConstDef (name, _, _, at) -> any name "constant" at
    | LetDef (name, _, _, _, _, _, at) -> any name "global" at
    | ExternFuncDef (name, _, _, _, at) -> any name "function" at
    | ExternSymbolDef (name, at) -> any name "symbol" at
    | StructDef (name, _, _, _, _, at) | OwnedStructDef (name, _, _, _, _, _, _, _, at)
    | OpaqueStructDef (name, _, _, at) -> any name "struct" at
    | ViewDef (name, _, _, _, at) -> any name "view" at
    | EnumDef (name, _, _, _, locs) -> any name "enum" locs.enum_loc
    | VariantDef (name, _, _, _, at) -> any name "variant" at
    | GenericVariantDef (name, _, _, _, _, at) -> any name "generic variant" at
    | VectorTableDef _ | ProtocolDef _ | UseDef _ -> ()) program

let check_declaration d =
  ignore (row_of (form_of d));
  List.iter refuse_repeated (repeats d)

(* Run on the program as it was written, before generic declarations are
   replaced by their instances. *)
let check program =
  List.iter check_declaration program;
  check_shared_names program

(* The arms of one match: the pattern of each, and what a second one is called.
   [literal] gives the value that an integer pattern stands for. *)
let refuse_repeated_arms ~literal form at arms =
  ignore (row_of form);
  refuse_repeated {
    message = (fun _ again -> again.label);
    entries = List.concat_map (fun arm ->
      let pattern key message = { key; label = "duplicate " ^ message; at } in
      match arm with
      | ArmVariant (name, case, _, _) ->
          let pattern_name = name ^ "::" ^ case in
          [ pattern pattern_name (Printf.sprintf "match arm '%s'" pattern_name) ]
      | ArmWild _ -> [ pattern "_" "'_' wildcard match arm" ]
      | ArmMiss _ -> [ pattern "miss" "'miss' match arm" ]
      | ArmIntLit (literals, _) -> List.map (fun written ->
          pattern (Exact_int.to_string (literal written))
            (Printf.sprintf "match arm literal '%s'" (Exact_int.to_string written))) literals
      | ArmByteSliceLit (bytes, _) ->
          [ pattern ("bs" ^ bytes) (Printf.sprintf "byte-slice match arm bs%S" bytes) ]) arms }

(* The arms of `ensures match result`: a case, or None for `_`. *)
let contract_entries at cases =
  ignore (row_of Contract_arms);
  List.map (fun case ->
    let label = Option.value case ~default:"_" in
    { key = label; label; at }) cases

(* ---- DECLARATIONS.md ---- *)

let questions = [
  "Twice", "Can a name, key, case or value stand twice?", (fun r -> r.twice);
  "Fits", "Does each constant fit its type and its meaning?", (fun r -> r.fits);
  "Each word", "If several words or states apply, is each one checked?", (fun r -> r.each);
  "Request", "Does a witness name the same request as the state that it ends?",
    (fun r -> r.request);
  "Inside", "Is a type followed also inside a struct, a variant or another owner?",
    (fun r -> r.inside);
  "Order", "Does every order that SPEC allows compile?", (fun r -> r.order) ]

let markdown () =
  let b = Buffer.create 8192 in
  let p fmt = Printf.bprintf b fmt in
  p "<!-- GENERATED by takibi --generate declarations. Do not edit. -->\n\n";
  p "# Declaration rules\n\n";
  p "Every declaration form answers the same six questions. The table is \
     `lib/declaration_rules.ml`; a form without its answers does not compile. \
     For each rule `make test` holds a program that is accepted and one that is \
     refused with its file and line, and for each \"free\" a program in another \
     order.\n\n";
  List.iter (fun (short, long, _) -> p "- **%s.** %s\n" short long) questions;
  List.iter (fun form ->
    let r = row_of form in
    p "\n## %s\n\n" r.name;
    let not_asked = List.filter_map (fun (short, _, answer) -> match answer r with
      | Rule text -> p "- %s, rule: %s.\n" short text; None
      | Free text -> p "- %s, free: %s.\n" short text; None
      | Open { rule; undecided } ->
          p "- %s, rule: %s. Not decided: %s.\n" short rule undecided; None
      | Not_asked why -> Some (Printf.sprintf "%s (%s)" short why)) questions in
    if not_asked <> [] then p "- Not asked: %s.\n" (String.concat "; " not_asked)) forms;
  Buffer.contents b
