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
  | View_as of Ast.type_expr  (* the same bytes read as another type *)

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
  | Cpu_begin of int                 (* preempt_off: the local is the CPU's *)
  | Cpu_end of int                   (* borrows derived from it end *)
  | Call of { callee : callee; arguments : operand list;
              sources : Expr_types.sources }
  | Pool of { spec : Region_spec.t;  (* a region or pool operation *)
              body : string;         (* the definition key of its body *)
              arguments : operand list;
              sources : Expr_types.sources }

type instr = {
  id : int;
  loc : Ast.loc;
  scope : int option;           (* the innermost unsafe scope *)
  ty : Ast.type_expr option;    (* of the result *)
  op : op;
  irq : irq_note option;
      (* on every Call and Pool, and on what changes or reads the mask *)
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
  locals : local list;
  scopes : scope list;
  blocks : block list;  (* the first one is the entry *)
}

(* ---- Traversal ---------------------------------------------------------- *)

let authority_places = function
  | Guard { holder; lock = Lock_place p } -> [holder; p]
  | Guard { holder; lock = Global_lock _ }
  | Cpu { holder; _ } | Stopped { holder } | Slot_token { holder } -> [holder]

(* A place and the places of the authorities it is reached with. *)
let rec nested_places place =
  place :: List.concat_map (function
    | Under a -> List.concat_map nested_places (authority_places a)
    | Field _ | Index _ | Case _ | View_as _ -> []) place.path

let place_operands place =
  List.concat_map (fun place ->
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
  List.concat_map place_operands (op_places op) @
  (match op with
   | Storage_live _ | Storage_dead _ | Load _ | Borrow _ | Discriminant _
   | Cpu_begin _ | Cpu_end _ -> []
   | Mint (_, os) -> os
   | Consume { authority = o; _ } | Exchange (_, o) | Store (_, _, o) | Bitnot o | Convert { operand = o; _ }
   | Component (o, _) | Length o | Zero_range o | Assume_init o -> [o]
   | Copy_range { target; source } -> [target; source]
   | Compute (_, os) | Machine { operands = os; _ } -> os
   | Fence _ | Cpu_event _ -> []
   | Subslice { lo; hi; _ } -> [lo; hi]
   | Activate n -> [Value n]
   | Binary { left; right; _ } | Slice_equal (left, right) -> [left; right]
   | Aggregate (_, os) -> os
   | Atomic_op { address; operands; _ } -> address :: operands
   | Pool { arguments; _ } -> arguments
   | Call { callee; arguments; _ } ->
       (match callee with Indirect o -> [o] | Direct _ | Extern _ -> [])
       @ arguments)

let term_operands = function
  | Branch (o, _, _) | Switch { on = o; _ } | Return (Some o) -> [o]
  | Goto _ | Return None | Unreachable -> []

let successors = function
  | Goto b -> [b]
  | Branch (_, a, b) -> [a; b]
  | Switch { cases; default; _ } -> List.map snd cases @ Option.to_list default
  | Return _ | Unreachable -> []

(* Each problem is a defect of the lowering, not of the program. *)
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
  (* Lowering numbers a value before every instruction that uses it, and a
     value is used only in the blocks its definition dominates. A forward
     walk with the intersection of the predecessors' values checks both. *)
  let results = Hashtbl.create 64 in
  List.iter (fun b -> List.iter (fun i ->
    if Hashtbl.mem results i.id then bad "%%%d is defined twice" i.id;
    Hashtbl.replace results i.id i) b.instrs) f.blocks;
  let module S = Set.Make (Int) in
  let entry_values : (int, S.t) Hashtbl.t = Hashtbl.create 16 in
  let after b start = List.fold_left (fun s i ->
    if i.ty = None then s else S.add i.id s) start b.instrs in
  let rec flow work = match work with
    | [] -> ()
    | (label, incoming) :: rest ->
        let known = match Hashtbl.find_opt entry_values label with
          | None -> Some incoming
          | Some old ->
              let met = S.inter old incoming in
              if S.equal met old then None else Some met in
        (match known, Hashtbl.find_opt blocks label with
         | None, _ -> flow rest
         | Some _, None -> bad "bb%d does not exist" label; flow rest
         | Some values, Some b ->
             Hashtbl.replace entry_values label values;
             let out = after b values in
             flow (List.map (fun n -> (n, out)) (successors b.term) @ rest)) in
  (match f.blocks with
   | [] -> bad "no blocks"
   | entry :: _ -> flow [(entry.label, S.empty)]);
  List.iter (fun b ->
    let start = Option.value (Hashtbl.find_opt entry_values b.label)
        ~default:S.empty in
    let live = ref start in
    let reachable = Hashtbl.mem entry_values b.label in
    let use where = function
      | Value n when not (Hashtbl.mem results n) -> bad "%s uses undefined %%%d" where n
      | Value n when reachable && not (S.mem n !live) ->
          bad "%s uses %%%d before it is computed" where n
      | _ -> () in
    let check_root where p = match p.root with
      | Local n when not (Hashtbl.mem locals n) -> bad "%s names undeclared local #%d" where n
      | _ -> () in
    List.iter (fun i ->
      let where = Printf.sprintf "instruction %d" i.id in
      List.iter (use where) (op_operands i.op);
      List.iter (check_root where)
        (List.concat_map nested_places (op_places i.op));
      (match i.op with
       | (Storage_live n | Storage_dead n | Cpu_begin n | Cpu_end n)
         when not (Hashtbl.mem locals n) -> bad "%s names undeclared local #%d" where n
       | _ -> ());
      if i.ty <> None then live := S.add i.id !live) b.instrs;
    List.iter (use (Printf.sprintf "bb%d's terminator" b.label))
      (term_operands b.term);
    List.iter (fun n -> if not (Hashtbl.mem blocks n) then
      bad "bb%d leads to bb%d, which does not exist" b.label n)
      (successors b.term)) f.blocks;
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
  | TypeFn (args, ret, effects) ->
      Printf.sprintf "fn%s(%s) -> %s"
        (match effects with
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
    | Cpu { holder; masked } ->
        Printf.sprintf "cpu %s, interrupts %s" (place holder) (match masked with
          | None -> "not known"
          | Some m -> mask_text m)
    | Stopped { holder } -> "stopped " ^ place holder
    | Slot_token { holder } -> "token " ^ place holder in
  let args os = String.concat ", " (List.map operand_text os) in
  let optional what = function
    | None -> "" | Some e -> Printf.sprintf " %s %s" what (evidence_text e) in
  let op = function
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
    | Call { callee; arguments; sources } ->
        let callee = match callee with
          | Direct k -> k
          | Extern n -> "extern " ^ n
          | Indirect o -> Printf.sprintf "indirect %s" (operand_text o) in
        Printf.sprintf "call %s(%s)%s" callee (args arguments) (sources_text sources) in
  line "fn %s -> %s%s at %s:%s" f.key (type_text f.ret)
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
    let term = match block.term with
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
      | Unreachable -> "unreachable" in
    line "  %s  ; %s" term (at block.term_loc)) f.blocks;
  Buffer.contents b
