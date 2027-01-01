(* GitHub issue #2137: which types are authorities, and where the program
   makes one from nothing. Such a literal needs `unsafe { }`.

   A linear or affine type is an authority when, in this program,

   1. it is the guard of a lock: a `lock_guard_*` function returns it, its
      declaration says `guards(S.lock)`, or `guarded_ref` opens a field with it;
   2. it opens storage by its declaration: the `cpu_authority` a per-CPU
      store, MachineStopped a stopped one, the token of `owned_by(T.f, S)` a
      slot; PreemptCountZero shows Ir_per_cpu that no block is open;
   3. a protocol takes it as the evidence for a transition;
   4. a function lends memory on it: a returned pointer, reference or slice
      is tied to a parameter of the type;
   5. an `unsafe { }` uses a field of it, so its author trusted the value.

   Any other owning type says only that something has to be done, and its
   literal stays free. So does a literal of 4 that takes the authority it
   hands on: it stores one, and no function that lends on it has an `unsafe`.

   What this does not see: a value that stands beside an `unsafe` as a mere
   witness, and an address that goes into an `unsafe` through another
   function. *)

open Ir

(* In the order in which the message prefers them. *)
type reason =
  | Lock_guard of string          (* what it opens *)
  | Opens_store of string
  | Count_zero
  | Evidence of string            (* the protocol *)
  | Lends of string               (* the function *)
  | Trusted_field of { in_function : string; field : string }

type found = {
  mutable why : reason option;
  mutable passes_on : bool;  (* only [Lends], and by functions without `unsafe` *)
}

let rank = function
  | Lock_guard _ -> 0 | Opens_store _ -> 1 | Count_zero -> 2 | Evidence _ -> 3
  | Lends _ -> 4 | Trusted_field _ -> 5

(* The function as the source names it. *)
let source_name key = match String.index_opt key '$' with
  | Some i when i > 0 -> String.sub key 0 i
  | Some _ | None -> key

let reason_text = function
  | Lock_guard what -> Printf.sprintf
      "it is the guard of a lock, and whoever has one reaches %s" what
  | Opens_store what -> Printf.sprintf "it opens %s" what
  | Count_zero ->
      "it is the proof that no preempt_off block is open, on which plain \
       per-CPU fields rest"
  | Evidence protocol -> Printf.sprintf
      "protocol '%s' takes it as evidence that memory may change hands" protocol
  | Lends f -> Printf.sprintf "'%s' lends memory to whoever has one" (source_name f)
  | Trusted_field { in_function; field } -> Printf.sprintf
      "an `unsafe` in '%s' trusts its field '%s'" (source_name in_function) field

let owning_name t = match Ir_lower.shape t with
  | (TypeNamed name | TypeIndexed (name, _) | TypeView (name, _)) as t
    when Ir_lower.is_owning t -> Some name
  | _ [@catch_all "no nominal owner"] -> None

(* A file that the compiler writes: no program text can stand in it. *)
let generated (loc : Ast.loc) = String.starts_with ~prefix:"<" (Ast.source_file_of_loc loc)

let instrs (f : func) g = List.iter (fun b -> List.iter g b.instrs) f.blocks

(* The fields of owning structs whose values reach an `unsafe` of [f]. *)
let trusted_fields (f : func) add =
  let defs = Hashtbl.create 64 and stores = Hashtbl.create 16 in
  instrs f (fun i ->
    Hashtbl.replace defs i.id i.op;
    match i.op with
    | Store ({ root = Local id; path = []; _ }, _, Value v) -> Hashtbl.add stores id v
    | _ [@catch_all "stores no value in a local"] -> ());
  let seen = Hashtbl.create 16 in
  let rec from = function
    | Const _ -> ()
    | Value id when Hashtbl.mem seen id -> ()
    | Value id ->
        Hashtbl.replace seen id ();
        (match Hashtbl.find_opt defs id with
         | Some (Load (place, _, _)) -> from_place place
         | Some (Convert _ | Binary _ | Bitnot _ | Compute _ | Component _ as op) ->
             List.iter from (op_operands op)
         | Some _ [@catch_all "a new value, not one of the struct"] | None -> ())
  and from_place place =
    List.iter (function
      | Field { owner; field } when Ir_lower.is_owning (Ast.TypeNamed owner) ->
          add owner (Trusted_field { in_function = f.key; field })
      | _ [@catch_all "a step into no owning struct"] -> ()) place.path;
    match place.root with
    | Pointee pointer -> from pointer
    | Local id when place.path = [] ->
        List.iter (fun v -> from (Value v)) (Hashtbl.find_all stores id)
    | Local _ | Global _ -> () in
  (* The parts of a marked literal go into the new value; nothing is read
     through them. Else one mark would make the next type an authority. *)
  let parts = Hashtbl.create 16 in
  let rec part = function
    | Const _ -> ()
    | Value id when Hashtbl.mem parts id -> ()
    | Value id ->
        Hashtbl.replace parts id ();
        Option.iter (fun op -> List.iter part (op_operands op)) (Hashtbl.find_opt defs id) in
  instrs f (fun i -> match i.op with
    | Mint (_, operands) when i.scope <> None -> List.iter part operands
    | _ [@catch_all "no literal"] -> ());
  instrs f (fun i -> if i.scope <> None && not (Hashtbl.mem parts i.id) then match i.op with
    | Mint _ | Aggregate _ -> ()
    | _ [@catch_all "every use counts"] ->
        List.iter from (op_operands i.op);
        List.iter from_place (op_places i.op))

(* The types of the program's authorities, by name. *)
let authorities (program : program) =
  let found : (string, found) Hashtbl.t = Hashtbl.create 64 in
  let add ?(passes_on = false) name reason =
    match Hashtbl.find_opt found name with
    | None -> Hashtbl.replace found name { why = Some reason; passes_on }
    | Some f ->
        f.passes_on <- f.passes_on && passes_on;
        (match f.why with
         | Some old when rank old <= rank reason -> ()
         | Some _ | None -> f.why <- Some reason) in
  let what_the_lock_protects = "what the lock protects" in
  Hashtbl.iter (fun name _ ->
    if not (Hashtbl.mem Expr_types.guard_holders name) then
      add name (Lock_guard what_the_lock_protects)) Expr_types.lock_guards;
  Hashtbl.iter (fun name (c : Guarded_registry.clause) ->
    add name (Lock_guard (Printf.sprintf "what '%s.%s' protects" c.of_struct c.lock_field)))
    Guarded_registry.clauses;
  Hashtbl.iter (fun _ (d : Owned_by_registry.decl) ->
    add d.token (Opens_store "a slot of an `owned_by` field")) Owned_by_registry.decls;
  Hashtbl.iter (fun (record, field) -> function
    | Guarded_registry.Authorities authorities ->
        List.iter (fun (a : Guarded_registry.authority) ->
          add a.kind (Opens_store
            (Printf.sprintf "'%s.%s', which is guarded_by it" record field)))
          authorities
    | Global _ | Own_field _ -> ()) Guarded_registry.fields;
  Option.iter (fun name -> add name (Opens_store "the per-CPU stores"))
    (Per_cpu_registry.authority_name ());
  add Type_inf.stop_authority_name (Opens_store "what only a stopped machine lends");
  add Per_cpu_registry.count_zero_name Count_zero;
  let known = Ir_borrow.program_of ~changes:[] program in
  List.iter (fun (f : func) ->
    let marked = ref false in
    instrs f (fun i ->
      if i.scope <> None then marked := true;
      List.iter (fun place -> List.iter (function
        | Under (Guard { holder; lock = (Global_lock _ | Lock_place _) }) ->
            Option.iter (fun name -> add name (Lock_guard what_the_lock_protects))
              (owning_name holder.place_ty)
        | _ [@catch_all "no guard"] -> ()) place.path) (op_places i.op));
    if !marked then trusted_fields f add;
    (match Hashtbl.find_opt Expr_types.result_sources f.key with
     | Some (From { authorities = (_ :: _) as tied; _ }) when Ir_borrow.holds known f.ret ->
         let params = List.filter_map (fun (l : local) -> match l.kind with
           | Param _ -> Some l.local_ty
           | Binding | Slot -> None) f.locals in
         (* A `&` parameter names no owner. *)
         List.iter (fun n -> Option.iter (fun name ->
             add ~passes_on:(not !marked) name (Lends f.key))
           (Option.bind (List.nth_opt params n) owning_name)) tied
     | Some (From _ | No_borrow | Unknown) | None -> ());
    let types = lazy (
      let types = Hashtbl.create 64 in
      instrs f (fun i -> Option.iter (Hashtbl.replace types i.id) i.ty);
      types) in
    instrs f (fun i -> match i.op with
      | Protocol { arguments; protocol; _ } ->
          List.iter (fun o ->
            let ty = match o with
              | Const (_, ty) -> Some ty
              | Value id -> Hashtbl.find_opt (Lazy.force types) id in
            Option.iter (fun name -> add name (Evidence protocol))
              (Option.bind ty owning_name)) arguments
      | _ [@catch_all "no transition"] -> ())) program.functions;
  (* A literal that takes what it hands on makes nothing. *)
  let is name = match Hashtbl.find_opt found name with Some { why = Some _; _ } -> true | Some _ | None -> false in
  let handing_on = Hashtbl.fold (fun name f names ->
    if f.passes_on && List.exists (fun ty ->
         match owning_name ty with Some other -> other <> name && is other | None -> false)
         (Option.value ~default:[] (Hashtbl.find_opt known.structs name))
    then name :: names else names) found [] in
  List.iter (Hashtbl.remove found) handing_on;
  Hashtbl.fold (fun name f all -> match f.why with
    | Some why -> Types.StringMap.add name why all
    | None -> all) found Types.StringMap.empty

let minted = function
  | Struct_mint name | View_mint name | Cpu_mint name -> name

(* Each literal of an owning type: its type, whether it is in `unsafe`, and
   where. *)
let mints program = List.concat_map (fun (f : func) ->
  let sites = ref [] in
  instrs f (fun i -> match i.op with
    | Mint (mint, _) -> sites := (f, i, mint) :: !sites
    | _ [@catch_all "no literal of an owning type"] -> ());
  List.rev !sites) program.functions

(* The built-ins that hand out an authority on the caller's word alone: the
   claim of a region without the atomic, a byte region at any address, and a
   view into a stopped pool. *)
let trusting_builtins = [ "region_bytes_assume"; "region_of_unlocked";
                          "__region_claim_unlocked__";
                          "region_pool_inspect_unproven" ]

let is_trusting_builtin key =
  List.exists (fun name -> String.starts_with ~prefix:name key) trusting_builtins

let rec type_name t = match Ir_lower.shape t with
  | (TypeNamed n | TypeIndexed (n, _) | TypeView (n, _) | TypeVariant (n, _, _))
    [@catch_all "the list names a type by its name"] -> n
  | TypePtr t -> "*" ^ type_name t
  | TypeTuple ts -> String.concat "," (List.map type_name ts)
  | _ [@catch_all "no name"] -> "?"

(* The places of the program's text where a value of an owning type comes from
   outside the language, so no literal shows: an extern function's result, a
   built-in that takes the caller's word, a cast to a pointer to an opaque
   type, and an entry that assembly calls with one. *)
let crossings (program : program) =
  let owning t = Ir_lower.is_owning t in
  let entered = List.concat_map (function
    | Entry key -> [key]
    | Vector { target; _ } -> [target]
    | Exception_entry { parts; _ } | Exception_restore { parts; _ } ->
        List.map snd parts) program.entries in
  List.concat_map (fun (f : func) ->
    let sites = ref [] in
    let add kind loc ty =
      if not (generated loc) then
        sites := (kind, type_name ty, loc, f.key) :: !sites in
    if List.mem f.key entered || List.mem (source_name f.key) entered then
      List.iter (fun (l : local) -> match l.kind with
        | Param (Owned | Sunk) when owning l.local_ty ->
            add "entry" l.local_loc l.local_ty
        | Param _ | Binding | Slot -> ()) f.locals;
    instrs f (fun i -> match i.op, i.ty with
      | Call { callee = Extern _; _ }, Some ty when owning ty ->
          add "extern" i.loc ty
      | Call { callee = Direct body; _ }, Some ty
      | Pool { body; _ }, Some ty when is_trusting_builtin body ->
          add "builtin" i.loc ty
      | Convert { from; _ }, Some ty when owning ty && not (owning from) ->
          add "cast" i.loc ty
      | _ [@catch_all "nothing from outside"] -> ());
    List.rev !sites) program.functions

(* The functions of the program that give a value of the type, for the
   message: at most three, and not the one that has the literal. *)
let givers program name (f : func) =
  List.filter_map (fun (g : func) ->
    if g.key <> f.key && not (generated g.def_loc) && owning_name g.ret = Some name
    then Some (Printf.sprintf "'%s'" (source_name g.key)) else None) program.functions
  |> List.sort_uniq compare |> List.filteri (fun n _ -> n < 3)

let message program (f : func) mint reason =
  let name = minted mint in
  let written = match mint with
    | View_mint _ -> Printf.sprintf "unsafe { view %s[..] }" name
    | Struct_mint _ | Cpu_mint _ -> "unsafe { { ... } }" in
  let instead = match givers program name f with
    | [] -> "Take one as a parameter"
    | names -> "Call " ^ String.concat " or " names in
  Printf.sprintf
    "making a '%s' from nothing needs `unsafe`: it is an authority, because %s. \
     %s, or, where the claim is established, write `%s` and say why it holds \
     (GitHub issue #2137)" name (reason_text reason) instead written

let errors program =
  let authorities = authorities program in
  List.filter_map (fun ((f : func), i, mint) ->
    if i.scope <> None || generated i.loc then None else
      Option.map (fun reason -> (Ast.source_loc i.loc, message program f mint reason))
        (Types.StringMap.find_opt (minted mint) authorities)) (mints program)

(* The list for a reader: each authority with its reason, then each literal
   of an owning type. `unsafe` and `compiler` (generated text) make an
   authority; `free` makes none. After the literals come the [crossings]:
   `extern`, `builtin`, `cast` and `entry`. *)
let write path program =
  let authorities = authorities program in
  let one_line text = String.map (function '\n' | '\t' -> ' ' | c -> c) text in
  let rows = List.map (fun ((f : func), i, mint) ->
    let name = minted mint in
    Printf.sprintf "mint\t%s\t%s\t%s:%d:%d\t%s\n" name
      (if not (Types.StringMap.mem name authorities) then "free"
       else if generated i.loc then "compiler" else "unsafe")
      (Ast.source_file_of_loc i.loc) i.loc.Lexing.pos_lnum
      (i.loc.pos_cnum - i.loc.pos_bol + 1) (source_name f.key)) (mints program)
    @ List.map (fun (kind, name, (loc : Ast.loc), key) ->
        Printf.sprintf "mint\t%s\t%s\t%s:%d:%d\t%s\n" name kind
          (Ast.source_file_of_loc loc) loc.Lexing.pos_lnum
          (loc.pos_cnum - loc.pos_bol + 1) (source_name key))
        (crossings program) in
  Out_channel.with_open_bin path (fun out ->
    Types.StringMap.iter (fun name reason ->
      Printf.fprintf out "authority\t%s\t%s\n" name (one_line (reason_text reason))) authorities;
    List.iter (output_string out) (List.sort_uniq compare rows))
