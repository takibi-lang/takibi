(* GitHub issue #2133: the common IR. An explicit, analysis-only form of one
   type-checked function: every place, access, borrow and evaluation step is
   an instruction. docs/COMMON_IR.md describes it and docs/MEMORY_MODEL.md
   defines its terms. No code is generated from it.

   There is deliberately no constructor for a construct the lowering does not
   know: lib/ir_lower.ml reports such a construct instead. *)

type phase =
  | Active
  | Reserved  (* a borrow made as an argument, until its Activate (E4) *)

type access =
  | Plain
  | Volatile
  | Atomic of Atomic_spec.ordering

type use =
  | Copy
  | Move                (* the value is linear or affine *)
  | Reborrow of borrow_kind * phase  (* the value is a writable borrow (B4) *)

and borrow_kind = Shared | Exclusive | Raw

(* Why an operation that can fail does not. *)
type evidence =
  | Proved    (* the checker recorded a proof *)
  | Trusted   (* no proof, inside `unsafe` *)
  | Checked   (* neither: it traps when it fails *)

type const =
  | Int of int64
  | Bool of bool
  | Enum of string * string
  | Str of string            (* "...": a pointer to a read-only constant *)
  | Bytes of string          (* bs"...": a slice of a read-only constant *)
  | Function of string       (* a definition key, or an extern's name *)
  | Size_of of Ast.type_expr (* a layout only the target knows *)
  | Align_of of Ast.type_expr
  | Offset_of of Ast.type_expr * string
  | Contains_stable_owner of Ast.type_expr
  | Src_loc of Ast.loc       (* the call site src_loc() stands for *)
  | Unit

type operand =
  | Value of int                    (* the result of that instruction *)
  | Const of const * Ast.type_expr

(* Why ordinary interrupts cannot arrive at an access. *)
type mask =
  | By_guard        (* an irq_masking_guard guard is live *)
  | By_instruction  (* the function masked them, and nothing since unmasks *)
  | By_contract     (* the function is declared !{interrupt} *)
  | By_exception    (* it is declared !{exception} or !{nmi}: the hardware
                       masks on entry, but no rule checks its callers *)

(* What an instruction does to the interrupt mask. *)
type irq_change =
  | Irq_mask
  | Irq_unmask
  | Irq_save         (* reads the mask *)
  | Irq_write        (* RISC-V sie or sstatus: the value decides *)
  | Irq_restore      (* a !{restores_saved_irq} callee *)
  | Irq_may_unmask   (* a callee that can reach an unmask, or is unknown *)
  | Irq_acquire      (* the result is a guard: it saves, then masks *)
  | Irq_release of { last : bool }
      (* a guard is given up; [last]: it is known to be the newest one *)

type irq_note = {
  before : mask option;         (* None: not known *)
  change : irq_change option;   (* None: leaves the mask as it is *)
}

type root =
  | Local of int
  | Global of string
  | Pointee of operand  (* what a loaded pointer, reference or slice refers to *)

and projection =
  | Field of { owner : string; field : string }
  | Index of { index : operand; bounds : evidence }
  | Case of { variant : string; case : string }
  | View_as of Ast.type_expr
      (* The same bytes read as another type. As a slice of u8: all bytes of
         the place, whose number only the target knows. *)

  | Under of authority
      (* No step: what came before is reached with this authority, and so is
         everything after it. *)
and authority =
  | Guard of { holder : place; lock : lock }  (* guarded_ref, place_* *)
  | Cpu of { holder : place;                  (* store[cpu] *)
             masked : mask option (* None: not known at this access *) }
  | Stopped of { holder : place }             (* stopped_read, stopped_store *)
  | Slot_token of { holder : place }          (* an owned_by element *)
and lock =
  | Global_lock of string
  | Lock_place of place     (* the mutex a place_* operation names *)
  | Holder
      (* No lock: the holder is an authority that the field's guarded_by
         names (GitHub issue #2135). *)
and place = {
  root : root;
  path : projection list;  (* outermost first *)
  place_ty : Ast.type_expr;
}

type aggregate =
  | Struct_value of string
  | Array_value
  | Tuple_value
  | Variant_value of string * string

type callee =
  | Direct of string    (* a definition key *)
  | Extern of string
  | Indirect of operand

(* The arithmetic built-ins. The operands are of the result's type, or of
   usize for the two that return CheckedUsize. *)
(* An authority made from nothing. *)
type mint =
  | Struct_mint of string   (* a literal of a linear or affine struct *)
  | View_mint of string
  | Cpu_mint of string      (* a literal of the cpu_authority struct *)

type compute = Min | Max | Wrapping_mul | Checked_add | Checked_mul

type fence =
  | Signal_fence   (* against an interrupt handler on this core *)
  | Dma_publish    (* earlier stores before the device sees later ones *)
  | Dma_consume    (* a device's completion before later loads *)

type cpu_event = Wait | Notify

(* A record that readers copy without a lock (Publish_registry). *)
type publish =
  | Publish_begin of operand      (* marks it unpublished, then clears its
                                     payload; the result is the token the
                                     payload is written through *)
  | Publish_commit of { token : operand; sequence : operand }
  | Publish_abandon of operand    (* it stays unpublished *)
  | Publish_copy of { source : operand; target : operand; scratch : operand option }
      (* reads while a writer may write; the result is 0, and the target is
         unchanged, unless the record was whole *)

type cache_work =
  | Clean           (* the device sees what the CPU wrote *)
  | Prepare_rx      (* no dirty line can reach what the device will write *)
  | Finish_rx       (* the CPU sees what the device wrote *)

type direction = To_device | From_device

(* Device memory. A [token] of a `struct dma_fixed` record is the authority
   over its one allocation, on the CPU's or on the device's side. *)
type dma =
  | Cache of { work : cache_work; address : operand; length : operand }
  | Region_cache of { work : cache_work; region : operand; element : operand option }
      (* all of a protocol's region, or one element *)
  | Own_lines of operand          (* the region shares no cache line *)
  | Dma_begin of { record : string; direction : direction; token : operand }
      (* cache work, then the device's token *)
  | Dma_finish of { record : string; direction : direction; token : operand }
      (* cache work, then the CPU's token; that the device is done is trusted *)
  | Cpu_slice of { record : string; token : operand }
      (* all of the memory as a writable slice, derived from the CPU's
         token: exclusive, although the token is only lent *)
  | Device_span of { record : string; token : operand;
                     offset : operand; length : operand }
      (* an address and a length, derived from the device's token *)
  | Region_span of { region : operand; first : operand; count : operand }
  | Span_address of operand       (* the address leaves the checker *)
  | Span_length of operand

(* Buffers lent to the kernel under a hosted program, for one system call. *)
type io_span =
  | Io_read_span of operand       (* the call writes these bytes *)
  | Io_write_span of operand
  | Io_span_length of operand
  | Io_span_end of operand        (* the loan of the buffer ends *)
  | Io_readv of { fd : operand; spans : operand list }
  | Io_writev of { fd : operand; spans : operand list }

(* `protocol` and `dma cpu_slice` borrow the authority as their signatures
   say, which is always shared. The permission for the memory is the
   operation's: Element_write and a writable slice are exclusive (S2). *)
type op =
  | Storage_live of int
  | Storage_dead of int
  | Load of place * access * use
  | Store of place * access * operand
  | Borrow of borrow_kind * phase * place
  | Subslice of {
      kind : borrow_kind;
      phase : phase;
      base : place;
      lo : operand;
      hi : operand;
      bounds : evidence;
    }
  | Activate of int     (* a Reserved borrow or reborrow becomes active *)
  | Binary of {
      operator : Ast.binop;
      left : operand;
      right : operand;
      operand_ty : Ast.type_expr;    (* gives the width and signedness *)
      nonzero : evidence option;     (* of a divisor *)
    }
  | Bitnot of operand
  | Convert of {
      operand : operand;
      from : Ast.type_expr;
      explicit : bool;               (* written with `as` *)
      range : evidence option;       (* of a cast to a refined type *)
    }
  | Aggregate of aggregate * operand list
  | Component of operand * int       (* of a tuple *)
  | Length of operand                (* of a slice *)
  | Discriminant of place            (* the case a variant holds *)
  | Slice_equal of operand * operand (* slice_eq, or a byte-slice arm's test *)
  | Compute of compute * operand list
  | Copy_range of { target : operand; source : operand }
      (* copies the shorter length, forward; the result is the count *)
  | Zero_range of operand            (* every byte of a slice or a pointee *)
  | Assume_init of operand           (* only a claim: nothing is written *)
  | Fence of fence
  | Cpu_event of cpu_event           (* interrupt_wait, interrupt_notify *)
  | Machine of { spec : Instr_spec.t; operands : operand list }
  | Atomic_op of {
      spec : Atomic_spec.t;
      address : operand;             (* the cell, or a raw address *)
      operands : operand list;
    }
  | Mint of mint * operand list      (* the parts may be authorities it takes *)
  | Consume of { authority : operand; ends : bool }
      (* The caller loses it here, just before the call that takes it: every
         borrow derived from it must be dead. [ends]: a `sink` parameter;
         otherwise the callee may pass it on. *)
  | Exchange of place * operand      (* stores, and gives the old content *)
  | Expect_case of { value : operand; variant : string; case : string }
      (* `let Place::Empty = place_put(...)`: a claim that the value holds that
         case. It takes the value and does nothing at run time. *)
  | Cpu_begin of int                 (* preempt_off: the local is the CPU's *)
  | Cpu_end of int                   (* borrows derived from it end *)
  | Call of { callee : callee; arguments : operand list;
              sources : Expr_types.sources }
  | Pool of { spec : Region_spec.t;  (* a region or pool operation *)
              body : string;         (* the definition key of its body *)
              arguments : operand list;
              sources : Expr_types.sources }
  | Protocol of { protocol : string;
                  operation : Device_protocol_registry.operation;
                  body : string;     (* the definition key of its body *)
                  arguments : operand list;
                  sources : Expr_types.sources }
  | Publish of publish
  | Dma of dma
  | Io_span of io_span

type instr = {
  id : int;
  loc : Ast.loc;
  scope : int option;           (* the innermost unsafe scope *)
  ty : Ast.type_expr option;    (* of the result *)
  op : op;
  irq : irq_note option;
      (* on every Call, Pool and Protocol, and on what changes or reads the mask *)
}

type label =
  | Case_int of int64
  | Case_name of string * string  (* an enum's or a variant's case *)

type terminator =
  | Goto of int
  | Branch of operand * int * int
  | Switch of { on : operand; cases : (label list * int) list;
                default : int option (* None: the cases are exhaustive *) }
  | Return of operand option
  | Unreachable

type block = {
  label : int;
  instrs : instr list;
  term : terminator;
  term_loc : Ast.loc;
}

type param_mode = Owned | Borrowed | Borrowed_mut | Sunk

type local_kind =
  | Param of param_mode
  | Binding            (* a name the program gives *)
  | Slot               (* storage the lowering needs *)

type local = {
  local_id : int;      (* Local_bindings.id for a parameter or a binding *)
  name : string;
  kind : local_kind;
  local_ty : Ast.type_expr;
  align : int option;  (* a declared align(N) *)
  local_loc : Ast.loc;
}

type scope = { scope_id : int; parent : int option; scope_loc : Ast.loc }

type func = {
  key : string;         (* Call_graph.definition_key *)
  def_loc : Ast.loc;
  effects : string list;  (* as declared *)
  ret : Ast.type_expr;
  tied_to : Expr_types.sources;
      (* the parameters the signature says the result borrows from; Unknown:
         it does not say *)
  locals : local list;
  scopes : scope list;
  blocks : block list;  (* the first one is the entry *)
}

(* ---- The program around the functions ----------------------------------- *)

(* What a global holds before the first instruction runs. A tree of constants:
   nothing here reads memory. The value of another immutable global or of a
   `const` is written out. *)
type initial =
  | Zero                               (* no value was given *)
  | Constant of const * Ast.type_expr
  | Converted of { value : initial; ty : Ast.type_expr }
  | Negated of { value : initial; ty : Ast.type_expr }
  | Composed of aggregate * initial list  (* in the order of the declaration *)
  | File_bytes of string               (* embed_file: the path *)
  | Dma_owner of string
      (* the compiler's place for a fixed DMA record's token: full, with the
         CPU's token *)

type global = {
  global_name : string;
  global_ty : Ast.type_expr;
  writable : bool;
  global_align : int option;           (* a declared align(N) *)
  initial : initial;
  global_loc : Ast.loc;
}

(* What the registries say about a struct beyond its fields. *)
type struct_role = Io | Publication | Fixed_dma | Per_cpu

(* The types that places, aggregates and cases name. *)
type declaration =
  | Struct of {
      name : string;
      kind : Ast.opaque_kind option;   (* linear or affine *)
      statics : Ast.static_param list; (* erased *)
      fields : (string * Ast.type_expr) list;
      packed : bool;
      align : int option;
      roles : struct_role list }
  | Enum of { name : string; underlying : Ast.type_expr;
              cases : (string * Exact_int.integer) list;
              open_ : bool (* other values of [underlying] are valid too *) }
  | Variant of { name : string; types : string list; statics : Ast.static_param list;
                 cases : (string * Ast.type_expr option) list; must_use : bool }
  | View of { name : string; kind : Ast.opaque_kind; statics : Ast.static_param list }
  | Opaque of { name : string; kind : Ast.opaque_kind }

type external_ =
  | External_function of {
      name : string;
      params : Ast.type_expr option list;
      ret : Ast.type_expr option;
      effects : string list }
  | External_symbol of string          (* its value is its address *)

(* Where control enters the program from outside it. *)
type entry =
  | Entry of string                    (* --external-entry: a definition key *)
  | Vector of { slot : int; target : string }
      (* a function, an exception entry or an external symbol *)
  | Exception_entry of { symbol : string; parts : (string * string) list }
      (* the generated save, dispatch and restore; [parts] as declared *)
  | Exception_restore of { symbol : string; parts : (string * string) list }

type program = {
  declarations : declaration list;
  externals : external_ list;
  globals : global list;
  entries : entry list;
  functions : func list;
}

(* ---- Traversal ---------------------------------------------------------- *)

let authority_places = function
  | Guard { holder; lock = Lock_place p } -> [holder; p]
  | Guard { holder; lock = (Global_lock _ | Holder) }
  | Cpu { holder; _ } | Stopped { holder } | Slot_token { holder } -> [holder]

(* What a guard gives is exclusive while the guard is held, whatever reference
   the struct around it was reached through (S2). *)
let under_guard place =
  List.exists (function Under (Guard _) -> true | _ -> false) place.path

(* A place and the places of the authorities it is reached with. *)
let rec nested_places place =
  if not (List.exists (function Under _ -> true | _ -> false) place.path) then [place]
  else place :: List.concat_map (function
    | Under a -> List.concat_map nested_places (authority_places a)
    | Field _ | Index _ | Case _ | View_as _ -> []) place.path

let place_operands place = match place with
  | { root = Local _ | Global _; path = []; _ } -> []
  | { root = Pointee o; path = []; _ } -> [o]
  | _ -> List.concat_map (fun place ->
    (match place.root with Pointee o -> [o] | Local _ | Global _ -> [])
    @ List.filter_map (function
        | Index { index; _ } -> Some index
        | Field _ | Case _ | View_as _ | Under _ -> None) place.path)
    (nested_places place)

let op_places = function
  | Load (p, _, _) | Store (p, _, _) | Borrow (_, _, p) | Discriminant p
  | Exchange (p, _)
  | Subslice { base = p; _ } -> [p]
  | _ -> []

let op_operands op =
  let others = match op with
   | Storage_live _ | Storage_dead _ | Load _ | Borrow _ | Discriminant _
   | Cpu_begin _ | Cpu_end _ -> []
   | Mint (_, os) -> os
   | Consume { authority = o; _ } | Exchange (_, o) | Store (_, _, o) | Bitnot o | Convert { operand = o; _ }
   | Component (o, _) | Length o | Zero_range o | Assume_init o
   | Expect_case { value = o; _ } -> [o]
   | Copy_range { target; source } -> [target; source]
   | Compute (_, os) | Machine { operands = os; _ } -> os
   | Fence _ | Cpu_event _ -> []
   | Subslice { lo; hi; _ } -> [lo; hi]
   | Activate n -> [Value n]
   | Binary { left; right; _ } | Slice_equal (left, right) -> [left; right]
   | Aggregate (_, os) -> os
   | Atomic_op { address; operands; _ } -> address :: operands
   | Pool { arguments; _ } | Protocol { arguments; _ } -> arguments
   | Publish p ->
       (match p with
        | Publish_begin o | Publish_abandon o -> [o]
        | Publish_commit { token; sequence } -> [token; sequence]
        | Publish_copy { source; target; scratch } ->
            source :: target :: Option.to_list scratch)
   | Dma d ->
       (match d with
        | Cache { address; length; _ } -> [address; length]
        | Region_cache { region; element; _ } -> region :: Option.to_list element
        | Own_lines o | Span_address o | Span_length o
        | Dma_begin { token = o; _ } | Dma_finish { token = o; _ }
        | Cpu_slice { token = o; _ } -> [o]
        | Device_span { token; offset; length; _ } -> [token; offset; length]
        | Region_span { region; first; count } -> [region; first; count])
   | Io_span s ->
       (match s with
        | Io_read_span o | Io_write_span o | Io_span_length o | Io_span_end o -> [o]
        | Io_readv { fd; spans } | Io_writev { fd; spans } -> fd :: spans)
   | Call { callee; arguments; _ } ->
       (match callee with
        | Indirect o -> o :: arguments | Direct _ | Extern _ -> arguments) in
  match List.concat_map place_operands (op_places op) with
  | [] -> others
  | of_places -> of_places @ others

let term_operands = function
  | Branch (o, _, _) | Switch { on = o; _ } | Return (Some o) -> [o]
  | Goto _ | Return None | Unreachable -> []

let successors = function
  | Goto b -> [b]
  | Branch (_, a, b) -> [a; b]
  | Switch { cases; default; _ } -> List.map snd cases @ Option.to_list default
  | Return _ | Unreachable -> []

(* The immediate dominator of each block that the entry reaches, as positions
   in reverse postorder (Cooper, Harvey and Kennedy). [order] maps a label to
   its position; the entry is 0 and is its own dominator. *)
let dominators blocks entry =
  let order = Hashtbl.create 16 and postorder = ref [] in
  let rec visit label = match Hashtbl.find_opt blocks label with
    | Some b when not (Hashtbl.mem order label) ->
        Hashtbl.replace order label (-1);
        List.iter visit (successors b.term);
        postorder := b :: !postorder
    | _ -> () in
  visit entry;
  let nodes = Array.of_list !postorder in
  Array.iteri (fun n (b : block) -> Hashtbl.replace order b.label n) nodes;
  let predecessors = Array.make (Array.length nodes) [] in
  Array.iteri (fun n b -> List.iter (fun label ->
    match Hashtbl.find_opt order label with
    | Some s -> predecessors.(s) <- n :: predecessors.(s)
    | None -> ()) (successors b.term)) nodes;
  let idom = Array.make (Array.length nodes) (-1) in
  if nodes <> [||] then idom.(0) <- 0;
  let rec meet a b =
    if a = b then a else if a > b then meet idom.(a) b else meet a idom.(b) in
  let changed = ref true in
  while !changed do
    changed := false;
    for n = 1 to Array.length nodes - 1 do
      let found = List.fold_left (fun acc p ->
        if idom.(p) < 0 then acc else if acc < 0 then p else meet acc p)
        (-1) predecessors.(n) in
      if found <> idom.(n) then begin idom.(n) <- found; changed := true end
    done
  done;
  (order, idom)

module Ints = Set.Make (Int)

(* Whether the storage of a local is live, on every path, where a storage_dead
   ends it (GitHub issue #2518). A `return` ends what is still live. *)
let storage_problems blocks order bad =
  let reached = List.filter (fun (b : block) -> Hashtbl.mem order b.label) blocks in
  let reached = List.sort (fun (a : block) (b : block) ->
    compare (Hashtbl.find order a.label) (Hashtbl.find order b.label)) reached in
  let incoming = Hashtbl.create 16 in
  let walk (b : block) wrong = List.fold_left (fun live i -> match i.op with
    | Storage_live n -> Ints.add n live
    | Storage_dead n -> if not (Ints.mem n live) then wrong i n; Ints.remove n live
    | _ -> live) (Hashtbl.find incoming b.label) b.instrs in
  let changed = ref true in
  let reach live label = match Hashtbl.find_opt incoming label with
    | None -> Hashtbl.replace incoming label live; changed := true
    | Some old when Ints.subset old live -> ()
    | Some old -> Hashtbl.replace incoming label (Ints.inter old live); changed := true in
  Option.iter (fun (b : block) -> Hashtbl.replace incoming b.label Ints.empty)
    (List.nth_opt reached 0);
  while !changed do
    changed := false;
    List.iter (fun (b : block) ->
      let live = walk b (fun _ _ -> ()) in
      List.iter (reach live) (successors b.term)) reached
  done;
  List.iter (fun b -> ignore (walk b (fun i n ->
    bad (Printf.sprintf "instruction %d ends local #%d, which is not live on every path"
      i.id n)))) reached

(* Each problem is a defect of the lowering, not of the program. It runs on
   every function of every build, so a sound function costs no text. *)
let problems (f : func) : string list =
  let out = ref [] in
  let bad fmt = Printf.ksprintf (fun s -> out := s :: !out) fmt in
  let blocks = Hashtbl.create 16 and locals = Hashtbl.create 16 in
  List.iter (fun b ->
    if Hashtbl.mem blocks b.label then bad "bb%d is defined twice" b.label;
    Hashtbl.replace blocks b.label b) f.blocks;
  List.iter (fun l ->
    if Hashtbl.mem locals l.local_id then bad "local #%d is declared twice" l.local_id;
    Hashtbl.replace locals l.local_id ()) f.locals;
  (* Each value: the block that computes it, and whether that has happened
     when the walk below is in the same block. *)
  let results = Hashtbl.create 64 and computed = Hashtbl.create 64 in
  let defined = Hashtbl.create 64 in
  List.iter (fun b -> List.iter (fun i ->
    if Hashtbl.mem defined i.id then bad "%%%d is defined twice" i.id;
    Hashtbl.replace defined i.id ();
    if i.ty <> None then Hashtbl.replace results i.id b.label) b.instrs) f.blocks;
  let order, idom = match f.blocks with
    | [] -> bad "no blocks"; (Hashtbl.create 1, [||])
    | entry :: _ -> dominators blocks entry.label in
  (* A value is defined once, so every path has computed it exactly when its
     block dominates the use. *)
  let rec dominates a b = a = b || (b > a && dominates a idom.(b)) in
  let declared n = Hashtbl.mem locals n in
  List.iter (fun b ->
    let here = Hashtbl.find_opt order b.label in
    let use where = function
      | Const _ -> ()
      | Value n ->
          match Hashtbl.find_opt results n with
          | None -> bad "%s uses undefined %%%d" (where ()) n
          | Some home ->
              let ready = match here, Hashtbl.find_opt order home with
                | None, _ -> true          (* unreachable *)
                | Some _, _ when home = b.label -> Hashtbl.mem computed n
                | Some h, Some d -> dominates d h
                | Some _, None -> false in
              if not ready then
                bad "%s uses %%%d before it is computed" (where ()) n in
    List.iter (fun i ->
      let where () = Printf.sprintf "instruction %d" i.id in
      List.iter (use where) (op_operands i.op);
      List.iter (fun place -> List.iter (fun p -> match p.root with
        | Local n when not (declared n) ->
            bad "%s names undeclared local #%d" (where ()) n
        | _ -> ()) (nested_places place)) (op_places i.op);
      (match i.op with
       | (Storage_live n | Storage_dead n | Cpu_begin n | Cpu_end n)
         when not (declared n) -> bad "%s names undeclared local #%d" (where ()) n
       | _ -> ());
      Hashtbl.replace computed i.id ()) b.instrs;
    List.iter (use (fun () -> Printf.sprintf "bb%d's terminator" b.label))
      (term_operands b.term);
    List.iter (fun n -> if not (Hashtbl.mem blocks n) then
      bad "bb%d leads to bb%d, which does not exist" b.label n)
      (successors b.term)) f.blocks;
  (* With an edge to nowhere there are no paths to speak of. *)
  if !out = [] && f.blocks <> [] then
    storage_problems f.blocks order (fun s -> out := s :: !out);
  List.rev !out

(* ---- Printer ------------------------------------------------------------ *)

(* Type spelling. Llvm_gen.ty_str drops the base of a range and whether a
   slice is readonly, and Types.to_string prints inference types; both
   differences matter here. *)
let rec static_text (a : Ast.static_arg) = match a with
  | StaticName n -> n
  | StaticGlobal (n, _) -> "&" ^ n
  | StaticInt n -> string_of_int n
  | StaticEnum (e, c) -> e ^ "::" ^ c
  | StaticAdd (a, b) -> Printf.sprintf "(%s + %s)" (static_text a) (static_text b)
  | StaticSub (a, b) -> Printf.sprintf "(%s - %s)" (static_text a) (static_text b)
  | StaticMul (a, b) -> Printf.sprintf "(%s * %s)" (static_text a) (static_text b)

let rec type_text (t : Ast.type_expr) =
  let list f xs = String.concat ", " (List.map f xs) in
  let indexed name args =
    if args = [] then name
    else Printf.sprintf "%s[%s]" name (list static_text args) in
  match t with
  | TypeBool -> "bool"
  | TypeI8 -> "i8" | TypeI16 -> "i16" | TypeI32 -> "i32" | TypeI64 -> "i64"
  | TypeU8 -> "u8" | TypeU16 -> "u16" | TypeU32 -> "u32" | TypeU64 -> "u64"
  | TypeU16Be -> "u16be" | TypeU32Be -> "u32be"
  | TypeSrcLoc -> "SrcLoc"
  | TypeIsize -> "isize" | TypeUsize -> "usize"
  | TypeVoid -> "void"
  | TypePtr t -> "*" ^ type_text t
  | TypeIo t -> "io " ^ type_text t
  | TypeAlignedPtr (n, t) -> Printf.sprintf "*align(%d) %s" n (type_text t)
  | TypeArray (t, n) -> Printf.sprintf "[%s; %d]" (type_text t) n
  | TypeSlice (t, n, access) ->
      let t = (match access with
        | SliceReadonly -> "const " | SliceWritable -> "") ^ type_text t in
      if n = 0 then "[]" ^ t else Printf.sprintf "[%s; %d..]" t n
  | TypeFn (args, ret, row) ->
      Printf.sprintf "%sfn%s(%s) -> %s"
        (if row.row_unsafe then "unsafe " else "")
        (match row.row_effects with
         | None -> "" | Some es -> Printf.sprintf " !{%s}" (String.concat ", " es))
        (list type_text args) (type_text ret)
  | TypeNamed s -> s
  | TypeIndexed (s, args) -> indexed s args
  | TypeView (s, args) -> "view " ^ indexed s args
  | TypeVariant (s, args, targs) ->
      indexed (if targs = [] then s
               else Printf.sprintf "%s(%s)" s (list type_text targs)) args
  | TypeExists (n, sort, body) ->
      Printf.sprintf "exists %s: %s. %s" n (type_text sort) (type_text body)
  | TypeSingleton (t, a) -> Printf.sprintf "%s @ %s" (type_text t) (static_text a)
  | TypeRefined (lo, hi, base, _) ->
      Printf.sprintf "{%d..<%d as %s}" lo hi (type_text base)
  | TypeMultiple (n, t) -> Printf.sprintf "multiple(%d) %s" n (type_text t)
  | TypeBorrow t -> "borrow " ^ type_text t
  | TypeBorrowMut t -> "borrow mut " ^ type_text t
  | TypeSink t -> "sink " ^ type_text t
  | TypeRef t -> "&" ^ type_text t
  | TypeRefMut t -> "&mut " ^ type_text t
  | TypeTuple ts -> Printf.sprintf "(%s)" (list type_text ts)
  | TypeKind -> "type"
  | TypeGenericInst (n, ts) -> Printf.sprintf "%s(%s)" n (list type_text ts)
  | TypeIntLit n -> string_of_int n
  | TypeArraySym (t, _) -> Printf.sprintf "[%s; <symbolic>]" (type_text t)
  | TypeSliceSym (t, _) -> Printf.sprintf "[%s; <symbolic>..]" (type_text t)

let const_text = function
  | Int n -> Int64.to_string n
  | Bool b -> string_of_bool b
  | Enum (e, c) -> e ^ "::" ^ c
  | Str s -> Printf.sprintf "%S" s
  | Bytes s -> Printf.sprintf "bs%S" s
  | Function f -> "fn " ^ f
  | Size_of t -> Printf.sprintf "sizeof(%s)" (type_text t)
  | Align_of t -> Printf.sprintf "alignof(%s)" (type_text t)
  | Offset_of (t, f) -> Printf.sprintf "offsetof(%s, %s)" (type_text t) f
  | Contains_stable_owner t ->
      Printf.sprintf "contains_stable_owner(%s)" (type_text t)
  | Src_loc l -> Printf.sprintf "src_loc %s:%d" (Ast.source_file_of_loc l) l.pos_lnum
  | Unit -> "()"

let operand_text = function
  | Value n -> Printf.sprintf "%%%d" n
  | Const (((Int _ | Str _) as c), ty) -> const_text c ^ " " ^ type_text ty
  | Const (c, _) -> const_text c

let evidence_text = function
  | Proved -> "proved" | Trusted -> "trusted" | Checked -> "checked"

let phase_text = function Active -> "" | Reserved -> " reserved"

let access_text = function
  | Plain -> "plain"
  | Volatile -> "volatile"
  | Atomic o -> "atomic " ^ Atomic_spec.ordering_name o

let kind_text = function
  | Shared -> "shared" | Exclusive -> "exclusive" | Raw -> "raw"

let binop_text (op : Ast.binop) = match op with
  | Add -> "+" | Sub -> "-" | Mul -> "*" | Div -> "/" | Mod -> "%"
  | Lt -> "<" | Gt -> ">" | Le -> "<=" | Ge -> ">=" | Eq -> "==" | Ne -> "!="
  | Or -> "||" | And -> "&&"
  | Bor -> "|" | Bxor -> "^" | Band -> "&" | Shr -> ">>" | Shl -> "<<"

(* A position in the function's own file is line:column. *)
let loc_text ~file (loc : Ast.loc) =
  let own = Ast.source_file_of_loc loc in
  let at = Printf.sprintf "%d:%d" loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  if own = file then at else own ^ ":" ^ at

let sources_text sources =
  let list what = function
    | [] -> ""
    | l -> Printf.sprintf " %s %s" what
             (String.concat ", " (List.map string_of_int l)) in
  match (sources : Expr_types.sources) with
  | No_borrow -> ""
  | Unknown -> " borrows unknown"
  | From { authorities = []; data = [] } -> " borrows no argument"
  | From { authorities; data } ->
      " borrows" ^ list "authority" authorities ^ list "data" data

(* What a call or an operation with a body runs. *)
let runs = function
  | Call { callee; _ } -> Some callee
  | Pool { body; _ } | Protocol { body; _ } -> Some (Direct body)
  | _ -> None

let protocol_text (operation : Device_protocol_registry.operation) =
  match operation with
  | Init -> "init" | Release -> "release"
  | Field_read f -> "field_read " ^ f | Field_write f -> "field_write " ^ f
  | Element_read -> "element_read" | Element_write -> "element_write"
  | Element_bytes { writable } ->
      if writable then "element_bytes" else "element_bytes read-only"
  | Span -> "span"
  | Observe { snapshot } -> if snapshot then "observe snapshot" else "observe"
  | Snapshot_value -> "snapshot_value" | Snapshot_release -> "snapshot_release"
  | Witness_drop -> "witness_drop"
  | Transition { from; targets; witness } ->
      Printf.sprintf "transition %s -> %s%s" from
        (String.concat " | " (List.map (fun (target, hand_over) ->
           target ^ match (hand_over : Device_protocol_registry.hand_over) with
             | Stays -> "" | To_device -> " to device" | To_cpu -> " to CPU") targets))
        (match witness with None -> "" | Some w -> " with " ^ w)

let mask_text = function
  | By_guard -> "masked by guard"
  | By_instruction -> "masked by instruction"
  | By_contract -> "masked by contract"
  | By_exception -> "masked by exception"

let irq_text = function
  | None | Some { before = None; change = None } -> ""
  | Some { before; change } ->
      Printf.sprintf " [interrupts %s%s]"
        (Option.fold ~none:"not known" ~some:mask_text before)
        (match change with
         | None -> ""
         | Some c -> ", " ^ (match c with
             | Irq_mask -> "masks" | Irq_unmask -> "unmasks" | Irq_save -> "saves"
             | Irq_write -> "writes" | Irq_restore -> "restores"
             | Irq_may_unmask -> "may unmask" | Irq_acquire -> "acquires"
             | Irq_release { last } ->
                 if last then "releases" else "releases, order not known"))

(* The text of one operation of [f]. *)
let op_text (f : func) : op -> string =
  let names = Hashtbl.create 16 in
  List.iter (fun l -> Hashtbl.replace names l.local_id l.name) f.locals;
  let local n = Printf.sprintf "%s#%d"
      (Option.value (Hashtbl.find_opt names n) ~default:"?") n in
  let rec place p =
    let root = match p.root with
      | Local n -> local n
      | Global g -> "@" ^ g
      | Pointee o -> Printf.sprintf "(*%s)" (operand_text o) in
    List.fold_left (fun text step -> match step with
      | Field { owner = _; field } -> text ^ "." ^ field
      | Index { index; bounds } ->
          Printf.sprintf "%s[%s %s]" text (operand_text index) (evidence_text bounds)
      | Case { variant; case } -> Printf.sprintf "(%s as %s::%s)" text variant case
      | View_as t -> Printf.sprintf "(%s view %s)" text (type_text t)
      | Under a -> Printf.sprintf "(%s under %s)" text (authority a)) root p.path
  and authority = function
    | Guard { holder; lock = Global_lock l } ->
        Printf.sprintf "guard %s of @%s" (place holder) l
    | Guard { holder; lock = Lock_place l } ->
        Printf.sprintf "guard %s of %s" (place holder) (place l)
    | Guard { holder; lock = Holder } -> "authority " ^ place holder
    | Cpu { holder; masked } ->
        Printf.sprintf "cpu %s, interrupts %s" (place holder) (match masked with
          | None -> "not known"
          | Some m -> mask_text m)
    | Stopped { holder } -> "stopped " ^ place holder
    | Slot_token { holder } -> "token " ^ place holder in
  let args os = String.concat ", " (List.map operand_text os) in
  let optional what = function
    | None -> "" | Some e -> Printf.sprintf " %s %s" what (evidence_text e) in
  function
    | Storage_live n -> "storage_live " ^ local n
    | Storage_dead n -> "storage_dead " ^ local n
    | Load (p, a, use) ->
        let use = match use with
          | Copy -> "copy" | Move -> "move"
          | Reborrow (k, ph) ->
              Printf.sprintf "reborrow %s%s" (kind_text k) (phase_text ph) in
        Printf.sprintf "load %s %s %s" use (access_text a) (place p)
    | Store (p, a, o) ->
        Printf.sprintf "store %s %s := %s" (access_text a) (place p) (operand_text o)
    | Borrow (k, ph, p) ->
        Printf.sprintf "borrow %s%s %s" (kind_text k) (phase_text ph) (place p)
    | Subslice { kind; phase; base; lo; hi; bounds } ->
        Printf.sprintf "subslice %s%s %s[%s..<%s %s]" (kind_text kind)
          (phase_text phase) (place base) (operand_text lo) (operand_text hi)
          (evidence_text bounds)
    | Activate n -> Printf.sprintf "activate %%%d" n
    | Binary { operator; left; right; operand_ty; nonzero } ->
        Printf.sprintf "binary %s %s %s on %s%s" (operand_text left)
          (binop_text operator) (operand_text right) (type_text operand_ty)
          (optional "nonzero" nonzero)
    | Bitnot o -> "bitnot " ^ operand_text o
    | Convert { operand; from; explicit; range } ->
        Printf.sprintf "convert%s %s from %s%s"
          (if explicit then "" else " implicit") (operand_text operand)
          (type_text from) (optional "range" range)
    | Aggregate (kind, os) ->
        let name = match kind with
          | Struct_value s -> "struct " ^ s
          | Array_value -> "array"
          | Tuple_value -> "tuple"
          | Variant_value (v, c) -> Printf.sprintf "variant %s::%s" v c in
        Printf.sprintf "aggregate %s {%s}" name (args os)
    | Component (o, n) -> Printf.sprintf "component %d of %s" n (operand_text o)
    | Length o -> "length " ^ operand_text o
    | Discriminant p -> "discriminant " ^ place p
    | Slice_equal (a, b) ->
        Printf.sprintf "slice_equal %s, %s" (operand_text a) (operand_text b)
    | Compute (f, os) ->
        let name = match f with
          | Min -> "min" | Max -> "max" | Wrapping_mul -> "wrapping_mul"
          | Checked_add -> "checked_add" | Checked_mul -> "checked_mul" in
        Printf.sprintf "compute %s(%s)" name (args os)
    | Copy_range { target; source } ->
        Printf.sprintf "copy_range %s := %s" (operand_text target) (operand_text source)
    | Zero_range o -> "zero_range " ^ operand_text o
    | Assume_init o -> "assume_init " ^ operand_text o
    | Expect_case { value; variant; case } ->
        Printf.sprintf "expect_case %s %s::%s" (operand_text value) variant case
    | Fence f -> "fence " ^ (match f with
        | Signal_fence -> "signal" | Dma_publish -> "dma_publish"
        | Dma_consume -> "dma_consume")
    | Cpu_event e -> "cpu_event " ^ (match e with Wait -> "wait" | Notify -> "notify")
    | Machine { spec; operands } ->
        Printf.sprintf "machine %s(%s)" spec.name (args operands)
    | Atomic_op { spec; address; operands } ->
        Printf.sprintf "atomic %s (*%s)%s" spec.name (operand_text address)
          (if operands = [] then "" else " with " ^ args operands)
    | Mint (kind, os) ->
        let what, name = match kind with
          | Struct_mint s -> "struct", s | View_mint v -> "view", v
          | Cpu_mint s -> "cpu", s in
        Printf.sprintf "mint %s %s {%s}" what name (args os)
    | Consume { authority; ends } ->
        Printf.sprintf "consume%s %s" (if ends then "" else " to callee")
          (operand_text authority)
    | Exchange (p, o) -> Printf.sprintf "exchange %s := %s" (place p) (operand_text o)
    | Cpu_begin n -> "cpu_begin " ^ local n
    | Cpu_end n -> "cpu_end " ^ local n
    | Pool { spec; body; arguments; sources } ->
        Printf.sprintf "pool %s%s %s(%s)%s by %s"
          (Region_spec.action_text spec.action)
          (if spec.unproven then " unproven" else "") spec.name (args arguments)
          (sources_text sources) body
    | Protocol { protocol; operation; body; arguments; sources } ->
        Printf.sprintf "protocol %s %s (%s)%s by %s" protocol
          (protocol_text operation) (args arguments) (sources_text sources) body
    | Publish p ->
        (match p with
         | Publish_begin o -> "publish_begin " ^ operand_text o
         | Publish_commit { token; sequence } ->
             Printf.sprintf "publish_commit %s at %s" (operand_text token)
               (operand_text sequence)
         | Publish_abandon o -> "publish_abandon " ^ operand_text o
         | Publish_copy { source; target; scratch } ->
             Printf.sprintf "publish_copy %s := %s%s" (operand_text target)
               (operand_text source)
               (match scratch with
                | None -> "" | Some o -> " through " ^ operand_text o))
    | Dma d ->
        let work = function
          | Clean -> "clean" | Prepare_rx -> "prepare_rx" | Finish_rx -> "finish_rx" in
        let direction = function
          | To_device -> "to device" | From_device -> "from device" in
        (match d with
         | Cache { work = w; address; length } ->
             Printf.sprintf "dma cache %s %s, %s" (work w) (operand_text address)
               (operand_text length)
         | Region_cache { work = w; region; element } ->
             Printf.sprintf "dma cache %s region %s%s" (work w) (operand_text region)
               (match element with
                | None -> "" | Some o -> Printf.sprintf " element %s" (operand_text o))
         | Own_lines o -> "dma own_lines " ^ operand_text o
         | Dma_begin { record; direction = d; token } ->
             Printf.sprintf "dma begin %s %s %s" (direction d) record (operand_text token)
         | Dma_finish { record; direction = d; token } ->
             Printf.sprintf "dma finish %s %s %s" (direction d) record (operand_text token)
         | Cpu_slice { record; token } ->
             Printf.sprintf "dma cpu_slice %s %s" record (operand_text token)
         | Device_span { record; token; offset; length } ->
             Printf.sprintf "dma device_span %s %s at %s length %s" record
               (operand_text token) (operand_text offset) (operand_text length)
         | Region_span { region; first; count } ->
             Printf.sprintf "dma region_span %s at %s count %s" (operand_text region)
               (operand_text first) (operand_text count)
         | Span_address o -> "dma span_address " ^ operand_text o
         | Span_length o -> "dma span_length " ^ operand_text o)
    | Io_span s ->
        (match s with
         | Io_read_span o -> "io_read_span " ^ operand_text o
         | Io_write_span o -> "io_write_span " ^ operand_text o
         | Io_span_length o -> "io_span_length " ^ operand_text o
         | Io_span_end o -> "io_span_end " ^ operand_text o
         | Io_readv { fd; spans } ->
             Printf.sprintf "io_readv %s (%s)" (operand_text fd) (args spans)
         | Io_writev { fd; spans } ->
             Printf.sprintf "io_writev %s (%s)" (operand_text fd) (args spans))
    | Call { callee; arguments; sources } ->
        let callee = match callee with
          | Direct k -> k
          | Extern n -> "extern " ^ n
          | Indirect o -> Printf.sprintf "indirect %s" (operand_text o) in
        Printf.sprintf "call %s(%s)%s" callee (args arguments) (sources_text sources)

let term_text = function
  | Goto n -> Printf.sprintf "goto bb%d" n
  | Branch (o, yes, no) ->
      Printf.sprintf "branch %s bb%d else bb%d" (operand_text o) yes no
  | Switch { on; cases; default } ->
      let label = function
        | Case_int n -> Int64.to_string n
        | Case_name (e, c) -> e ^ "::" ^ c in
      Printf.sprintf "switch %s {%s}" (operand_text on)
        (String.concat ", " (List.map (fun (ls, n) ->
           Printf.sprintf "%s: bb%d" (String.concat " | " (List.map label ls)) n)
           cases
         @ match default with
           | None -> [] | Some n -> [Printf.sprintf "_: bb%d" n]))
  | Return None -> "return"
  | Return (Some o) -> "return " ^ operand_text o
  | Unreachable -> "unreachable"

(* An instruction as a report shows it. *)
let instr_text f (i : instr) =
  match i.ty with
  | Some ty -> Printf.sprintf "%%%d = %s : %s" i.id (op_text f i.op) (type_text ty)
  | None -> Printf.sprintf "%d: %s" i.id (op_text f i.op)

let func_text (f : func) : string =
  let b = Buffer.create 4096 in
  let line fmt = Printf.ksprintf (fun s ->
    Buffer.add_string b s; Buffer.add_char b '\n') fmt in
  let file = Ast.source_file_of_loc f.def_loc in
  let at = loc_text ~file in
  let names = Hashtbl.create 16 in
  List.iter (fun l -> Hashtbl.replace names l.local_id l.name) f.locals;
  let local n = Printf.sprintf "%s#%d"
      (Option.value (Hashtbl.find_opt names n) ~default:"?") n in
  let op = op_text f in
  line "fn %s -> %s%s%s at %s:%s" f.key (type_text f.ret)
    (match f.tied_to with
     | From { authorities; data } -> Printf.sprintf " tied to (%s)" (String.concat ", "
         (List.map string_of_int (authorities @ data)))
     | No_borrow | Unknown -> "")
    (if f.effects = [] then ""
     else Printf.sprintf " !{%s}" (String.concat ", " f.effects))
    file (at f.def_loc);
  List.iter (fun l ->
    let kind = match l.kind with
      | Param Owned -> "param" | Param Borrowed -> "param borrow"
      | Param Borrowed_mut -> "param borrow mut" | Param Sunk -> "param sink"
      | Binding -> "let" | Slot -> "slot" in
    line "  %s %s: %s%s" kind (local l.local_id) (type_text l.local_ty)
      (match l.align with None -> "" | Some n -> Printf.sprintf " align(%d)" n))
    f.locals;
  List.iter (fun s ->
    line "  unsafe u%d%s at %s" s.scope_id
      (match s.parent with None -> "" | Some p -> Printf.sprintf " in u%d" p)
      (at s.scope_loc)) f.scopes;
  List.iter (fun block ->
    line "bb%d:" block.label;
    List.iter (fun i ->
      let tail = Printf.sprintf "%s  ; %s%s" (irq_text i.irq) (at i.loc)
          (match i.scope with None -> "" | Some n -> Printf.sprintf " u%d" n) in
      match i.ty with
      | Some ty -> line "  %%%d = %s : %s%s" i.id (op i.op) (type_text ty) tail
      | None -> line "  %d: %s%s" i.id (op i.op) tail) block.instrs;
    line "  %s  ; %s" (term_text block.term) (at block.term_loc)) f.blocks;
  Buffer.contents b

let rec initial_text = function
  | Zero -> "zero"
  | Constant (c, ty) -> operand_text (Const (c, ty))
  | Converted { value; ty } ->
      Printf.sprintf "%s as %s" (initial_text value) (type_text ty)
  | Negated { value; _ } -> Printf.sprintf "-(%s)" (initial_text value)
  | Composed (_, parts) ->
      Printf.sprintf "{%s}" (String.concat ", " (List.map initial_text parts))
  | File_bytes path -> Printf.sprintf "file %S" path
  | Dma_owner record -> "CPU token of " ^ record

(* Everything of a program except its functions, one item on each line. *)
let program_text (p : program) : string =
  let b = Buffer.create 4096 in
  let line fmt = Printf.ksprintf (fun s ->
    Buffer.add_string b s; Buffer.add_char b '\n') fmt in
  let kind = function Ast.KindLinear -> "linear " | Ast.KindAffine -> "affine "
    | Ast.KindPlain -> "" in
  let statics = function
    | [] -> ""
    | ps -> Printf.sprintf "[%s]" (String.concat ", "
        (List.map (fun (n, t) -> n ^ ": " ^ type_text t) ps)) in
  let align = function None -> "" | Some n -> Printf.sprintf " align %d" n in
  let role = function
    | Io -> " io" | Publication -> " publish" | Fixed_dma -> " dma_fixed"
    | Per_cpu -> " per_cpu" in
  List.iter (function
    | Struct { name; kind = k; statics = ps; fields; packed; align = a; roles } ->
        line "%sstruct%s%s %s%s { %s }%s"
          (match k with None -> "" | Some k -> kind k)
          (String.concat "" (List.map role roles)) (if packed then " packed" else "")
          name (statics ps)
          (String.concat "; " (List.map (fun (f, t) -> f ^ ": " ^ type_text t) fields))
          (align a)
    | Enum { name; underlying; cases; open_ } ->
        line "enum %s: %s { %s%s }" name (type_text underlying)
          (String.concat "; " (List.map (fun (c, v) -> Printf.sprintf "%s = %s" c (Exact_int.to_string v)) cases))
          (if open_ then "; _" else "")
    | Variant { name; types; statics = ps; cases; must_use } ->
        line "%svariant %s%s%s { %s }" (if must_use then "must_use " else "") name
          (match types with
           | [] -> "" | ts -> Printf.sprintf "(%s)" (String.concat ", " ts))
          (statics ps)
          (String.concat "; " (List.map (fun (c, payload) -> match payload with
             | None -> c | Some t -> Printf.sprintf "%s(%s)" c (type_text t)) cases))
    | View { name; kind = k; statics = ps } -> line "%sview %s%s" (kind k) name (statics ps)
    | Opaque { name; kind = k } -> line "%sopaque %s" (kind k) name) p.declarations;
  List.iter (function
    | External_function { name; params; ret; effects } ->
        line "extern fn %s(%s) -> %s%s" name
          (String.concat ", " (List.map (function
             | Some t -> type_text t | None -> "?") params))
          (match ret with None -> "void" | Some t -> type_text t)
          (match effects with
           | [] -> "" | es -> Printf.sprintf " !{%s}" (String.concat ", " es))
    | External_symbol name -> line "extern symbol %s" name) p.externals;
  List.iter (fun g ->
    line "global%s @%s: %s%s = %s  ; %s:%d" (if g.writable then " mut" else "")
      g.global_name (type_text g.global_ty) (align g.global_align)
      (initial_text g.initial) (Ast.source_file_of_loc g.global_loc)
      g.global_loc.pos_lnum) p.globals;
  let parts ps = String.concat ", " (List.map (fun (k, v) -> k ^ " " ^ v) ps) in
  List.iter (function
    | Entry key -> line "entry %s" key
    | Vector { slot; target } -> line "entry vector %d %s" slot target
    | Exception_entry { symbol; parts = ps } -> line "entry exception %s (%s)" symbol (parts ps)
    | Exception_restore { symbol; parts = ps } ->
        line "entry restore %s (%s)" symbol (parts ps)) p.entries;
  Buffer.contents b
