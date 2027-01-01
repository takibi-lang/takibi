(* GitHub issue #2182: rules P1 and P2 of docs/MEMORY_MODEL.md, section 6.

   A plain field of a per-CPU element is read and written by value. Only a
   cell is borrowed, and only with `&`: an interrupt handler, or a second
   `preempt_off` inside the first, has the same element, so a borrow of plain
   data could not be exclusive. That the borrow of a cell ends with the block
   that supplied the CPU is Ir_borrow's rule for every authority.

   A plain field with `guarded_by(F)`, F a cell beside it, asks for the linear
   guard of F at each access. So a struct of cells and such fields is lent as
   a cell is, and what `guarded_ref` gives is not looked at here (P3). *)

open Ir

let rec is_cell structs t = match Ir_lower.shape t with
  | TypeNamed name when name = Atomic_spec.cell_type -> true
  | TypeNamed name ->
      (match Hashtbl.find_opt structs name with
       | Some (_ :: _ as fields) ->
           let kept (field, _) = match Guarded_registry.lock_of name field with
             | Some (Own_field _) -> true
             | Some (Global _ | Authorities _) | None -> false in
           List.for_all (fun (field, t) -> kept (field, t) || is_cell structs t) fields
       | _ -> false)
  | TypeArray (t, _) -> is_cell structs t
  | _ -> false

(* The store and the field path, for a place in this CPU's element. *)
let element (place : place) = match place.root with
  | Global store when not (under_guard place)
      && List.exists (function Under (Cpu _) -> true | _ -> false) place.path ->
      Some (store ^ "[cpu]" ^ String.concat "" (List.filter_map (function
        | Field { field; _ } -> Some ("." ^ field) | _ -> None) place.path))
  | _ -> None

let structs (program : program) =
  let structs = Hashtbl.create 256 in
  List.iter (function
    | Struct { name; fields; _ } -> Hashtbl.replace structs name fields
    | _ -> ()) program.declarations;
  structs

let borrow_errors (program : program) =
  let structs = structs program in
  let check (i : instr) kind (place : place) = match element place with
    | None -> None
    | Some _ when kind <> Exclusive && is_cell structs place.place_ty -> None
    | Some name when is_cell structs place.place_ty ->
        Some (i.loc, Printf.sprintf
          "the per-CPU cell '%s' is borrowed with `&` only: other code of this CPU \
           uses it too, so no borrow of it is exclusive" name)
    | Some name ->
        Some (i.loc, Printf.sprintf
          "the plain per-CPU field '%s' is read and written by value and cannot be \
           borrowed: an interrupt handler or a nested preempt_off has the same \
           element. Borrow a cell, or declare the field `guarded_by` a cell beside \
           it and use it through the guard" name) in
  List.concat_map (fun (f : func) -> List.concat_map (fun b ->
    List.filter_map (fun i -> match i.op with
      | Borrow (kind, _, place) | Subslice { kind; base = place; _ } -> check i kind place
      | _ -> None) b.instrs) f.blocks) program.functions

(* ---- P4: a field that an interrupt uses too ------------------------------

   An access that is not known to be masked conflicts with every access of the
   same field that an interrupt can make between its two instructions, when one
   of the two writes. Three things are worked out from the program:

   - what an interrupt reaches: the functions declared `interrupt`, the other
     parts of an exception entry whose dispatch is one, and all that they call.
     A function whose name is used as a value there counts as called, and a call
     through a value reaches every function that is used as a value anywhere;
   - which functions only masked callers enter, so that a helper needs no mask
     of its own;
   - what an interrupt reaches only with a proof that the code it interrupted
     had a preempt count of zero, so that no preempt_off block was open. An
     access there cannot fall into one. The proof is a parameter of the type
     Per_cpu_registry.count_zero_name. An interrupt that a vector takes from a
     lower exception level interrupted no kernel code at all.

   Neither a mask nor that proof stops an `nmi` function (#2562). What it
   reaches conflicts with every access that ordinary code makes, where one of
   the two writes. Ordinary code is what is entered in another way than through
   an `nmi` function; one nmi function is taken not to interrupt another. *)

type access = {
  store : string;
  fields : string list;
  writes : bool;
  masked : mask option;
  func : string;
  at : Ast.loc;
}

(* How an interrupt comes to a function. *)
type reached = Any_time | Count_zero

(* The step that enters the element, and the fields after it. What a guard
   gives is exclusive by the guard, whatever element it lies in (P3). *)
let field_of (place : place) = match place.root with
  | Global store when not (under_guard place) ->
      let rec under = function
        | Under (Cpu { masked; _ }) :: rest ->
            Some (store, List.filter_map (function
              | Field { field; _ } -> Some field | _ -> None) rest, masked)
        | _ :: rest -> under rest
        | [] -> None in
      under place.path
  | _ -> None

let each_instr f (func : func) = List.iter (fun b -> List.iter f b.instrs) func.blocks

let called op = match runs op with Some (Direct key) -> Some key | _ -> None
let calls_a_value op = match runs op with Some (Indirect _) -> true | _ -> false

let named_functions operands = List.filter_map (function
  | Const (Function key, _) -> Some key | _ -> None) operands

let takes_proof (f : func) = List.exists (fun (l : local) -> match l.kind with
  | Param _ ->
      let rec proof (t : Ast.type_expr) = match t with
        | TypeSink t | TypeBorrow t -> proof t
        | TypeNamed name | TypeIndexed (name, _) | TypeView (name, _) ->
            name = Per_cpu_registry.count_zero_name
        | _ -> false in
      proof l.local_ty
  | _ -> false) f.locals

(* AArch64's vector table: the slots from 8 on are for a lower level. *)
let from_lower_level = 8

type graph = {
  functions : (string, func) Hashtbl.t;    (* with the callers' mask filled in *)
  interrupt : (string, reached * string list) Hashtbl.t;
      (* with the way to it from where the interrupt enters, innermost first *)
  nmi : (string, string list) Hashtbl.t;   (* what an nmi function reaches, and the way *)
  ordinary : (string, string list) Hashtbl.t;   (* the same for other code *)
}

let effect_of (program : program) =
  let known = Hashtbl.create 1024 and callers = Hashtbl.create 1024 in
  List.iter (fun (f : func) ->
    if List.mem Effect_rules.masks_irq_annotation f.effects then
      Hashtbl.replace known f.key Ir_interrupts.Masks
    else if List.mem Effect_rules.restores_saved_irq_annotation f.effects then
      Hashtbl.replace known f.key Ir_interrupts.Restores) program.functions;
  let rec unmasks key = if not (Hashtbl.mem known key) then begin
    Hashtbl.replace known key Ir_interrupts.May_unmask;
    List.iter unmasks (Hashtbl.find_all callers key) end in
  let seeds = ref [] in
  List.iter (fun (f : func) -> each_instr (fun i -> match i.op with
    | Machine { spec; _ } when Ir_interrupts.writes_mask spec.name ->
        seeds := f.key :: !seeds
    | op when calls_a_value op -> seeds := f.key :: !seeds
    | op -> Option.iter (fun key -> Hashtbl.add callers key f.key) (called op)) f)
    program.functions;
  List.iter unmasks !seeds;
  fun key -> Option.value (Hashtbl.find_opt known key) ~default:Ir_interrupts.Preserves

let graph (program : program) =
  let functions = Hashtbl.create 1024 in
  List.iter (fun (f : func) -> Hashtbl.replace functions f.key f) program.functions;
  (* Entered from outside or through a value: nothing is known of the mask. *)
  let outside = Hashtbl.create 64 and values = Hashtbl.create 64 in
  let entered = Hashtbl.create 1024 in
  let value key = Hashtbl.replace values key () in
  let rec initial = function
    | Constant (Function key, _) -> value key
    | Converted { value; _ } | Negated { value; _ } -> initial value
    | Composed (_, values) -> List.iter initial values
    | Zero | Constant _ | File_bytes _ | Dma_owner _ -> () in
  List.iter (fun g -> initial g.initial) program.globals;
  List.iter (function
    | Entry key | Vector { target = key; _ } -> Hashtbl.replace outside key ()
    | Exception_entry { parts; _ } | Exception_restore { parts; _ } ->
        List.iter (fun (_, key) -> Hashtbl.replace outside key ()) parts) program.entries;
  List.iter (fun (f : func) ->
    each_instr (fun i ->
      List.iter value (named_functions (op_operands i.op));
      Option.iter (fun key -> Hashtbl.replace entered key ()) (called i.op)) f;
    List.iter (fun b -> List.iter value (named_functions (term_operands b.term))) f.blocks)
    program.functions;
  (* The greatest solution: every other function is taken to be entered masked
     until a call shows otherwise. *)
  let effect_of = effect_of program in
  let masked = Hashtbl.create 1024 in
  List.iter (fun (f : func) ->
    if Hashtbl.mem entered f.key && not (Hashtbl.mem outside f.key || Hashtbl.mem values f.key) then
      Hashtbl.replace masked f.key (Ir_interrupts.annotate ~masked:true effect_of f))
    program.functions;
  let rec look (f : func) = each_instr (fun i -> match called i.op, i.irq with
    | Some key, Some { before = None; _ } when Hashtbl.mem masked key ->
        Hashtbl.remove masked key;
        Option.iter look (Hashtbl.find_opt functions key)
    | _ -> ()) f in
  List.iter (fun (f : func) ->
    look (Option.value (Hashtbl.find_opt masked f.key) ~default:f)) program.functions;
  Hashtbl.iter (Hashtbl.replace functions) masked;
  (* What an interrupt reaches. [Any_time] is the stronger answer. *)
  let interrupt = Hashtbl.create 256 in
  let rec reach how way key = match Hashtbl.find_opt functions key with
    | None -> ()
    | Some f ->
        let how = if takes_proof f then Count_zero else how in
        let better = match Hashtbl.find_opt interrupt key with
          | None -> true | Some (seen, _) -> seen = Count_zero && how = Any_time in
        if better then begin
          let way = key :: way in
          Hashtbl.replace interrupt key (how, way);
          let reach = reach how way in
          each_instr (fun i ->
            if calls_a_value i.op then Hashtbl.iter (fun key () -> reach key) values;
            Option.iter reach (called i.op);
            List.iter reach (named_functions (op_operands i.op))) f end in
  let declared key = match Hashtbl.find_opt functions key with
    | Some f -> List.mem "interrupt" f.effects | None -> false in
  List.iter (fun (f : func) -> if declared f.key then reach Any_time [] f.key) program.functions;
  let kernel_vector symbol =
    let slots = List.filter_map (function
      | Vector { slot; target } when target = symbol -> Some slot | _ -> None) program.entries in
    slots = [] || List.exists (fun slot -> slot < from_lower_level) slots in
  List.iter (function
    | Exception_entry { symbol; parts } when List.exists (fun (_, key) -> declared key) parts ->
        let how = if kernel_vector symbol then Any_time else Count_zero in
        List.iter (fun (part, key) ->
          if List.mem part ["before"; "dispatch"; "after_switch"] then reach how [] key) parts
    | _ -> ()) program.entries;
  (* The same walk for `nmi`, and for all that is not entered through it. *)
  let is_nmi (f : func) = List.mem "nmi" f.effects in
  let nmi = Hashtbl.create 64 and ordinary = Hashtbl.create 1024 in
  let rec walk seen enters way key = match Hashtbl.find_opt functions key with
    | Some f when enters f && not (Hashtbl.mem seen key) ->
        let way = key :: way in
        Hashtbl.replace seen key way;
        let walk = walk seen enters way in
        each_instr (fun i ->
          if calls_a_value i.op then Hashtbl.iter (fun key () -> walk key) values;
          Option.iter walk (called i.op);
          List.iter walk (named_functions (op_operands i.op))) f
    | _ -> () in
  List.iter (fun (f : func) ->
    if is_nmi f then walk nmi (fun _ -> true) [] f.key) program.functions;
  let root (f : func) = Hashtbl.mem outside f.key || Hashtbl.mem values f.key
    || not (Hashtbl.mem nmi f.key) in
  List.iter (fun (f : func) ->
    if root f then walk ordinary (fun f -> not (is_nmi f)) [] f.key) program.functions;
  { functions; interrupt; nmi; ordinary }

let accesses structs graph (program : program) =
  List.concat_map (fun (f : func) ->
    let f = Hashtbl.find graph.functions f.key in
    List.concat_map (fun b -> List.concat_map (fun (i : instr) ->
      let access writes (place : place) = match field_of place with
        | Some (store, fields, masked) when not (is_cell structs place.place_ty) ->
            [{ store; fields; writes; masked; func = f.key; at = i.loc }]
        | _ -> [] in
      match i.op with
      | Load (p, _, _) | Discriminant p -> access false p
      | Store (p, _, _) | Exchange (p, _) -> access true p
      | _ -> []) b.instrs) f.blocks) program.functions

type conflict = { here : access; other : access; from_nmi : bool }

let rec overlap a b = match a, b with
  | [], _ | _, [] -> true
  | x :: a, y :: b -> x = y && overlap a b

let field_name a = a.store ^ "[cpu]" ^ String.concat "" (List.map (( ^ ) ".") a.fields)

type found = { graph : graph; accesses : access list; conflicts : conflict list }

let check (program : program) =
  let graph = graph program in
  let accesses = accesses (structs program) graph program in
  let interrupts = Hashtbl.create 64 and nmis = Hashtbl.create 16 in
  List.iter (fun a ->
    if Hashtbl.mem graph.nmi a.func then Hashtbl.add nmis a.store a;
    match Hashtbl.find_opt graph.interrupt a.func with
    | Some (Any_time, _) -> Hashtbl.add interrupts a.store a
    | _ -> ()) accesses;
  let conflicts = List.filter_map (fun here ->
    let against from_nmi table =
      let others = List.filter (fun other ->
        (here.writes || other.writes) && overlap here.fields other.fields)
        (Hashtbl.find_all table here.store) in
      let rank a = (not a.writes, a.func = here.func, Ast.source_file_of_loc a.at, a.at.Lexing.pos_cnum) in
      match List.sort (fun a b -> compare (rank a) (rank b)) others with
      | other :: _ -> Some { here; other; from_nmi }
      | [] -> None in
    let nmi = if Hashtbl.mem graph.ordinary here.func then against true nmis else None in
    match nmi with
    | None when here.masked = None -> against false interrupts
    | found -> found) accesses in
  { graph; accesses; conflicts }

let conflict_errors found =
  List.map (fun { here; other; from_nmi } -> (here.at, if from_nmi then Printf.sprintf
    "the plain per-CPU field '%s' is %s here, and '%s' %s it from an nmi function (%s:%d). \
     A mask does not stop an nmi function, so it can come between two steps of this \
     code. Make the field a cell, and use one cell for values that must agree"
    (field_name here) (if here.writes then "written" else "read")
    (Ir_ownership.source_name other.func) (if other.writes then "writes" else "reads")
    (Ast.source_file_of_loc other.at) other.at.pos_lnum
  else Printf.sprintf
    "the plain per-CPU field '%s' is %s here while interrupts are not known to be masked, \
     and '%s' %s it from an interrupt (%s:%d). preempt_off does not stop an interrupt. \
     Mask it for this access, make the field a cell, or, if that function only switches \
     the process, let it take the proof '%s'"
    (field_name here) (if here.writes then "written" else "read")
    (Ir_ownership.source_name other.func) (if other.writes then "writes" else "reads")
    (Ast.source_file_of_loc other.at) other.at.pos_lnum
    Per_cpu_registry.count_zero_name)) found.conflicts

(* --facts percpu.tsv: every access to a plain per-CPU field. *)
let write file found =
  let refused = Hashtbl.create 64 in
  List.iter (fun c -> Hashtbl.replace refused c.here ()) found.conflicts;
  Out_channel.with_open_bin file (fun out ->
    output_string out "field\taccess\tmasked\tinterrupt\tnmi\tfunction\tat\tverdict\n";
    List.iter (fun a -> Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\t%s:%d\t%s\n"
      (field_name a) (if a.writes then "write" else "read")
      (match a.masked with
       | None -> "not known" | Some By_guard -> "guard" | Some By_instruction -> "instruction"
       | Some By_contract -> "contract" | Some By_exception -> "exception")
      (match Hashtbl.find_opt found.graph.interrupt a.func with
       | None -> "-"
       | Some (how, way) -> (match how with Any_time -> "any time: " | Count_zero -> "count zero: ")
           ^ String.concat " < " way)
      (match Hashtbl.find_opt found.graph.nmi a.func with
       | None -> "-" | Some way -> String.concat " < " way)
      a.func (Ast.source_file_of_loc a.at) a.at.pos_lnum
      (if Hashtbl.mem refused a then "refused" else "ok")) found.accesses)
