(* GitHub issue #2141: the skeleton of operations of the common IR, for a build
   check that compares a TLA+ model with the kernel (--facts skeleton.tsv,
   scripts/buildcheck_model_state.py). For each function it keeps the block
   graph and, in each block, the writes, the calls with what their arguments
   refer to, and the values that a call gives or takes. A check decides what
   any of them means; nothing here knows a model or a lock.

   A place is described by where it starts (a global, a parameter, or unknown)
   and the struct fields on the way. A write to the function's own locals is
   left out. What the description loses:

   - a pointer that was loaded from memory, or returned by a call, starts at
     unknown. A write through it is still named by the fields of its own path;
   - a write made by a machine instruction or by assembly is not seen;
   - a raw pointer made from an integer starts at unknown. *)

open Ir

let format_line = "# takibi skeleton, format 1; see docs/MODEL_STATE_CHECK.md\n"

type root = Global_root of string | Param_root of int | Local_root | Unknown_root

type desc = { root : root; fields : string list }

module Descs = Set.Make (struct type t = desc let compare = Stdlib.compare end)

let unknown = Descs.singleton { root = Unknown_root; fields = [] }

(* A pointer that walks a list gets one field longer in each round of the
   fixed point, so the path is cut: the innermost fields name the write. *)
let limit = 6

let join_fields outer inner =
  if inner = [] then outer
  else
    let all = outer @ inner in
    let extra = List.length all - limit in
    if extra <= 0 then all else List.filteri (fun i _ -> i >= extra) all

(* The named types that a value of the type holds itself, not behind a
   pointer. *)
let rec names_by_value acc t =
  match Ir_lower.shape t with
  | (Ast.TypeNamed s | TypeIndexed (s, _) | TypeView (s, _)
    | TypeVariant (s, _, _))
      [@catch_all "a variant's payloads are those of its declaration"] ->
      s :: acc
  | TypeArray (t, _) -> names_by_value acc t
  | TypeTuple ts -> List.fold_left names_by_value acc ts
  | _ [@catch_all "a scalar, pointer, slice or function holds no named type itself"] ->
      acc

let names_text = function
  | [] -> "-"
  | names -> String.concat "," (List.sort_uniq String.compare names)

let type_text t = names_text (names_by_value [] t)

let is_pointer t =
  match Ir_lower.shape t with
  | (Ast.TypeRef _ | TypeRefMut _ | TypePtr _ | TypeAlignedPtr _ | TypeSlice _)
      [@catch_all "only whether the value is an address matters"] -> true
  | _ [@catch_all "no other value is an address that this follows"] -> false

type state = {
  values : (int, Descs.t) Hashtbl.t;
  locals : (int, Descs.t) Hashtbl.t;
  mutable changed : bool;
}

let get table key = Option.value (Hashtbl.find_opt table key) ~default:Descs.empty

let add st table key set =
  if not (Descs.is_empty set) then begin
    let old = get table key in
    if not (Descs.subset set old) then begin
      Hashtbl.replace table key (Descs.union old set);
      st.changed <- true
    end
  end

let origin st = function
  | Value n -> get st.values n
  | Const _ -> Descs.empty

let describe st (p : place) =
  let fields = List.filter_map (function
    | Field { owner; field } -> Some (owner ^ "." ^ field)
    | Index _ | Case _ | View_as _ | Under _ -> None) p.path in
  match p.root with
  | Global g -> Descs.singleton { root = Global_root g; fields }
  | Local _ -> Descs.singleton { root = Local_root; fields }
  | Pointee o ->
      let from = match origin st o with s when Descs.is_empty s -> unknown | s -> s in
      Descs.map (fun d -> { d with fields = join_fields d.fields fields }) from

let union_of st operands =
  List.fold_left (fun acc o -> Descs.union acc (origin st o)) Descs.empty operands

(* What the result of an instruction refers to. *)
let result_origin st (i : instr) =
  match i.op with
  | Borrow (_, _, p) -> describe st p
  | Subslice { base; _ } -> describe st base
  | Load (p, _, _) ->
      (match p.root with
       | Local l -> get st.locals l
       | Global _ | Pointee _ ->
           if Option.fold ~none:false ~some:is_pointer i.ty then unknown
           else Descs.empty)
  | Convert { operand; _ } -> origin st operand
  | Component (o, _) -> origin st o
  | Aggregate (_, os) -> union_of st os
  | Call _ | Pool _ | Protocol _ | Exchange _ | Atomic_op _ ->
      if Option.fold ~none:false ~some:is_pointer i.ty then unknown else Descs.empty
  | _ [@catch_all "with no origin here, a write through the result starts at unknown"] ->
      Descs.empty

let solve (f : func) =
  let st = { values = Hashtbl.create 64; locals = Hashtbl.create 16; changed = true } in
  let index = ref 0 in
  List.iter (fun l -> match l.kind with
    | Param _ ->
        Hashtbl.replace st.locals l.local_id
          (Descs.singleton { root = Param_root !index; fields = [] });
        incr index
    | Binding | Slot -> ()) f.locals;
  while st.changed do
    st.changed <- false;
    List.iter (fun (b : block) -> List.iter (fun i ->
      add st st.values i.id (result_origin st i);
      match i.op with
      | Store ({ root = Local l; _ }, _, v) -> add st st.locals l (origin st v)
      | _ [@catch_all "only a plain store to a local gives it an origin"] -> ())
      b.instrs) f.blocks
  done;
  st

let root_text = function
  | Global_root g -> Some ("g:" ^ g)
  | Param_root i -> Some ("p:" ^ string_of_int i)
  | Unknown_root -> Some "?"
  | Local_root -> None

let desc_text d =
  Option.map (fun root -> String.concat "/" (root :: d.fields)) (root_text d.root)

let desc_texts set = List.filter_map desc_text (Descs.elements set)

(* An argument: each thing it may refer to, or "-". *)
let argument_text st o =
  match desc_texts (origin st o) with
  | [] -> "-"
  | texts -> String.concat "|" texts

let line out parts =
  List.iteri (fun n part ->
    if n > 0 then Buffer.add_char out '\t';
    Buffer.add_string out part) parts;
  Buffer.add_char out '\n'

let write_how out how places ty =
  List.iter (fun place -> line out ["W"; how; place; ty]) (desc_texts places)

let escape out st o =
  List.iter (fun place -> line out ["E"; place]) (desc_texts (origin st o))

let call out st callee arguments =
  line out ("C" :: callee :: List.map (argument_text st) arguments)

let atomic_how (spec : Atomic_spec.t) = match spec.operation with
  | Atomic_spec.Load -> None
  | Store -> Some "astore"
  | Exchange | Fetch_add | Compare_exchange | Compare_swap -> Some "rmw"

let instruction out st types (i : instr) =
  List.iter (function
    | Const (Function key, _) -> line out ["V"; key]
    | _ [@catch_all "only a function used as a value is listed"] -> ())
    (op_operands i.op);
  let result () =
    Option.iter (fun t -> match names_by_value [] t with
      | [] -> ()
      | names -> line out ["R"; names_text names]) i.ty in
  match i.op with
  | Store (p, access, v) ->
      let how = match access with Atomic _ -> "astore" | Plain | Volatile -> "store" in
      write_how out how (describe st p) (type_text p.place_ty);
      (match p.root with
       | Local _ when p.path = [] -> ()
       | _ [@catch_all "every other place may keep the reference"] -> escape out st v)
  | Exchange (p, v) ->
      write_how out "rmw" (describe st p) (type_text p.place_ty);
      escape out st v
  | Zero_range o -> write_how out "zero" (origin st o) "-"
  | Copy_range { target; _ } -> write_how out "copy" (origin st target) "-"
  | Atomic_op { spec; address; _ } ->
      Option.iter (fun how -> write_how out how (origin st address) "-") (atomic_how spec)
  | Publish (Publish_begin o) -> write_how out "zero" (origin st o) "-"
  | Publish (Publish_copy { target; _ }) -> write_how out "copy" (origin st target) "-"
  | Publish (Publish_commit _ | Publish_abandon _) -> ()
  | Aggregate (_, os) -> List.iter (escape out st) os
  | Convert { operand; _ } ->
      if not (Option.fold ~none:false ~some:is_pointer i.ty) then escape out st operand
  | Consume { authority = Value n; _ } ->
      Option.iter (fun t -> match names_by_value [] t with
        | [] -> ()
        | names -> line out ["X"; names_text names]) (Hashtbl.find_opt types n)
  | Consume { authority = Const _; _ } -> ()
  | Call { callee; arguments; _ } ->
      (match callee with
       | Direct key -> call out st key arguments
       | Extern name -> call out st ("extern:" ^ name) arguments
       | Indirect _ -> line out ("I" :: List.map (argument_text st) arguments));
      result ()
  | Pool { spec; body; arguments; _ } ->
      (match spec.action, arguments with
       | Region_spec.Zero, Value n :: _ ->
           (* region_slot_zero: every field of the element is written. *)
           Option.iter (fun t ->
             List.iter (fun name ->
               match String.index_opt name '_' with
               | Some _ when String.starts_with ~prefix:"RegionSlot__" name ->
                   let element = String.sub name 12 (String.length name - 12) in
                   line out ["W"; "zero"; "?"; element]
               | _ -> ()) (names_by_value [] t)) (Hashtbl.find_opt types n)
       | _ [@catch_all "only region_slot_zero writes without naming a place"] -> ());
      call out st body arguments;
      result ()
  | Protocol { body; arguments; _ } ->
      call out st body arguments;
      result ()
  | Storage_live _ | Storage_dead _ | Load _ | Borrow _ | Subslice _ | Activate _
  | Binary _ | Bitnot _ | Component _ | Length _ | Discriminant _
  | Slice_equal _ | Compute _ | Assume_init _ | Fence _ | Cpu_event _ | Machine _
  | Mint _ | Expect_case _ | Cpu_begin _ | Cpu_end _ | Dma _ | Io_span _ -> ()

let function_ out ~source (f : func) =
  let name, file = source f.key in
  let st = solve f in
  let types = Hashtbl.create 64 in
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    Option.iter (Hashtbl.replace types i.id) i.ty) b.instrs) f.blocks;
  line out ["F"; f.key; name; file; string_of_int f.def_loc.Lexing.pos_lnum];
  let index = ref 0 in
  List.iter (fun l -> match l.kind with
    | Param _ ->
        line out ["P"; string_of_int !index; type_text l.local_ty];
        incr index
    | Binding | Slot -> ()) f.locals;
  List.iter (fun (b : block) ->
    line out ["B"; string_of_int b.label;
              String.concat "," (List.map string_of_int (successors b.term))];
    List.iter (instruction out st types) b.instrs;
    match b.term with
    | Return (Some o) -> escape out st o
    | _ [@catch_all "only a returned value leaves the function"] -> ()) f.blocks

(* The types that a field, a case or a global holds by value, so that a check
   can tell that a write of a whole struct writes its fields. *)
let declarations out (program : program) =
  let member owner name t =
    match names_by_value [] t with
    | [] -> line out ["S"; owner; name; "-"]
    | names -> line out ["S"; owner; name; names_text names] in
  List.iter (function
    | Struct { name; fields; _ } -> List.iter (fun (f, t) -> member name f t) fields
    | Variant { name; cases; _ } ->
        List.iter (fun (case, payload) ->
          Option.iter (member name case) payload) cases
    | Enum _ | View _ | Opaque _ -> ()) program.declarations;
  List.iter (fun g ->
    line out ["D"; g.global_name; type_text g.global_ty]) program.globals

(* [source key] is the function's name in the source and its file. *)
let write path ~source (program : program) =
  let out = Buffer.create (1 lsl 20) in
  Buffer.add_string out format_line;
  declarations out program;
  Out_channel.with_open_bin path (fun channel ->
    List.iter (fun f ->
      function_ out ~source f;
      Buffer.output_buffer channel out;
      Buffer.clear out) program.functions;
    Buffer.output_buffer channel out)
