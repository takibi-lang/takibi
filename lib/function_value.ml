(* GitHub issues #2236, #2259, #2195, #1745: the contract of a function that
   is not called by its name.

   A function type holds the parameter types, the result type and an effect
   row. A declaration says more, and every rule that reads the rest looks the
   callee up by name, so a call through a value is checked against nothing.
   This module is the one place that says, for each part of a declaration,
   whether a caller must obey it ([demand]). A function with a demand may not
   be used where the demand is not checked ([lost]).

   Nothing here has a default. The record patterns name every field, and
   warning 9 is an error in this file, so a new field of [Ast.func] or of
   [Init_state.clause] does not compile until it is classified; the matches
   have no wildcard over a constructor list, and [Effect_rules.as_value] is a
   required field of every effect. *)
[@@@ocaml.warnerror "+9"]
[@@@ocaml.warnerror "+4"]

type demand =
  | Where_clause
  | Requires_init
  | Borrows_clause
  | Static_relation of string   (* the static argument, as written *)
  | Owner_relation of string    (* one stated by `borrow Owner[...]` alone *)
  | Tracked_parameter of string
  | Borrowed_owner of string    (* a tracked `borrow` parameter *)
  | Tracked_result
  | Effect_word of string * string   (* the word and its reason *)

(* How a function is reached without a checked direct call. *)
type use =
  | Function_value       (* any function type: local, argument, field, table *)
  | Scoped_callback      (* SPEC "Named synchronous borrowed callbacks" *)
  | External_entry       (* --external-entry *)
  | Entry_hook           (* vector_table, exception_entry, exception_restore *)

(* A scoped callback parameter is the one function type that writes `borrow`
   for an indexed owner. Its targets are compared with it, the indices of the
   owners included; an index of any other parameter is not. Code outside
   Takibi is trusted for the ownership and the masking it takes part in, as
   it is for an `extern fn`; a relation between arguments or the state of
   memory is a premise of the checked body and is not trusted silently. *)
let lost use demand = match use, demand with
  | Function_value, _ -> true
  | Scoped_callback, (Borrowed_owner _ | Owner_relation _) -> false
  | Scoped_callback, (Where_clause | Requires_init | Borrows_clause
      | Static_relation _ | Tracked_parameter _ | Tracked_result
      | Effect_word _) -> true
  | (External_entry | Entry_hook),
    (Where_clause | Requires_init | Static_relation _ | Owner_relation _) -> true
  | (External_entry | Entry_hook),
    (Borrows_clause | Tracked_parameter _ | Borrowed_owner _ | Tracked_result
      | Effect_word _) -> false

let describe = function
  | Where_clause -> "its 'where' clause"
  | Requires_init -> "its 'requires' clause"
  | Borrows_clause -> "its 'borrows' contract"
  | Static_relation arg | Owner_relation arg ->
      Printf.sprintf "the relation that '@ %s' states between its arguments" arg
  | Tracked_parameter name ->
      Printf.sprintf "whether parameter '%s' consumes or borrows its tracked value" name
  | Borrowed_owner name ->
      Printf.sprintf "that parameter '%s' borrows a tracked value" name
  | Tracked_result -> "that its result must be handled"
  | Effect_word (word, reason) -> Printf.sprintf "the word '%s' (%s)" word reason

(* The static arguments that a parameter type states, outermost first. A name
   bound inside the type (`exists n`) relates nothing outside it. *)
let rec statics bound (ty : Ast.type_expr) : Ast.static_arg list =
  let free = List.filter (function
    | Ast.StaticName n -> not (List.mem n bound)
    | Ast.StaticGlobal _ | Ast.StaticInt _ | Ast.StaticEnum _
    | Ast.StaticAdd _ | Ast.StaticSub _ | Ast.StaticMul _ -> true) in
  match ty with
  | Ast.TypeSingleton (t, arg) -> free [arg] @ statics bound t
  | Ast.TypeView (_, args) | Ast.TypeIndexed (_, args) -> free args
  | Ast.TypeVariant (_, args, payloads) ->
      free args @ List.concat_map (statics bound) payloads
  | Ast.TypeExists (n, _, t) [@catch_all "a sort is an integer or an enum"] -> statics (n :: bound) t
  | Ast.TypeTuple ts -> List.concat_map (statics bound) ts
  (* A parameter that is itself a function type names no static of this one. *)
  | Ast.TypeFn _ [@catch_all "its arguments are its own"] -> []
  | Ast.TypePtr t | Ast.TypeIo t | Ast.TypeArray (t, _) | Ast.TypeSlice (t, _, _)
  | Ast.TypeRefined (_, _, t, _) | Ast.TypeMultiple (_, t)
  | Ast.TypeBorrow t | Ast.TypeBorrowMut t | Ast.TypeSink t
  | Ast.TypeRef t | Ast.TypeRefMut t | Ast.TypeAlignedPtr (_, t)
  | Ast.TypeArraySym (t, _) | Ast.TypeSliceSym (t, _) -> statics bound t
  | Ast.TypeGenericInst (_, ts) -> List.concat_map (statics bound) ts
  | Ast.TypeBool | Ast.TypeI8 | Ast.TypeI16 | Ast.TypeI32 | Ast.TypeI64
  | Ast.TypeU8 | Ast.TypeU16 | Ast.TypeU32 | Ast.TypeU64
  | Ast.TypeU16Be | Ast.TypeU32Be | Ast.TypeSrcLoc | Ast.TypeIsize
  | Ast.TypeUsize | Ast.TypeVoid | Ast.TypeNamed _ | Ast.TypeKind
  | Ast.TypeIntLit _ -> []

let rec static_text = function
  | Ast.StaticName n -> n
  | Ast.StaticGlobal (n, _) -> "&" ^ n
  | Ast.StaticInt n -> string_of_int n
  | Ast.StaticEnum (e, c) -> e ^ "::" ^ c
  | Ast.StaticAdd (a, b) -> static_text a ^ " + " ^ static_text b
  | Ast.StaticSub (a, b) -> static_text a ^ " - " ^ static_text b
  | Ast.StaticMul (a, b) -> static_text a ^ " * " ^ static_text b

(* The one parameter form that a scoped callback type writes with its indices.
   Any other form is a relation or a mode that the type cannot write. *)
let is_borrowed_owner ty = match[@ocaml.warning "-4"] ty with
  | Ast.TypeBorrow (Ast.TypeIndexed _) -> true
  | _ [@catch_all "the one form; every other one is a demand"] -> false

(* A name written once accepts any argument. A name written twice, a constant
   and an expression each exclude some. *)
let static_demands params =
  let all = List.concat_map (fun (_, ty) -> match ty with
    | None -> []
    | Some ty -> List.map (fun arg -> (arg, is_borrowed_owner ty)) (statics [] ty))
    params in
  let relation arg by_owners =
    if by_owners then Owner_relation (static_text arg)
    else Static_relation (static_text arg) in
  let rec go seen = function
    | [] -> []
    | ((Ast.StaticName n as arg), owner) :: rest ->
        (match List.assoc_opt n seen with
         | Some earlier ->
             let both = earlier && owner in
             relation arg both :: go ((n, both) :: seen) rest
         | None -> go ((n, owner) :: seen) rest)
    | ((Ast.StaticGlobal _ | Ast.StaticInt _ | Ast.StaticEnum _ | Ast.StaticAdd _
       | Ast.StaticSub _ | Ast.StaticMul _) as arg, owner) :: rest ->
        relation arg owner :: go seen rest in
  go [] all

(* [tracked] is the checker's own test: affine, linear or must-use. *)
let signature_demands ~tracked params ret =
  static_demands params
  @ List.concat_map (fun (name, ty) -> match ty with
      | None -> []
      | Some ty when not (tracked ty) -> []
      | Some ty when is_borrowed_owner ty -> [Borrowed_owner name]
      | Some _ -> [Tracked_parameter name]) params
  @ (match ret with
     | Some ty when tracked ty -> [Tracked_result]
     | Some _ | None -> [])

let effect_demands effects =
  List.concat_map (fun word -> match Effect_rules.find word with
    | None when Effect_rules.dropped word -> []
    | None -> [Effect_word (word, "an unknown word")]
    | Some rule ->
        (match rule.Effect_rules.as_value with
         | Effect_rules.Carried | Effect_rules.Body_only _ -> []
         | Effect_rules.Refused reason -> [Effect_word (word, reason)]))
    (Option.value effects ~default:[])

let clause_demands { Init_state.requires; body = _; cloc = _ } =
  (* `ensures` is a promise: a caller through a value does not get it. *)
  if requires then [Requires_init] else []

let demands ~tracked (f : Ast.func) =
  let { Ast.name = _; params; ret_type; effects; body = _;
        is_inline = _; is_noinline = _;
        (* The name is private; handing the function out is the file's choice. *)
        is_private = _;
        (* The function type carries it ([Ast.row_unsafe]). A caller outside
           Takibi is trusted to uphold the condition, as it is for what an
           `extern fn` does. *)
        is_unsafe = _;
        where_clauses; borrow_contract;
        (* Also the key of the clauses that the parser keeps outside the
           record. The `borrow init` / `borrow uninit` qualifiers are kept
           there too: without them the argument is judged as an ordinary
           borrow, which must be initialized before the call. *)
        def_loc } = f in
  (if where_clauses = [] then [] else [Where_clause])
  @ List.concat_map clause_demands (Init_state.contracts_of def_loc)
  @ (match borrow_contract with
     | None -> []
     | Some { Ast.borrow_inputs = _; borrow_outputs = _ } -> [Borrows_clause])
  @ signature_demands ~tracked params ret_type
  @ effect_demands effects

let extern_demands ~tracked params ret effects =
  signature_demands ~tracked params ret @ effect_demands effects

let first_lost use demands = List.find_opt (lost use) demands
