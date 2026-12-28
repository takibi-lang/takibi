(* GitHub issue #2133: lowering of type-checked functions into the common IR
   (lib/ir.ml). docs/COMMON_IR.md gives the mapping and the order rules.

   Every type and proof here is read from the checker (Expr_types,
   Types.func_info and Type_inf's proof tables); nothing is inferred again.
   A construct without a lowering is reported by name. It never becomes an
   instruction. *)

open Ast
module StringMap = Types.StringMap

type unsupported = { construct : string; at : loc }

exception Unsupported of unsupported

let unsupported at fmt =
  Printf.ksprintf (fun construct -> raise (Unsupported { construct; at })) fmt

(* ---- The program around one function ------------------------------------ *)

type callee_info = {
  params : type_expr option list;
  noreturn : bool;
  external_ : bool;
  file : string;     (* where it is defined *)
}

type context = {
  types : Types.program_types;
  callees : (string, callee_info) Hashtbl.t;       (* by definition key *)
  externs : (string, callee_info) Hashtbl.t;       (* by name *)
  consts : (string, type_expr * expr) Hashtbl.t;
  global_types : (string, type_expr) Hashtbl.t;    (* as written *)
  mask_effect : string -> Ir_interrupts.effect_;
}

(* Definitions the compiler writes have a file name no source path can
   have: `<builtin region>`, `<protocol NAME>`, `<compiler: ...>`. *)
let is_generated file = String.starts_with ~prefix:"<" file

let context (types : Types.program_types) (prog : toplevel list) =
  let callees = Hashtbl.create 256 and externs = Hashtbl.create 16 in
  let consts = Hashtbl.create 64 and global_types = Hashtbl.create 64 in
  let info params effects external_ loc = {
    params = List.map snd params;
    noreturn = List.mem "noreturn" (Option.value effects ~default:[]);
    external_; file = source_file_of_loc loc } in
  List.iter (function
    | FuncDef f ->
        Hashtbl.replace callees (Call_graph.definition_key types f)
          (info f.params f.effects false f.def_loc)
    | ExternFuncDef (name, params, _, effects, loc) ->
        Hashtbl.replace externs name (info params effects true loc)
    | ConstDef (name, ty, init, _) -> Hashtbl.replace consts name (ty, init)
    | LetDef (name, Some ty, _, _, _, _, _) -> Hashtbl.replace global_types name ty
    | _ -> ()) prog;
  { types; callees; externs; consts; global_types;
    mask_effect = Ir_interrupts.effects types prog }

(* ---- Types --------------------------------------------------------------- *)

(* What a value of this type is at run time: erased identities, parameter
   modes and `io` are looked through. *)
let rec shape = function
  | TypeSingleton (t, _) | TypeBorrow t | TypeBorrowMut t | TypeSink t
  | TypeIo t | TypeExists (_, _, t) -> shape t
  | t -> t

(* Two types with the same [bare] form differ only in facts or erased
   arguments, so passing one for the other is not an operation. *)
let rec bare t = match shape t with
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> bare base
  | TypeAlignedPtr (_, t) | TypePtr t -> TypePtr (bare_pointee t)
  | TypeSlice (t, _, access) -> TypeSlice (bare t, 0, access)
  | TypeArray (t, n) -> TypeArray (bare t, n)
  | TypeRef t -> TypeRef (bare t)
  | TypeRefMut t -> TypeRefMut (bare t)
  | TypeIndexed (s, _) -> TypeNamed s
  | TypeView (s, _) -> TypeView (s, [])
  | TypeVariant (s, _, targs) -> TypeVariant (s, [], List.map bare targs)
  | TypeTuple ts -> TypeTuple (List.map bare ts)
  | TypeFn (args, ret, _) -> TypeFn (List.map bare args, bare ret, safe_row None)
  | t -> t

(* `*io T` and `*T` are different: their accesses are. *)
and bare_pointee = function
  | TypeIo t -> TypeIo (bare t)
  | t -> bare t

let rec map_statics f t =
  let ty = map_statics f in
  let rec arg = function
    | StaticName n -> StaticName (f n)
    | StaticAdd (a, b) -> StaticAdd (arg a, arg b)
    | StaticSub (a, b) -> StaticSub (arg a, arg b)
    | StaticMul (a, b) -> StaticMul (arg a, arg b)
    | (StaticGlobal _ | StaticInt _ | StaticEnum _) as a -> a in
  match t with
  | TypePtr t -> TypePtr (ty t)
  | TypeIo t -> TypeIo (ty t)
  | TypeAlignedPtr (n, t) -> TypeAlignedPtr (n, ty t)
  | TypeArray (t, n) -> TypeArray (ty t, n)
  | TypeSlice (t, n, a) -> TypeSlice (ty t, n, a)
  | TypeFn (args, ret, e) -> TypeFn (List.map ty args, ty ret, e)
  | TypeView (s, args) -> TypeView (s, List.map arg args)
  | TypeIndexed (s, args) -> TypeIndexed (s, List.map arg args)
  | TypeVariant (s, args, targs) ->
      TypeVariant (s, List.map arg args, List.map ty targs)
  | TypeExists (n, sort, body) -> TypeExists (n, sort, ty body)
  | TypeSingleton (t, a) -> TypeSingleton (ty t, arg a)
  | TypeRefined (lo, hi, base, n) -> TypeRefined (lo, hi, ty base, n)
  | TypeMultiple (n, t) -> TypeMultiple (n, ty t)
  | TypeBorrow t -> TypeBorrow (ty t)
  | TypeBorrowMut t -> TypeBorrowMut (ty t)
  | TypeSink t -> TypeSink (ty t)
  | TypeRef t -> TypeRef (ty t)
  | TypeRefMut t -> TypeRefMut (ty t)
  | TypeTuple ts -> TypeTuple (List.map ty ts)
  | t -> t

let is_owning t = Type_inf.is_linear_type t || Type_inf.is_affine_type t

let rec is_must_use t = match shape t with
  | TypeVariant (name, _, _) -> Hashtbl.mem Type_inf.must_use_variants name
  | TypeTuple ts -> List.exists is_must_use ts
  | _ -> false

(* For the messages of the analyses: what kind of owner a type is, and a
   place as an error at [from] names it. *)
let kind_word t =
  if Type_inf.is_linear_type t then "linear"
  else if is_must_use t then "must-use" else "affine"

let seen_from (from : loc) (at : loc) =
  if at.pos_fname = from.pos_fname then Printf.sprintf "line %d" at.pos_lnum
  else Printf.sprintf "%s:%d" (source_file_of_loc at) at.pos_lnum

let struct_name t = match shape t with
  | TypeNamed s | TypeIndexed (s, _) -> Some s
  | _ -> None

(* The type a pointer, reference or slice refers to. *)
let pointee t = match shape t with
  | TypePtr t | TypeAlignedPtr (_, t) | TypeRef t | TypeRefMut t
  | TypeSlice (t, _, _) -> Some t
  | _ -> None

let is_io = function TypeIo _ -> true | _ -> false

(* ---- One function --------------------------------------------------------- *)

(* An open scope: its live locals, and what the program must still do when
   control leaves it early (the end of a preempt_off block). *)
type frame = { live : int list; leave : (loc -> unit) option }

let no_frame = { live = []; leave = None }

type loop = { break_to : int; continue_to : int; depth : int }

type state = {
  ctx : context;
  key : string;
  file : string;
  info : Types.func_info;
  statics : (string, string) Hashtbl.t;
  locals : (int, Ir.local) Hashtbl.t;
  value_types : (int, type_expr) Hashtbl.t;
  written : (int, type_expr) Hashtbl.t;  (* the type a local is declared with *)
  mutable next_local : int;
  mutable next_id : int;
  mutable next_block : int;
  mutable label : int;                (* the block being filled *)
  mutable instrs : Ir.instr list;     (* its instructions, newest first *)
  mutable blocks : Ir.block list;     (* finished, newest first *)
  mutable scopes : Ir.scope list;     (* newest first *)
  mutable scope : int option;
  named_in : (int, int) Hashtbl.t;
      (* `unsafe { *p }.f`: the pointer, and the scope that names its place *)
  mutable frames : frame list;        (* innermost first *)
  mutable loops : loop list;
  mutable checked : bool;             (* `unsafe` does not waive a check here *)
  mutable stopped : Ir.place option;  (* the stop authority of a stopped_* place *)
  mutable yield_to : Ir.place option; (* the let-match being lowered *)
  mutable unsupported : unsupported list;
}

(* How a value is wanted. [reserve] collects the exclusive borrows made as an
   argument (E4). [shared] says the destination takes a shared borrow, so a
   writable reference or slice is lent, not passed on. *)
type want = { reserve : int list ref option; shared : bool }

let plain = { reserve = None; shared = false }

(* `__static17` counts over the whole compilation, so another function would
   change this one's text. *)
let clean st t =
  map_statics (fun name ->
    if not (String.starts_with ~prefix:"__static" name) then name
    else match Hashtbl.find_opt st.statics name with
      | Some short -> short
      | None ->
          let short = Printf.sprintf "'%d" (Hashtbl.length st.statics) in
          Hashtbl.add st.statics name short; short) t

let recorded st table e =
  Option.map (fun t -> clean st (Types.to_ast t)) (Expr_types.Table.find_opt table e)

let actual st (e : expr) = match recorded st Expr_types.actual e with
  | Some t when Local_bindings.Expr_table.mem st.ctx.types.open_operands e ->
      bare t (* the range is the one of the whole expression (#2314) *)
  | Some t -> t
  | None -> unsupported e.loc "internal: the checker recorded no type here"

let emit st loc ?ty op =
  let id = st.next_id in
  st.next_id <- id + 1;
  Option.iter (Hashtbl.replace st.value_types id) ty;
  (* A place that `unsafe` names is read there, whatever part is taken. *)
  let scope = match op with
    | Ir.Load ({ root = Pointee (Value p); _ }, _, _)
    | Discriminant { root = Pointee (Value p); _ } when Hashtbl.mem st.named_in p ->
        Hashtbl.find_opt st.named_in p
    | _ [@catch_all "only a load and a discriminant read a place"] -> st.scope in
  st.instrs <- { Ir.id; loc; scope; ty; op; irq = None } :: st.instrs;
  id

let value_of st loc ty op = Ir.Value (emit st loc ~ty op)
let perform st loc op = ignore (emit st loc op)

let new_block st =
  let label = st.next_block in
  st.next_block <- label + 1; label

(* Ends the current block; the next instruction needs [start]. *)
let finish st loc term =
  st.blocks <- { Ir.label = st.label; instrs = List.rev st.instrs; term;
                 term_loc = loc } :: st.blocks;
  st.instrs <- []

let start st label = st.label <- label

let goto_and_start st loc label = finish st loc (Ir.Goto label); start st label

(* What follows a `return`, `break`, `continue` or noreturn call. *)
let finish_dead st loc term = finish st loc term; start st (new_block st)

let declare st ?align id name kind local_ty local_loc =
  Hashtbl.replace st.locals id { Ir.local_id = id; name; kind; local_ty; align; local_loc }

let storage_live st loc id =
  perform st loc (Ir.Storage_live id);
  match st.frames with
  | frame :: rest -> st.frames <- { frame with live = id :: frame.live } :: rest
  | [] -> assert false

let slot st loc name ty =
  let id = st.next_local in
  st.next_local <- id + 1;
  declare st id name Ir.Slot ty loc;
  storage_live st loc id;
  { Ir.root = Ir.Local id; path = []; place_ty = ty }

let end_frame st loc frame =
  List.iter (fun id -> perform st loc (Ir.Storage_dead id)) frame.live

let scoped st loc ?leave body =
  st.frames <- { no_frame with leave } :: st.frames;
  body ();
  match st.frames with
  | frame :: rest -> end_frame st loc frame; st.frames <- rest
  | [] -> assert false

(* `break` and `continue` leave the scopes opened inside the loop. *)
let leave_to st loc depth label =
  let rec go frames n = match frames with
    | frame :: rest when n > depth ->
        Option.iter (fun leave -> leave loc) frame.leave;
        end_frame st loc frame; go rest (n - 1)
    | _ -> () in
  go st.frames (List.length st.frames);
  finish_dead st loc (Ir.Goto label)

(* `return` ends every local by itself, but not a preempt_off block. *)
let leave_all st loc =
  List.iter (fun f -> Option.iter (fun leave -> leave loc) f.leave) st.frames

let in_unsafe st loc body =
  let outer = st.scope in
  let scope_id = List.length st.scopes in
  st.scopes <- { Ir.scope_id; parent = outer; scope_loc = loc } :: st.scopes;
  st.scope <- Some scope_id;
  Fun.protect ~finally:(fun () -> st.scope <- outer) body

(* No proof: `unsafe` trusts the program, safe code tests at run time. *)
let evidence st proven =
  if proven then Ir.Proved
  else if st.scope <> None && not st.checked then Ir.Trusted
  else Ir.Checked

(* A control only: the lowering of `&&` and `||` before #2273. *)
let fault_operand_scope = ref false

let unit_value = Ir.Const (Ir.Unit, TypeVoid)

let extend place projection place_ty =
  { place with Ir.path = place.Ir.path @ [projection]; place_ty }

let through pointer place_ty = { Ir.root = Ir.Pointee pointer; path = []; place_ty }

(* The use and result type of a loaded value of type [ty]. *)
let use_of want ty =
  if is_owning ty then (Ir.Move, ty)
  else match shape ty with
    | TypeRefMut t when want.shared -> (Ir.Reborrow (Ir.Shared, Ir.Active), TypeRef t)
    | TypeSlice (t, n, SliceWritable) when want.shared ->
        (Ir.Reborrow (Ir.Shared, Ir.Active), TypeSlice (t, n, SliceReadonly))
    | TypeRefMut _ | TypeSlice (_, _, SliceWritable) ->
        let phase = if want.reserve = None then Ir.Active else Ir.Reserved in
        (Ir.Reborrow (Ir.Exclusive, phase), ty)
    | _ -> (Ir.Copy, ty)

(* Remember a borrow the current call must activate. *)
let reserving want = function
  | Ir.Value id as v ->
      Option.iter (fun pending -> pending := id :: !pending) want.reserve; v
  | v -> v

let load st loc want (place, access) ty =
  let use, ty = use_of want ty in
  let v = value_of st loc ty (Ir.Load (place, access, use)) in
  match use with
  | Ir.Reborrow (Ir.Exclusive, Ir.Reserved) -> reserving want v
  | _ -> v

let borrow st loc want kind place ty =
  let phase = match kind, want.reserve with
    | Ir.Exclusive, Some _ -> Ir.Reserved | _ -> Ir.Active in
  let v = value_of st loc ty (Ir.Borrow (kind, phase, place)) in
  if phase = Ir.Reserved then reserving want v else v

(* The kind of borrow a value of type [ty] is, and its type when the
   destination only takes a shared one. *)
let lent want ty = match shape ty with
  | TypeRefMut t when want.shared -> (Ir.Shared, TypeRef t)
  | TypeSlice (t, n, SliceWritable) when want.shared ->
      (Ir.Shared, TypeSlice (t, n, SliceReadonly))
  | TypeRefMut _ | TypeSlice (_, _, SliceWritable) -> (Ir.Exclusive, ty)
  | TypeRef _ | TypeSlice (_, _, SliceReadonly) -> (Ir.Shared, ty)
  | _ -> (Ir.Raw, ty)

let takes_shared t = match shape t with
  | TypeRef _ | TypeSlice (_, _, SliceReadonly) -> true
  | _ -> false

type variable = Bound of int | Global_var of type_expr | Constant | Function_name

let variable st (e : expr) name =
  match Local_bindings.id_for_expr st.info.bindings e with
  | Some id -> Bound id
  | None ->
      if StringMap.mem (Types.loc_key e.loc) st.ctx.types.function_values then
        Function_name
      else if Hashtbl.mem st.ctx.consts name then Constant
      else match StringMap.find_opt name st.ctx.types.globals with
        | Some ty -> Global_var ty
        | None -> Constant

let int_const n ty = Ir.Const (Ir.Int n, ty)

(* The integer type a counter or a comparison works in. *)
let integer_base t = match shape t with
  | TypeRefined (_, _, base, _) | TypeMultiple (_, base) -> base
  | t -> t

(* The operation behind a call the program wrote as a built-in. *)
let builtin_call st (e : expr) name =
  not (StringMap.mem (Types.loc_key e.loc) st.ctx.types.call_targets)
  && (match e.desc with Call (n, _) -> n = name | _ -> false)

let is_per_cpu_store t = match struct_name t with
  | Some s -> Per_cpu_registry.is_store s
  | None -> false

(* The element type and the declared length of an index base. *)
let index_base st (base : expr) =
  match recorded st Expr_types.place base with
  | Some t -> t
  | None -> actual st base

let index_evidence st (index : expr) limit =
  let known table = Hashtbl.mem table index.loc in
  let by_type () =
    match Type_inf.fold_at_base Types.TUsize index, limit with
    | Some k, Some n -> k >= 0 && k < n
    | None, Some n ->
        (match Option.map shape (Hashtbl.find_opt Type_inf.index_resolved_ty index.loc) with
         | Some (TypeRefined (lo, hi, _, _)) -> lo >= 0 && hi <= n
         | _ -> false)
    | _, None -> false in
  evidence st (known Type_inf.array_index_proven_in_bounds_at
    || Hashtbl.mem Type_inf.arithmetic_array_index_proven_at (st.key, index.loc)
    || Hashtbl.mem Type_inf.runtime_slice_index_proven_at (st.key, index.loc)
    || by_type ())

(* Whether [e] names storage. Anything else is a value and needs a slot
   before a part of it can be named. *)
let rec is_place st (e : expr) = match e.desc with
  | Var name ->
      (match variable st e name with
       | Bound _ | Global_var _ -> true
       | Constant | Function_name -> false)
  | Index _ | Deref _ -> true
  | FieldGet (base, field) ->
      let ty = actual st base in
      (match shape ty, field with
       | TypeSlice _, "len" -> false
       | _ -> pointee ty <> None || is_place st base)
  | Unsafe e -> is_place st e
  | Call (("guarded_ref" | "stopped_read") as name, _) -> builtin_call st e name
  | _ -> false

(* The place [e] names and the access its type asks for. Loads the pointers
   and evaluates the indices on the way, left to right (E1). *)
let rec place_of st (e : expr) : Ir.place * Ir.access =
  let access inherited ty = if inherited || is_io ty then Ir.Volatile else Ir.Plain in
  match e.desc with
  | Var name ->
      (match variable st e name with
       | Bound id ->
           let ty = match Hashtbl.find_opt st.locals id with
             | Some l -> l.local_ty
             | None -> unsupported e.loc "internal: binding '%s' is not declared" name in
           ({ root = Local id; path = []; place_ty = ty }, access false ty)
       | Global_var ty ->
           (* Index adds the authority; without one these are not reached. *)
           if Owned_by_registry.mem name then
             unsupported e.loc "owned_by global '%s' as a whole" name;
           (match shape ty with
            | TypeArray (t, _) when is_per_cpu_store t ->
                (* Every element but the current CPU's is reached that way (#2187). *)
                raise (Types.TypeError (e.loc, Printf.sprintf
                  "per-CPU store '%s' is reached only as `%s[cpu]`, with the current CPU's \
                   authority; its name alone, its address and a slice of it reach every CPU's \
                   element" name name))
            | _ -> ());
           let ty = clean st ty in
           ({ root = Global name; path = []; place_ty = ty }, access false ty)
       | Constant | Function_name -> spill st e)
  | Deref pointer ->
      let ty = actual st pointer in
      let target = target_of pointer ty in
      (through (pointer_value st pointer) target, access false target)
  | FieldGet (base, field) -> field_of st e base field ~guard:None
  | Call ("guarded_ref", [guard; { desc = FieldGet (base, field); _ } as inner])
    when builtin_call st e "guarded_ref" ->
      field_of st inner base field ~guard:(Some (guard, None))
  | Call ("stopped_read", [authority; place]) when builtin_call st e "stopped_read" ->
      stopped_place st authority place
  | Index ({ desc = Var name; _ } as base, index) when needs_authority st base name ->
      let elem, n, ty = match variable st base name with
        | Global_var t ->
            (match shape t with
             | TypeArray (elem, n) -> (clean st elem, n, clean st t)
             | _ -> unsupported e.loc "internal: '%s' is not an array" name)
        | _ -> unsupported e.loc "internal: '%s' is not a global" name in
      let authority =
        if Owned_by_registry.mem name then
          Ir.Slot_token { holder = token_holder st e index }
        else match Per_cpu_registry.rewritten_global index.loc, index.desc with
          | Some _, FieldGet (cpu, _) ->
              (* [Ir_interrupts] fills in the mask. *)
              Ir.Cpu { holder = fst (place_of st cpu); masked = None }
          | _ ->
              match st.stopped with
              | Some holder -> Ir.Stopped { holder }
              | None -> unsupported e.loc
                  "per-CPU storage '%s' without an authority" name in
      let stopped = st.stopped in
      st.stopped <- None;
      let index_v = value st plain index in
      st.stopped <- stopped;
      let bounds = index_evidence st index (Some n) in
      let place = { Ir.root = Global name; path = []; place_ty = ty } in
      (extend (extend place (Index { index = index_v; bounds }) elem)
         (Under authority) elem,
       access false elem)
  | Index (base, index) ->
      let base_ty = index_base st base in
      (match shape base_ty with
       | TypeArray (elem, n) ->
           let place, base_access = place_of st base in
           let index_v = value st plain index in
           (extend place (Index { index = index_v;
              bounds = index_evidence st index (Some n) }) elem,
            access (base_access = Volatile) elem)
       | TypeSlice (elem, n, _) ->
           let pointer = pointer_value st base in
           let index_v = value st plain index in
           (extend (through pointer base_ty) (Index { index = index_v;
              bounds = index_evidence st index (Some n) }) elem,
            access false elem)
       | TypePtr elem | TypeAlignedPtr (_, elem) ->
           let pointer = pointer_value st base in
           let index_v = value st plain index in
           (* A raw pointer has no length: the program vouches for it. *)
           (extend (through pointer base_ty)
              (Index { index = index_v; bounds = Trusted }) elem,
            access false elem)
       | t -> unsupported e.loc "internal: index into '%s'" (Ir.type_text t))
  | Unsafe inner -> in_unsafe st e.loc (fun () ->
      let place, access = place_of st inner in
      (match place.root, st.scope with
       | Pointee (Value p), Some scope when not (Hashtbl.mem st.named_in p) ->
           Hashtbl.replace st.named_in p scope
       | _ [@catch_all "only a place behind a pointer is named"] -> ());
      (place, access))
  | _ -> spill st e

(* `base.field`, with the guard and the mutex argument of an operation that
   takes them. *)
and field_of st (e : expr) base field ~guard : Ir.place * Ir.access =
  let access inherited ty = if inherited || is_io ty then Ir.Volatile else Ir.Plain in
  let base_ty = actual st base in
  let { Expr_types.owner; field_ty } =
    match Expr_types.Table.find_opt Expr_types.field base with
    | Some f -> f
    | None -> unsupported e.loc "internal: the checker recorded no field '.%s'" field in
  let field_ty = clean st (Types.to_ast field_ty) in
  let base_target = Option.value (pointee base_ty) ~default:base_ty in
  let lock = Guarded_registry.lock_of owner field in
  (* A guarded field that stopped_read reaches has no guard: the stopped world
     is the authority (GitHub issue #2135). *)
  let stopped = if lock <> None && guard = None then st.stopped else None in
  if lock <> None && guard = None && stopped = None then
    unsupported e.loc "guarded_by field '%s.%s' without its guard" owner field;
  let authority = Option.map (fun (guard, mutex) ->
    let holder = fst (place_of st guard) in
    let lock = match lock, mutex with
      | Some (Guarded_registry.Own_field l), _ -> `Beside l
      | Some (Authorities _), _ -> `Lock Ir.Holder
      | Some (Global l), _ -> `Lock (Ir.Global_lock l)
      | None, Some { desc = AddrOf mutex; _ } ->
          `Lock (Ir.Lock_place (fst (place_of st mutex)))
      | None, _ -> unsupported e.loc "internal: no lock for '%s.%s'" owner field in
    holder, lock) guard in
  let place, base_access =
    if pointee base_ty <> None then
      (through (pointer_value st base) base_target, access false base_target)
    else place_of st base in
  let block = Ast.TypeNamed owner in
  let place = match struct_name base_target with
    | Some name when name = owner -> place
    | Some token when Publish_registry.record_of_token token = Some owner ->
        (* The token has the record's address. *)
        extend place (View_as block) block
    | Some handle when handle = Type_inf.io_handle_prefix ^ owner ->
        (* The handle holds the address of the register block. *)
        let address = value_of st e.loc TypeUsize
            (Load (extend place (Field { owner = handle; field = "address" })
                     TypeUsize, Plain, Copy)) in
        through (value_of st e.loc (TypePtr (TypeIo block))
          (Convert { operand = address; from = TypeUsize; explicit = false;
                     range = None })) block
    | _ -> unsupported e.loc "internal: field of '%s' in '%s'" owner
             (Ir.type_text base_target) in
  let authority = Option.map (fun (holder, lock) ->
    Ir.Guard { holder; lock = match lock with
      | `Lock l -> l
      | `Beside l ->
          let ty = match StringMap.find_opt owner st.ctx.types.structs with
            | Some (fields, _, _) -> clean st (List.assoc l fields)
            | None -> unsupported e.loc "internal: no struct '%s'" owner in
          Ir.Lock_place (extend place (Field { owner; field = l }) ty) }) authority in
  let place = extend place (Field { owner; field }) field_ty in
  let place = match authority, stopped with
    | Some a, _ -> extend place (Under a) field_ty
    | None, Some holder -> extend place (Under (Stopped { holder })) field_ty
    | None, None -> place in
  (place,
   access (base_access = Volatile || Io_struct_registry.is_io owner) field_ty)

(* A per-CPU store or an owned_by array: an element is reached only with an
   authority. *)
and needs_authority st (base : expr) name =
  match variable st base name with
  | Global_var t ->
      Owned_by_registry.mem name
      || (match shape t with TypeArray (t, _) -> is_per_cpu_store t | _ -> false)
  | _ -> false

(* The `t` of `g[t.f * S + k]`, which the checker marked. *)
and token_holder st (e : expr) (index : expr) =
  let rec find (x : expr) = match x.desc with
    | FieldGet (token, _) when Owned_by_registry.is_select x.loc -> Some token
    | FieldGet (x, _) | Cast (_, x) | Unsafe x -> find x
    | BinOp (_, a, b) -> (match find a with Some t -> Some t | None -> find b)
    | _ -> None in
  match find index with
  | Some token -> fst (place_of st token)
  | None -> unsupported e.loc "internal: no token selects this owned_by element"

and stopped_place st authority place =
  let holder = fst (place_of st authority) in
  (* The checker keeps every bounds check of such a place, even in unsafe. *)
  let outer = st.stopped and scope = st.scope in
  st.stopped <- Some holder;
  if scope <> None then st.checked <- true;
  Fun.protect ~finally:(fun () -> st.stopped <- outer; st.checked <- false)
    (fun () -> place_of st place)

(* place_take and place_put store one content and give the other. The new
   content is built by Generic_variant and has no type of its own. *)
and exchange st (e : expr) (inner : expr) =
  let run guard mutex (target : expr) (replacement : expr) =
    let base, field = match target.desc with
      | FieldGet (b, f) -> (b, f)
      | _ -> unsupported e.loc "internal: a place operation without a field" in
    let place, _ = field_of st target base field ~guard:(Some (guard, mutex)) in
    let name = match shape place.place_ty with
      | TypeVariant (s, _, _) -> s
      | t -> unsupported e.loc "internal: a place of '%s'" (Ir.type_text t) in
    let case, parts = match replacement.desc with
      | EnumVariant (_, case) -> (case, [])
      | VariantCtor (_, case, v) -> (case, [coerced st v])
      | _ -> unsupported e.loc "internal: a place operation without a content" in
    let content = value_of st e.loc place.place_ty
        (Aggregate (Variant_value (name, case), parts)) in
    value_of st e.loc (actual st e) (Exchange (place, content)) in
  match inner.desc with
  | Call (_, [guard; target; replacement]) -> run guard None target replacement
  | Call (_, [guard; mutex; target; replacement]) ->
      run guard (Some mutex) target replacement
  | _ -> unsupported e.loc "internal: an unknown place operation"

(* A value whose part is wanted, for example `make().field`. *)
and spill st (e : expr) =
  let v = value st plain e in
  let place = slot st e.loc "temp" (actual st e) in
  perform st e.loc (Store (place, Plain, v));
  (place, Ir.Plain)

and target_of (e : expr) ty = match pointee ty with
  | Some t -> t
  | None -> unsupported e.loc "internal: dereference of '%s'" (Ir.type_text ty)

(* A pointer used only to reach a place: a plain copy, whose life is that
   access, and not a reborrow. *)
and pointer_value st (e : expr) =
  match e.desc with
  | Unsafe inner -> in_unsafe st e.loc (fun () -> pointer_value st inner)
  | _ when is_place st e ->
      let place, access = place_of st e in
      (match shape place.place_ty with
       | TypeArray _ -> value st plain e
       | _ -> value_of st e.loc
                (Option.value (recorded st Expr_types.actual e) ~default:place.place_ty)
                (Load (place, access, Copy)))
  | _ -> value st plain e

(* The value of [e], converted to what its destination takes. *)
and coerced st ?(reserve = None) (e : expr) =
  match recorded st Expr_types.expected e with
  | None -> value st { plain with reserve } e
  | Some wanted ->
      let wanted = match wanted with TypeIo t -> t | t -> t in
      let v = value st { reserve; shared = takes_shared wanted } e in
      let from = type_of_operand st v in
      if bare from = bare wanted then v
      else match v with
        | Const (Int n, _) -> int_const n wanted
        | _ -> value_of st e.loc wanted
                 (Convert { operand = v; from; explicit = false; range = None })

and type_of_operand st = function
  | Ir.Const (_, ty) -> ty
  | Ir.Value id -> Hashtbl.find st.value_types id

and value st (want : want) (e : expr) : Ir.operand =
  match e.desc with
  | IntLit n -> int_const n (actual st e)
  | BoolLit b -> Const (Bool b, TypeBool)
  | StringLit s -> Const (Str s, actual st e)
  | ByteSliceLit s -> Const (Bytes s, actual st e)
  | Var name when not (is_place st e) ->
      let ty = actual st e in
      (match StringMap.find_opt (Types.loc_key e.loc) st.ctx.types.function_values with
       | Some key -> Const (Function key, ty)
       | None -> int_const (const_value st e name) ty)
  | FieldGet (base, "len")
    when (match shape (actual st base) with TypeSlice _ -> true | _ -> false) ->
      let s = pointer_value st base in
      value_of st e.loc (actual st e) (Length s)
  | Var _ | FieldGet _ | Index _ | Deref _ -> read_place st want e
  | Call (("guarded_ref" | "stopped_read"), _) when is_place st e ->
      read_place st want e
  | AddrOf inner ->
      let kind, ty = lent want (actual st e) in
      let place, _ = place_of st inner in
      borrow st e.loc want kind place ty
  | Unsafe inner -> in_unsafe st e.loc (fun () -> value st want inner)
  | Cast (target, inner) -> cast st want e target inner
  | BinOp ((And | Or), _, _) ->
      let result = slot st e.loc "bool" TypeBool in
      let yes = new_block st and no = new_block st and join = new_block st in
      condition st e yes no;
      let store label b =
        start st label;
        perform st e.loc (Store (result, Plain, Const (Bool b, TypeBool)));
        finish st e.loc (Goto join) in
      store yes true; store no false;
      start st join;
      value_of st e.loc TypeBool (Load (result, Plain, Copy))
  | BinOp (operator, left, right) ->
      let l = value st plain left in
      let r = value st plain right in
      let lt = actual st left and rt = actual st right in
      let operand_ty = match shape rt with
        | TypePtr _ | TypeAlignedPtr _ -> rt | _ -> bare lt in
      let nonzero = match operator with
        | Div | Mod ->
            let known = match r with
              | Const (Int n, _) -> n <> 0L
              | _ -> Hashtbl.mem Type_inf.divisor_proven_nonzero_at right.loc in
            Some (evidence st known)
        | _ -> None in
      value_of st e.loc (actual st e)
        (Binary { operator; left = l; right = r; operand_ty; nonzero })
  | Bnot inner ->
      let v = value st plain inner in
      value_of st e.loc (actual st e) (Bitnot v)
  | EnumVariant (name, case) ->
      let ty = actual st e in
      (match shape ty with
       | TypeVariant _ -> value_of st e.loc ty (Aggregate (Variant_value (name, case), []))
       | _ -> Const (Enum (name, case), ty))
  | VariantCtor (name, case, payload) ->
      let v = coerced st payload in
      value_of st e.loc (actual st e) (Aggregate (Variant_value (name, case), [v]))
  | StructLit _ -> struct_value st e (actual st e)
  | TupleLit parts ->
      let vs = List.map (value st plain) parts in
      value_of st e.loc (actual st e) (Aggregate (Tuple_value, vs))
  | SizeOf t ->
      let ty = actual st e in
      (match Local_bindings.Expr_table.find_opt st.ctx.types.sizeof_decisions e with
       | Some (Some n) -> int_const (Int64.of_int n) ty
       | _ -> Const (Size_of t, ty))
  | OffsetOf (t, field) ->
      let ty = actual st e in
      (match Local_bindings.Expr_table.find_opt st.ctx.types.offsetof_decisions e with
       | Some (Some n) -> int_const (Int64.of_int n) ty
       | _ -> Const (Offset_of (t, field), ty))
  | AlignOf t -> Const (Align_of t, actual st e)
  | ContainsStableOwner t -> Const (Contains_stable_owner t, actual st e)
  | SliceOf (base, lo, hi) ->
      let base_ty = index_base st base in
      let place, raw = match shape base_ty with
        | TypeArray _ -> (fst (place_of st base), false)
        | TypeSlice _ -> (through (pointer_value st base) base_ty, false)
        | _ -> (through (pointer_value st base) base_ty, true) in
      let lo_v = value st plain lo in
      let hi_v = value st plain hi in
      let kind, ty = lent want (actual st e) in
      let bounds = if raw then Ir.Trusted
        else evidence st (Expr_types.Table.mem Expr_types.proven_subslices e) in
      let phase = match kind, want.reserve with
        | Ir.Exclusive, Some _ -> Ir.Reserved | _ -> Ir.Active in
      let v = value_of st e.loc ty
          (Subslice { kind; phase; base = place; lo = lo_v; hi = hi_v; bounds }) in
      if phase = Ir.Reserved then reserving want v else v
  | Assign (target, rhs) ->
      (* E2: the parts of the target, then the value, then the store. *)
      let place, access = place_of st target in
      let v = coerced st rhs in
      perform st e.loc (Store (place, access, v));
      unit_value
  | ViewLit (name, _) -> value_of st e.loc (actual st e) (Mint (View_mint name, []))
  | EmbedFile _ -> unsupported e.loc "embed_file"
  | Call (name, args) -> call st want e name args

and read_place st want (e : expr) =
  let place, access = place_of st e in
  (match shape place.place_ty with
   | TypeArray _ ->
       (* An array read as a value is the address of its first element. *)
       value_of st e.loc (actual st e) (Borrow (Raw, Active, place))
   | _ -> load st e.loc want (place, access) (actual st e))

and const_value st (e : expr) name =
  let folded = match Hashtbl.find_opt st.ctx.consts name with
    | Some (_, { desc = IntLit n; _ }) -> Some n
    | Some (ty, init) ->
        Option.map Int64.of_int (Type_inf.fold_at_base (Types.of_ast ty) init)
    | None -> Option.map Int64.of_int (Const_env.find name) in
  match folded with
  | Some n -> n
  | None -> unsupported e.loc "constant '%s' without a folded value" name

and struct_value st (e : expr) ty =
  let parts = match e.desc with StructLit parts -> parts | _ -> assert false in
  let kind = match shape ty with
    | TypeArray _ -> Ir.Array_value
    | t ->
        (match struct_name t with
         | Some s -> Ir.Struct_value s
         | None -> unsupported e.loc "internal: literal of '%s'" (Ir.type_text t)) in
  let vs = List.map (coerced st ~reserve:None) parts in
  value_of st e.loc ty (match kind with
    | Struct_value s when Per_cpu_registry.authority_name () = Some s ->
        Mint (Cpu_mint s, vs)
    | Struct_value s when is_owning ty -> Mint (Struct_mint s, vs)
    | kind -> Aggregate (kind, vs))

and cast st want (e : expr) target (inner : expr) =
  let ty = actual st e in
  let convert ?range v =
    let from = type_of_operand st v in
    if range = None && bare from = bare ty then v
    else value_of st e.loc ty (Ir.Convert { operand = v; from; explicit = true; range }) in
  let source = shape (actual st inner) in
  (* A literal under a cast may have no type of its own; the checker leaves
     it open and to_ast would call it i32. It is an address or already the
     target's number. *)
  let untyped = match Expr_types.Table.find_opt Expr_types.actual inner with
    | Some t -> (match Types.repr t with Types.TVar _ -> true | _ -> false)
    | None -> false in
  let inner_want = { want with shared = want.shared || takes_shared ty } in
  match shape target, source with
  | target, _ when untyped && (match inner.desc with IntLit _ -> true | _ -> false) ->
      let n = match inner.desc with IntLit n -> n | _ -> assert false in
      let literal_ty = match integer_base target with
        | (TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8 | TypeU16 | TypeU32
          | TypeU64 | TypeIsize | TypeUsize) as t -> t
        | _ -> TypeUsize in
      convert (int_const n literal_ty)
  | TypeSlice _, TypeSlice _ -> convert (value st inner_want inner)
  | TypeSlice _, _ ->
      let kind, ty = lent want ty in
      (match inner.desc with
       | StringLit s -> Const (Bytes s, ty)
       | _ when Hashtbl.mem Type_inf.byte_view_len inner.loc ->
           (* All bytes of what a reference refers to. The checker knows only
              a least length; the size is the target's to say. *)
           let place = through (pointer_value st inner)
               (target_of inner (actual st inner)) in
           borrow st e.loc want kind (extend place (View_as ty) ty) ty
       | Call (name, _) when not (is_place st inner) ->
           unsupported inner.loc "built-in '%s' as a slice" name
       | _ -> borrow st e.loc want kind (fst (place_of st inner)) ty)
  | (TypeRef _ | TypeRefMut _), (TypeRef _ | TypeRefMut _) ->
      convert (value st inner_want inner)
  | (TypeRef t | TypeRefMut t), source ->
      let kind, ty = lent want ty in
      let place = through (pointer_value st inner)
          (Option.value (pointee source) ~default:t) in
      let place = match source with
        | TypeSlice _ -> extend place (View_as t) t  (* a header overlay *)
        | _ -> place in
      borrow st e.loc want kind place ty
  | TypeRefined _, _ ->
      let proven = Local_bindings.Expr_table.mem Type_inf.refined_cast_proven inner in
      let v = value st plain inner in
      convert ~range:(evidence st proven) v
  | _ -> convert (value st plain inner)

and call st _want (e : expr) name args =
  (* `place_take(a[i])` is a region operation with another name. *)
  let name, args = match Generic_variant.place_exchange e with
    | Some { desc = Call (("__places_take" | "__places_put") as name, args); _ } ->
        (name, args)
    | _ -> (name, args) in
  (* Asked for only once the operation is known, so that a built-in the
     checker types in its own way is named, not its missing type. *)
  let result_ty = lazy (actual st e) in
  let pending = ref [] in
  let finish_call ?(modes = []) make arguments sources noreturn =
    List.iter (fun id -> perform st e.loc (Activate id)) (List.rev !pending);
    List.iteri (fun i v -> match v, List.nth_opt modes i with
      | _, Some (Some (TypeBorrow _ | TypeBorrowMut _)) | Ir.Const _, _ -> ()
      | Ir.Value _, mode when is_owning (type_of_operand st v) ->
          let ends = match mode with Some (Some (TypeSink _)) -> true | _ -> false in
          perform st e.loc (Consume { authority = v; ends })
      | _ -> ()) arguments;
    let op = make arguments sources in
    let result = match Lazy.force result_ty with
      | ty when shape ty = TypeVoid -> perform st e.loc op; unit_value
      | ty -> value_of st e.loc ty op in
    if noreturn then begin
      finish_dead st e.loc Unreachable;
      (* The dead block cannot use a value of the finished one. *)
      unit_value
    end else result in
  let to_callee callee arguments sources =
    Ir.Call { callee; arguments; sources } in
  let argument mode (arg : expr) =
    let lend kind lent_ty =
      let place = if is_place st arg then fst (place_of st arg)
        else fst (spill st arg) in
      borrow st arg.loc { plain with reserve = Some pending } kind place
        (clean st lent_ty) in
    match mode with
    | Some (TypeBorrow t as m) when is_owning t -> lend Ir.Shared m
    | Some (TypeBorrowMut _ as m) -> lend Ir.Exclusive m
    | _ -> coerced st ~reserve:(Some pending) arg in
  match StringMap.find_opt (Types.loc_key e.loc) st.ctx.types.call_targets with
  | Some key ->
      let info = match Hashtbl.find_opt st.ctx.callees key with
        | Some info -> info
        | None ->
            match Hashtbl.find_opt st.ctx.externs name with
            | Some info -> info
            | None -> unsupported e.loc "internal: no definition of '%s'" key in
      (* A generated body calls the helpers of its own file as ordinary code.
         Everyone else sees what the operation means. *)
      let make =
        if info.external_ then to_callee (Extern name)
        else if is_generated info.file && info.file <> st.file then begin
          let written = List.hd (String.split_on_char '$' name) in
          let spec = if info.file = Region_builtin.builtin_file
            then Region_spec.find written else None in
          match spec, Hashtbl.find_opt Device_protocol_registry.operations written with
          | Some spec, _ -> fun arguments sources ->
              Ir.Pool { spec; body = key; arguments; sources }
          | None, Some (protocol, operation)
            when info.file = Ast.protocol_file protocol -> fun arguments sources ->
              Ir.Protocol { protocol; operation; body = key; arguments; sources }
          | None, _ -> unsupported e.loc "compiler-generated operation '%s'" written
        end else to_callee (Direct key) in
      let arguments = List.map2 argument info.params args in
      let sources = Option.value ~default:Expr_types.Unknown
          (Hashtbl.find_opt Expr_types.result_sources
             (if info.external_ then name else key)) in
      finish_call ~modes:info.params make arguments sources info.noreturn
  | None when Language_words.is_reserved_function_name name ->
      builtin st e result_ty name args
  | None ->
      let callee : expr = { desc = Var name; loc = e.loc } in
      let load_function place ty =
        value_of st e.loc ty (Ir.Load (place, Ir.Plain, Ir.Copy)) in
      let global = StringMap.find_opt name st.ctx.types.globals in
      match Local_bindings.id_for_expr st.info.bindings e, global with
      | None, None -> builtin st e result_ty name args
      | bound, global ->
          let place = match bound, global with
            | Some id, _ ->
                let l = Hashtbl.find st.locals id in
                { Ir.root = Local id; path = []; place_ty = l.local_ty }
            | None, Some ty -> { Ir.root = Global name; path = []; place_ty = ty }
            | None, None -> unsupported callee.loc "internal: call of '%s'" name in
          let f = load_function place place.place_ty in
          (* The checker's types drop `borrow` and `sink` from a pointer's
             parameters. The type the pointer is declared with has them. *)
          let written = match bound with
            | Some id -> Hashtbl.find_opt st.written id
            | None -> Hashtbl.find_opt st.ctx.global_types name in
          let modes = match Option.map shape written with
            | Some (TypeFn (params, _, _)) -> List.map Option.some params
            | _ -> List.map (fun _ -> None) args in
          let arguments = List.map2 argument modes args in
          (* A function type says nothing about what its result borrows. *)
          let sources = match bare (Lazy.force result_ty) with
            | TypeVoid | TypeBool | TypeI8 | TypeI16 | TypeI32 | TypeI64 | TypeU8
            | TypeU16 | TypeU32 | TypeU64 | TypeIsize | TypeUsize ->
                Expr_types.No_borrow
            | _ -> Expr_types.Unknown in
          finish_call ~modes (to_callee (Indirect f)) arguments sources false

and builtin st (e : expr) result_ty name args =
  let atomic spec address operands =
    let address = match pointee (actual st address) with
      | None when shape (actual st address) <> TypeUsize && is_place st address ->
          (* The cell itself, not a pointer to it. *)
          let place, _ = place_of st address in
          value_of st address.loc (TypePtr place.place_ty) (Borrow (Raw, Active, place))
      | _ -> value st { plain with shared = true } address in
    let operands = List.map (value st plain) operands in
    let op = Ir.Atomic_op { spec; address; operands } in
    match Lazy.force result_ty with
    | ty when shape ty = TypeVoid -> perform st e.loc op; unit_value
    | ty -> value_of st e.loc ty op in
  let intrinsic = Option.value (Atomic_spec.cell_intrinsic name) ~default:name in
  match Atomic_spec.find intrinsic, args with
  | Some spec, address :: operands -> atomic spec address operands
  | _ ->
      let result ty op = value_of st e.loc ty op in
      let action op = perform st e.loc op; unit_value in
      (* Operands of a built-in that borrows are arguments as in a call: an
         exclusive borrow is reserved until the last one is evaluated (E4). *)
      let borrowing args k =
        let pending = ref [] in
        let vs = List.map (fun (shared, arg) ->
          value st { reserve = Some pending; shared } arg) args in
        List.iter (fun id -> perform st e.loc (Activate id)) (List.rev !pending);
        k vs in
      (* An authority is given up, or lent for this operation. *)
      let spend authority = perform st e.loc (Consume { authority; ends = true }) in
      let lend (arg : expr) =
        let place, _ = if is_place st arg then place_of st arg else spill st arg in
        borrow st arg.loc plain Ir.Shared place (TypeBorrow place.place_ty) in
      let compute f = result (actual st e)
          (Compute (f, List.map (value st plain) args)) in
      match name, args with
      | "min", [_; _] -> compute Min
      | "max", [_; _] -> compute Max
      | "wrapping_mul_u32", [_; _] -> compute Wrapping_mul
      | "checked_add_usize", [_; _] -> compute Checked_add
      | "checked_mul_usize", [_; _] -> compute Checked_mul
      | "i32_min", [] -> int_const (-2147483648L) (actual st e)
      | "src_loc", [] -> Const (Src_loc e.loc, TypeSrcLoc)
      | "slice_copy", [target; source] ->
          borrowing [(false, target); (true, source)] (function
            | [target; source] -> result TypeUsize (Copy_range { target; source })
            | _ -> assert false)
      | "slice_eq", [a; b] ->
          borrowing [(true, a); (true, b)] (function
            | [a; b] -> result TypeBool (Slice_equal (a, b))
            | _ -> assert false)
      | "zero_fill", [target] ->
          borrowing [(false, target)] (fun vs -> action (Zero_range (List.hd vs)))
      | "assume_init", [target] ->
          borrowing [(false, target)] (fun vs -> action (Assume_init (List.hd vs)))
      | ("place_take" | "place_put"), _
        when Generic_variant.place_exchange e <> None ->
          exchange st e (Option.get (Generic_variant.place_exchange e))
      | "place_is_full", [guard; { desc = FieldGet (base, field); _ } as place] ->
          let place, _ = field_of st place base field ~guard:(Some (guard, None)) in
          (* The tag of the place: Empty is case 0. *)
          let tag = result TypeU32 (Discriminant place) in
          result TypeBool (Binary { operator = Ne; left = tag;
            right = int_const 0L TypeU32; operand_ty = TypeU32; nonzero = None })
      | "field_take", [place] ->
          let place, access = place_of st place in
          load st e.loc plain (place, access) place.place_ty
      | "field_put", [place; v] ->
          let place, access = place_of st place in
          let v = value st plain v in
          action (Store (place, access, v))
      | "stopped_store", [authority; place; v] ->
          let place, access = stopped_place st authority place in
          let v = coerced st v in
          action (Store (place, access, v))
      | "signal_fence", [] -> action (Fence Signal_fence)
      | "dma_publish", [] -> action (Fence Dma_publish)
      | "dma_consume", [] -> action (Fence Dma_consume)
      | "interrupt_wait", [] -> action (Cpu_event Wait)
      | "interrupt_notify", [] -> action (Cpu_event Notify)
      | "publish_begin", [record] ->
          borrowing [(false, record)] (fun vs ->
            result (actual st e) (Publish (Publish_begin (List.hd vs))))
      | "publish_commit", [token; sequence] ->
          let token = value st plain token in
          let sequence = value st plain sequence in
          spend token; action (Publish (Publish_commit { token; sequence }))
      | "publish_abandon", [token] ->
          let token = value st plain token in
          spend token; action (Publish (Publish_abandon token))
      | "publish_copy", source :: target :: scratch ->
          borrowing ((true, source) :: List.map (fun a -> (false, a)) (target :: scratch))
            (function
              | source :: target :: scratch ->
                  result TypeUsize (Publish (Publish_copy { source; target;
                    scratch = List.nth_opt scratch 0 }))
              | _ -> assert false)
      | ("dma_prepare_tx" | "dma_prepare_rx" | "dma_finish_rx"), [address; length] ->
          let work = match name with
            | "dma_prepare_tx" -> Ir.Clean | "dma_prepare_rx" -> Prepare_rx
            | _ -> Finish_rx in
          let address = coerced st address in
          let length = coerced st length in
          action (Dma (Cache { work; address; length }))
      | ("dma_begin_tx" | "dma_begin_rx" | "dma_finish_owned_tx"
        | "dma_finish_owned_rx"), [token; { desc = Var record; _ }] ->
          let direction = if String.ends_with ~suffix:"_tx" name then Ir.To_device
            else From_device in
          let token = value st plain token in
          spend token;
          result (actual st e) (Dma (
            if String.starts_with ~prefix:"dma_begin" name
            then Dma_begin { record; direction; token }
            else Dma_finish { record; direction; token }))
      | "dma_cpu_slice", [token; { desc = Var record; _ }] ->
          let token = lend token in
          result (actual st e) (Dma (Cpu_slice { record; token }))
      | "dma_device_span", [token; { desc = Var record; _ }; offset; length] ->
          let token = lend token in
          let offset = value st plain offset in
          let length = value st plain length in
          result (actual st e) (Dma (Device_span { record; token; offset; length }))
      | "dma_span_address", [span] ->
          result TypeUsize (Dma (Span_address (value st plain span)))
      | "dma_span_length", [span] ->
          result TypeUsize (Dma (Span_length (value st plain span)))
      | _, region :: rest when List.mem name Device_protocol_registry.builtins ->
          let region = lend region in
          let rest = List.map (value st plain) rest in
          let open Device_protocol_registry in
          (match rest with
           | [] when name = own_lines -> action (Dma (Own_lines region))
           | [first; count] -> result (actual st e)
               (Dma (Region_span { region; first; count }))
           | _ ->
               let work = if name = clean || name = clean_at then Ir.Clean
                 else if name = prepare_rx then Prepare_rx else Finish_rx in
               action (Dma (Region_cache { work; region;
                 element = List.nth_opt rest 0 })))
      | "io_read_span", [bytes] ->
          borrowing [(false, bytes)] (fun vs ->
            result (actual st e) (Io_span (Io_read_span (List.hd vs))))
      | "io_write_span", [bytes] ->
          borrowing [(true, bytes)] (fun vs ->
            result (actual st e) (Io_span (Io_write_span (List.hd vs))))
      | "io_span_length", [span] ->
          result TypeUsize (Io_span (Io_span_length (lend span)))
      | "io_span_end", [span] ->
          let span = value st plain span in
          spend span; action (Io_span (Io_span_end span))
      | ("io_readv" | "io_writev"), fd :: spans ->
          let fd = value st plain fd in
          let spans = List.map lend spans in
          result TypeUsize (Io_span (if name = "io_readv"
            then Io_readv { fd; spans } else Io_writev { fd; spans }))
      | _ ->
          match Instr_spec.find name with
          | Some spec ->
              let operands = List.map (value st plain) args in
              let op = Ir.Machine { spec; operands } in
              if Instr_spec.returns_value spec.shape then result (actual st e) op
              else action op
          | None -> unsupported e.loc "built-in '%s'" name

(* Branch on [e] without a slot for `&&` and `||`. *)
and condition st (e : expr) yes no = match e.desc with
  | BinOp (And, a, b) ->
      let next = new_block st in
      condition st a next no; start st next; condition st b yes no
  | BinOp (Or, a, b) ->
      let next = new_block st in
      condition st a yes next; start st next; condition st b yes no
  | BoolLit b -> finish st e.loc (Goto (if b then yes else no))
  | _ ->
      (* What this operand needed ends before the branch. The block that skips
         the operand never had it (#2273). *)
      let result = ref None in
      let operand () = result := Some (value st plain e) in
      if !fault_operand_scope then operand () else scoped st e.loc operand;
      finish st e.loc (Branch (Option.get !result, yes, no))

(* ---- Statements ----------------------------------------------------------- *)

let binding_type st id at name =
  match Types.IntMap.find_opt id st.info.binding_types with
  | Some t -> clean st t
  | None -> unsupported at "internal: no type for binding '%s'" name

let bind st ?align loc id name ty v =
  declare st ?align id name Ir.Binding ty loc;
  storage_live st loc id;
  Option.iter (fun v ->
    perform st loc (Store ({ root = Local id; path = []; place_ty = ty }, Plain, v))) v

let rec stmts st list = List.iter (stmt st) list

(* One unsupported construct ends its statement; the rest of the function is
   still examined, so one run names them all. The result is an error either
   way, so what the abandoned statement left behind is never seen. *)
and stmt st (s : stmt) =
  let frames = st.frames and loops = st.loops and yield_to = st.yield_to in
  try lower_stmt st s with Unsupported u ->
    st.unsupported <- u :: st.unsupported;
    let rec drop open_ = if List.length open_ > List.length frames
      then drop (List.tl open_) else open_ in
    st.frames <- drop st.frames;
    st.loops <- loops;
    st.yield_to <- yield_to;
    (* Later statements still name what this one declares. *)
    (match s.desc with
     | Let (_, name, _, _, _) | LetMatch (_, name, _, _, _) -> placeholder st s [name]
     | LetTuple (names, _) -> placeholder st s names
     | _ -> ())

and placeholder st s names =
  List.iter2 (fun id name ->
    match Types.IntMap.find_opt id st.info.binding_types with
    | Some t -> declare st id name Ir.Binding (clean st t) s.loc
    | None -> ()) (Local_bindings.ids_for_stmt st.info.bindings s) names

and lower_stmt st (s : stmt) =
  let ids () = Local_bindings.ids_for_stmt st.info.bindings s in
  match s.desc with
  | Expr e when Generic_variant.is_proven_empty_put e ->
      let old = value st plain e in
      perform st (Generic_variant.place_borrow_source_loc e.loc)
        (Expect_case { value = old; variant = Generic_variant.place_name; case = "Empty" })
  | Expr e -> ignore (value st plain e)
  | Yield e ->
      (match st.yield_to with
       | None -> ignore (value st plain e)
       | Some place ->
           let v = coerced st e in
           perform st s.loc (Store (place, Plain, v)))
  | Return None -> leave_all st s.loc; finish_dead st s.loc (Return None)
  | Return (Some e) ->
      let v = coerced st e in
      leave_all st s.loc;
      finish_dead st s.loc (Return (Some v))
  | Break | Continue ->
      (match st.loops with
       | loop :: _ ->
           leave_to st s.loc loop.depth
             (if s.desc = Break then loop.break_to else loop.continue_to)
       | [] -> unsupported s.loc "internal: break outside a loop")
  | StaticAssert _ -> ()
  | Block body ->
      (match Per_cpu_registry.preempt_off_block body with
       | None -> scoped st s.loc (fun () -> stmts st body)
       | Some exit ->
           (* The parser wrote the first statement (the CPU's mint) and the
              last (the exit). Every way out of the block runs the exit. *)
           let enter, inside = List.hd body, List.tl body in
           let inside = List.filter (fun st -> st != exit) inside in
           let cpu = List.hd (Local_bindings.ids_for_stmt st.info.bindings enter) in
           (* The exit is a call with no arguments of a function that the
              kernel's policy keeps free of borrows. *)
           let leave _ =
             perform st exit.loc (Cpu_end cpu);
             lower_stmt st exit in
           scoped st s.loc ~leave (fun () ->
             stmt st enter;
             perform st enter.loc (Cpu_begin cpu);
             stmts st inside;
             leave s.loc))
  | UnsafeBlock body ->
      in_unsafe st s.loc (fun () -> scoped st s.loc (fun () -> stmts st body))
  | Let (_, name, written, init, align) ->
      let id = List.hd (ids ()) in
      Option.iter (Hashtbl.replace st.written id) written;
      let ty = binding_type st id s.loc name in
      let v = Option.map (fun (e : expr) -> match e.desc with
        | StructLit _ -> struct_value st e ty
        | _ -> coerced st e) init in
      bind st ?align s.loc id name ty v
  | LetTuple (names, rhs) ->
      let v = value st plain rhs in
      let parts = List.mapi (fun i (id, name) ->
        let ty = binding_type st id s.loc name in
        (id, name, ty, value_of st s.loc ty (Component (v, i))))
        (List.combine (ids ()) names) in
      List.iter (fun (id, name, ty, v) -> bind st s.loc id name ty (Some v)) parts
  | If (cond, yes, no) ->
      let yes_b = new_block st and no_b = new_block st and join = new_block st in
      condition st cond yes_b no_b;
      let arm label body =
        start st label;
        scoped st s.loc (fun () -> stmts st body);
        finish st s.loc (Goto join) in
      arm yes_b yes; arm no_b no;
      start st join
  | While (cond, body) ->
      let head = new_block st and body_b = new_block st and after = new_block st in
      goto_and_start st s.loc head;
      condition st cond body_b after;
      start st body_b;
      in_loop st s.loc ~break_to:after ~continue_to:head body;
      finish st s.loc (Goto head);
      start st after
  | For (name, _, lo, hi, body) ->
      let counter, binder = match ids () with
        | [a; b] -> (a, b) | _ -> assert false in
      let binder_ty = binding_type st binder s.loc name in
      let base = integer_base binder_ty in
      let lo_v = value st plain lo in
      let hi_v = value st plain hi in
      (* The loop runs while i <= max when the end is one past the largest
         value of the type (#1884); then `i < hi` cannot be computed in it. *)
      let past_max =
        Type_inf.for_end_past_counter (Types.of_ast base) hi in
      scoped st s.loc (fun () ->
        let place = counter_slot st s.loc counter ("for " ^ name) base lo_v in
        counted_loop st s.loc place base ~binder:(binder, name, binder_ty)
          ~counter:(match past_max, shape binder_ty with
            | None, TypeRefined _ | Some _, _ -> binder_ty
            | None, _ -> base)
          ~limit:(match past_max with
            | Some max -> `Last (Int64.of_int max) | None -> `Below hi_v)
          ~element:(fun i -> i) body)
  | ForEach (name, sequence, body) ->
      let counter, binder = match ids () with
        | [a; b] -> (a, b) | _ -> assert false in
      let binder_ty = binding_type st binder s.loc name in
      let slice = value st { plain with shared = true } sequence in
      let slice_ty = type_of_operand st slice in
      let length = value_of st s.loc TypeUsize (Length slice) in
      let elem = target_of sequence slice_ty in
      scoped st s.loc (fun () ->
        let place = counter_slot st s.loc counter ("for " ^ name) TypeUsize
            (int_const 0L TypeUsize) in
        counted_loop st s.loc place TypeUsize ~binder:(binder, name, binder_ty)
          ~counter:TypeUsize
          ~limit:(`Below length)
          ~element:(fun i ->
            (* The loop's own test is the proof. *)
            let place = extend (through slice slice_ty)
                (Index { index = i; bounds = Proved }) elem in
            load st s.loc plain
              (place, if is_io elem then Volatile else Plain) binder_ty) body)
  | Match (disc, arms) ->
      let outer = st.yield_to in
      st.yield_to <- None;
      lower_match st s disc arms;
      st.yield_to <- outer
  | LetMatch (_, name, _, disc, arms) ->
      let id = List.hd (ids ()) in
      let ty = binding_type st id s.loc name in
      bind st s.loc id name ty None;
      let outer = st.yield_to in
      st.yield_to <- Some { root = Local id; path = []; place_ty = ty };
      lower_match st s disc arms;
      st.yield_to <- outer

and in_loop st loc ~break_to ~continue_to body =
  let outer = st.loops in
  st.loops <- { break_to; continue_to; depth = List.length st.frames } :: outer;
  scoped st loc (fun () -> stmts st body);
  st.loops <- outer

and counter_slot st loc id name ty init =
  declare st id name Ir.Slot ty loc;
  storage_live st loc id;
  let place = { Ir.root = Local id; path = []; place_ty = ty } in
  perform st loc (Store (place, Plain, init));
  place

(* `for`: a counter slot, a test, the binder set from [element], the step. *)
(* [counter] is the type of the counter in the body. The binder has it in
   `for i in lo..<hi`; in `for x in slice` it has the element's type
   (GitHub issue #2274). *)
and counted_loop st loc place ty ~binder:(id, name, binder_ty) ~counter ~limit
    ~element body =
  let head = new_block st and body_b = new_block st in
  let step = new_block st and after = new_block st in
  let compare operator left right =
    value_of st loc TypeBool
      (Ir.Binary { operator; left; right; operand_ty = ty; nonzero = None }) in
  let read ty = value_of st loc ty (Ir.Load (place, Plain, Copy)) in
  goto_and_start st loc head;
  (match limit with
   | `Last _ -> finish st loc (Goto body_b)
   | `Below hi ->
       let i = read ty in
       finish st loc (Branch (compare Lt i hi, body_b, after)));
  start st body_b;
  let outer = st.loops in
  st.loops <- { break_to = after; continue_to = step;
                depth = List.length st.frames } :: outer;
  scoped st loc (fun () ->
    bind st loc id name binder_ty (Some (element (read counter)));
    stmts st body);
  st.loops <- outer;
  goto_and_start st loc step;
  let i = read ty in
  (match limit with
   | `Below _ -> ()
   | `Last max ->
       let next = new_block st in
       finish st loc (Branch (compare Eq i (int_const max ty), after, next));
       start st next);
  let next = value_of st loc ty
      (Binary { operator = Add; left = i; right = int_const 1L ty;
                operand_ty = ty; nonzero = None }) in
  perform st loc (Store (place, Plain, next));
  finish st loc (Goto head);
  start st after

and lower_match st (s : stmt) (disc : expr) arms =
  let join = new_block st in
  let arm label prepare body =
    start st label;
    scoped st s.loc (fun () -> prepare (); stmts st body);
    finish st s.loc (Goto join) in
  let nothing () = () in
  let has_miss = List.exists (function ArmMiss _ -> true | _ -> false) arms in
  let has_bytes = List.exists (function ArmByteSliceLit _ -> true | _ -> false) arms in
  let labelled = List.mapi (fun i a -> (i, new_block st, a)) arms in
  (* One switch over names or numbers; [prepare] binds an arm's payload. *)
  let switch on prepare =
    let cases = List.filter_map (fun (_, label, a) -> match a with
      | ArmVariant (name, case, _, _) -> Some ([Ir.Case_name (name, case)], label)
      | ArmIntLit (ns, _) ->
          Some (List.map (fun n -> Ir.Case_int (Exact_int.pattern n)) ns, label)
      | ArmWild _ | ArmMiss _ | ArmByteSliceLit _ -> None) labelled in
    let default = List.find_map (fun (_, label, a) -> match a with
      | ArmWild _ | ArmMiss _ -> Some label | _ -> None) labelled in
    finish st disc.loc (Switch { on; cases; default });
    List.iter (fun (i, label, a) -> match a with
      | ArmVariant (_, _, _, body) | ArmWild body | ArmMiss body
      | ArmIntLit (_, body) | ArmByteSliceLit (_, body) ->
          arm label (prepare i a) body) labelled in
  scoped st s.loc (fun () ->
    (if has_miss then
      (* `match n as E { ... miss }`: the cast is a question, not a cast. *)
      match disc.desc with
      | Cast (_, inner) -> switch (value st plain inner) (fun _ _ -> nothing)
      | _ -> unsupported disc.loc "internal: 'miss' without a cast"
    else if has_bytes then begin
      let v = value st { plain with shared = true } disc in
      List.iter (fun (_, label, a) -> match a with
        | ArmByteSliceLit (bytes, body) ->
            let next = new_block st in
            let literal = Ir.Const (Bytes bytes,
              TypeSlice (TypeU8, String.length bytes, SliceReadonly)) in
            let same = value_of st disc.loc TypeBool (Slice_equal (v, literal)) in
            finish st disc.loc (Branch (same, label, next));
            arm label nothing body;
            start st next
        | _ -> ()) labelled;
      List.iter (fun (_, label, a) -> match a with
        | ArmWild body ->
            finish st disc.loc (Goto label);
            arm label nothing body
        | _ -> ()) labelled
    end else begin
      let borrowed = match disc.desc with
        | Deref pointer when Type_inf.is_match_through_reference disc -> Some pointer
        | _ -> None in
      let subject_ty = match borrowed with
        | Some pointer -> target_of pointer (actual st pointer)
        | None -> actual st disc in
      match shape subject_ty with
      | TypeVariant _ ->
          let subject = match borrowed with
            | Some pointer -> through (pointer_value st pointer) subject_ty
            | None ->
                let v = value st plain disc in
                let place = slot st disc.loc "match" subject_ty in
                perform st disc.loc (Store (place, Plain, v));
                place in
          let case = value_of st disc.loc TypeU32 (Discriminant subject) in
          switch case (fun index a () -> match a with
            | ArmVariant (variant, name, Some (PayloadBind (binding, _)), _) ->
                let ty = match Hashtbl.find_opt Expr_types.arm (s.loc, index) with
                  | Some t -> clean st (Types.to_ast t)
                  | None -> unsupported s.loc "internal: no payload type for '%s'" binding in
                let id = match Local_bindings.id_for_arm st.info.bindings s.loc index with
                  | Some id -> id
                  | None -> unsupported s.loc "internal: no binding '%s'" binding in
                (* Declared first: the arm's body names it either way. *)
                declare st id binding Ir.Binding ty s.loc;
                let payload ty = extend subject (Case { variant; case = name }) ty in
                let v = match borrowed, ty with
                  | Some _, TypeRef t ->
                      value_of st s.loc ty (Borrow (Shared, Active, payload t))
                  | _ -> load st s.loc plain (payload ty, Plain) ty in
                bind st s.loc id binding ty (Some v)
            | _ -> ())
      | _ -> switch (value st plain disc) (fun _ _ -> nothing)
    end);
    (* Every arm has left for [join]; the match's own slots end there. *)
    start st join)

(* ---- Functions ------------------------------------------------------------ *)

(* Blocks that hold only what ends a scope (a preempt_off block's exit
   included) and that nothing reaches: the lowering made them after a
   `return`. A dead block with a program's own
   instruction stays. *)
let rec prune (blocks : Ir.block list) =
  let reached = Hashtbl.create 16 in
  List.iter (fun (b : Ir.block) ->
    List.iter (fun n -> Hashtbl.replace reached n ()) (Ir.successors b.term)) blocks;
  let keep i (b : Ir.block) =
    i = 0 || Hashtbl.mem reached b.label
    || List.exists (fun (i : Ir.instr) -> match i.op with
         | Storage_dead _ | Cpu_end _ -> false
         | Call _ -> not (Per_cpu_registry.is_preempt_off_exit i.loc)
         | _ -> true) b.instrs in
  let kept = List.filteri keep blocks in
  if List.length kept = List.length blocks then blocks else prune kept

let lower_func ctx (f : func) : (Ir.func, unsupported list) result =
  let key = Call_graph.definition_key ctx.types f in
  match StringMap.find_opt key ctx.types.functions with
  | None -> Error [{ construct = "internal: the checker has no such function";
                     at = f.def_loc }]
  | Some info ->
      let first_free =
        let top = ref (-1) in
        let see id = if id > !top then top := id in
        List.iter see info.bindings.param_ids;
        Local_bindings.Stmt_table.iter (fun _ ids -> List.iter see ids)
          info.bindings.stmt_ids;
        Hashtbl.iter (fun _ id -> see id) info.bindings.arm_ids;
        !top + 1 in
      let st = { ctx; key; file = source_file_of_loc f.def_loc; info; statics = Hashtbl.create 8;
                 locals = Hashtbl.create 16;
                 value_types = Hashtbl.create 64; written = Hashtbl.create 8; next_local = first_free;
                 next_id = 0; next_block = 1; label = 0; instrs = []; blocks = [];
                 scopes = []; scope = None;
                 named_in = Hashtbl.create 4; frames = [no_frame]; loops = [];
                 stopped = None; checked = false; yield_to = None; unsupported = [] } in
      List.iter2 (fun id ((name, written), (_, ty)) ->
        let mode = match written with
          | Some (TypeBorrow _) -> Ir.Borrowed
          | Some (TypeBorrowMut _) -> Ir.Borrowed_mut
          | Some (TypeSink _) -> Ir.Sunk
          | _ -> Ir.Owned in
        Option.iter (Hashtbl.replace st.written id) written;
        declare st id name (Ir.Param mode) (clean st ty) f.def_loc)
        info.bindings.param_ids (List.combine f.params info.param_types);
      stmts st f.body;
      let ret = clean st info.ret_type in
      finish st f.def_loc (match ret with TypeVoid -> Return None | _ -> Unreachable);
      match List.rev st.unsupported with
      | _ :: _ as list -> Error list
      | [] ->
          let blocks = prune (List.sort (fun (a : Ir.block) (b : Ir.block) ->
            compare a.label b.label) st.blocks) in
          let locals = Hashtbl.fold (fun _ l acc -> l :: acc) st.locals []
            |> List.sort (fun (a : Ir.local) (b : Ir.local) ->
                 compare a.local_id b.local_id) in
          let func = { Ir.key; def_loc = f.def_loc;
                       effects = Option.value f.effects ~default:[]; ret;
                       tied_to = Option.value ~default:Expr_types.Unknown
                         (Hashtbl.find_opt Expr_types.written_sources key); locals;
                       scopes = List.rev st.scopes; blocks } in
          let func = Ir_interrupts.annotate ctx.mask_effect func in
          match Ir.problems func with
          | [] -> Ok func
          | problems -> Error (List.map (fun p ->
              { construct = "internal: " ^ p; at = f.def_loc }) problems)

let lower_functions ctx prog =
  List.filter_map (function
    | FuncDef f -> Some (f, lower_func ctx f)
    | _ -> None) prog

let lower_program types prog = lower_functions (context types prog) prog

(* ---- The program around the functions ------------------------------------ *)

(* The value a global starts with. It has the forms that code generation
   accepts for one (Llvm_gen.gen_global); [named] gives the value of an
   immutable global or a `const`. *)
let rec initial_of ctx named ty (e : expr) : Ir.initial =
  let again = initial_of ctx named in
  match e.desc with
  | Unsafe inner -> again ty inner
  | IntLit n -> Constant (Int n, ty)
  | BoolLit b -> Constant (Bool b, ty)
  | EnumVariant (enum, case) -> Constant (Enum (enum, case), ty)
  | SizeOf t -> Constant (Size_of t, ty)
  | AlignOf t -> Constant (Align_of t, ty)
  | OffsetOf (t, field) -> Constant (Offset_of (t, field), ty)
  | ContainsStableOwner t -> Constant (Contains_stable_owner t, ty)
  | Call ("src_loc", []) -> Constant (Src_loc e.loc, ty)
  | EmbedFile path -> File_bytes path
  | Call (name, args) when Initializer_function.mem name ->
      again ty (Option.get (Initializer_function.value name args))
  | Cast (target, inner) ->
      (* A literal under a cast has no width of its own. *)
      let value = again target inner in
      (match value with
       | Constant (Int _, _) when target = ty -> Converted { value; ty }
       | _ when target = ty -> Converted { value; ty }
       | _ -> Converted { value = Converted { value; ty = target }; ty })
  | BinOp (Sub, { desc = IntLit 0L; _ }, inner) ->
      Negated { value = again ty inner; ty }
  | Var name ->
      (match Hashtbl.find_opt named name with
       | Some (ty, init) -> again ty init
       | None ->
           (match StringMap.find_opt (Types.loc_key e.loc) ctx.types.function_values with
            | Some key -> Constant (Function key, ty)
            (* The program is wrong; no lowering is missing. *)
            | None -> raise (Types.TypeError (e.loc, Const_env.not_constant name))))
  | StructLit parts ->
      (match shape ty with
       | TypeArray (element, _) ->
           Composed (Array_value, List.map (again element) parts)
       | TypeNamed name | TypeIndexed (name, _) ->
           (match StringMap.find_opt name ctx.types.structs with
            | Some (fields, _, _) when List.compare_lengths fields parts = 0 ->
                Composed (Struct_value name,
                          List.map2 (fun (_, t) part -> again t part) fields parts)
            | _ -> unsupported e.loc "internal: initializer of '%s'" name)
       | t -> unsupported e.loc "internal: initializer of '%s'" (Ir.type_text t))
  (* Code generation has no other form either: the program is wrong. *)
  | _ -> raise (Types.TypeError (e.loc,
      "global initializer: unsupported constant expression"))

(* No wildcard: a new top-level form must say here what it is. *)
let program_of ctx prog functions ~entries : Ir.program * (string * unsupported) list =
  let types = ctx.types in
  let named = Hashtbl.create 64 and gaps = ref [] in
  let declarations = ref [] and externals = ref [] and globals = ref [] in
  let from_program = ref [] in
  let add list x = list := x :: !list in
  let roles name =
    List.filter_map (fun (has, role) -> if has then Some role else None)
      [ (Io_struct_registry.is_io name, Ir.Io);
        (Publish_registry.is_publish name, Publication);
        (Dma_fixed_registry.is_fixed name, Fixed_dma);
        (Per_cpu_registry.is_store name, Per_cpu) ] in
  let struct_ name kind statics fields packed align =
    add declarations (Ir.Struct { name; kind; statics; fields; packed; align;
                                  roles = roles name }) in
  let keys = Hashtbl.create 64 in
  List.iter (function
    | FuncDef f ->
        Hashtbl.add keys f.name (Call_graph.definition_key types f)
    | _ -> ()) prog;
  List.iter (function
    | FuncDef _ -> ()                  (* [functions] *)
    | ConstDef (name, ty, init, _) ->  (* written out where it is used *)
        Hashtbl.replace named name (ty, init)
    | LetDef (name, ty, init, align, writable, _, loc) ->
        let global_ty = match StringMap.find_opt name types.Types.globals, ty with
          | Some t, _ | None, Some t -> t
          | None, None -> TypeI32 in
        (try
          let initial = match init with
            | Some init -> initial_of ctx named global_ty init
            | None ->
                match Dma_fixed_registry.record_of_slot_global name with
                | Some record -> Ir.Dma_owner record
                | None -> Zero in
          add globals { Ir.global_name = name; global_ty; writable;
                        global_align = align; initial; global_loc = loc }
        with Unsupported u -> gaps := (name, u) :: !gaps);
        (* Only now: a value that names its own global would not end. *)
        (match init with
         | Some init when not writable -> Hashtbl.replace named name (global_ty, init)
         | _ -> ())
    | ExternFuncDef (name, params, ret, effects, _) ->
        add externals (Ir.External_function { name; params = List.map snd params; ret;
          effects = Option.value effects ~default:[] })
    | ExternSymbolDef (name, _) -> add externals (Ir.External_symbol name)
    | StructDef (name, fields, packed, align, _, _) ->
        struct_ name None [] fields packed align
    | OwnedStructDef (name, kind, statics, fields, packed, align, _, _, _) ->
        struct_ name (Some kind) statics fields packed align
    | EnumDef (name, _, _, open_, _) ->
        let info = StringMap.find name types.Types.enums in
        add declarations (Ir.Enum { name; underlying = info.underlying;
                                    cases = info.variants; open_ })
    | VariantDef (name, statics, cases, must_use, _) ->
        add declarations (Ir.Variant { name; types = []; statics; cases; must_use })
    | GenericVariantDef (name, tys, statics, cases, must_use, _) ->
        add declarations (Ir.Variant { name; types = tys; statics; cases; must_use })
    | ViewDef (name, kind, statics, _, _) ->
        add declarations (Ir.View { name; kind; statics })
    | OpaqueStructDef (name, kind, _, _) -> add declarations (Ir.Opaque { name; kind })
    | VectorTableDef (slots, _) ->
        List.iter (fun (slot, target) ->
          add from_program (Ir.Vector { slot; target })) slots
    | ExceptionEntryDef (symbol, parts, _) ->
        add from_program (Ir.Exception_entry { symbol; parts })
    | ExceptionRestoreDef (symbol, parts, _) ->
        add from_program (Ir.Exception_restore { symbol; parts })
    | GenericStructDef _               (* its instances are StructDefs *)
    | ProtocolDef _                    (* its functions are FuncDefs *)
    | UseDef _ -> ()) prog;
  let named_entries = List.concat_map (fun name ->
    List.map (fun key -> Ir.Entry key) (Hashtbl.find_all keys name)) entries in
  ({ declarations = List.rev !declarations; externals = List.rev !externals;
     globals = List.rev !globals; entries = named_entries @ List.rev !from_program;
     functions }, List.rev !gaps)

(* ---- The driver's report --------------------------------------------------- *)

(* A control only: the function of this name is reported as not lowering. *)
let fault = ref ""

let table_file = "ir-coverage.tsv"
let sources_mark = "# sources"

(* Lowers the program. Each of [tables] gets one row for every function, and one for a
   global whose value has no form here; then the MD5 of every source file, so
   that a reader can tell a table of other sources (scripts/
   buildcheck_ir_coverage.py). [text] gets the program that lowers. Returns
   it, and what does not lower. *)
let write ?text ~tables ~sources ~entries types prog =
  let line_column (loc : loc) =
    Printf.sprintf "%d:%d" loc.pos_lnum (loc.pos_cnum - loc.pos_bol + 1) in
  let ctx = context types prog in
  let results = List.map (fun ((f : func), result) ->
    if f.name = !fault then
      (f, Error [{ construct = "a planted fault"; at = f.def_loc }])
    else (f, result)) (lower_functions ctx prog) in
  let program, gaps = program_of ctx prog ~entries
      (List.filter_map (fun (_, r) -> Result.to_option r) results) in
  Option.iter (fun file ->
    Out_channel.with_open_bin file (fun out ->
      output_string out (Ir.program_text program ^ "\n");
      List.iter (fun func -> output_string out (Ir.func_text func ^ "\n"))
        program.functions)) text;
  List.iter (fun file ->
    Out_channel.with_open_bin file (fun out ->
      output_string out "function\tfile\tdefined\tstatus\tat\tconstruct\n";
      let row = Printf.fprintf out "%s\t%s\t%s\t%s\t%s\t%s\n" in
      List.iter (fun (f, result) ->
        let row = row (Call_graph.definition_key types f)
            (Call_graph.function_file f) (line_column f.def_loc) in
        match result with
        | Ok _ -> row "lowered" "-" "-"
        | Error list -> List.iter (fun u ->
            row "unsupported" (line_column u.at) u.construct) list) results;
      List.iter (fun (name, u) ->
        row ("global " ^ name) (Call_graph.relative (source_file_of_loc u.at)) (line_column u.at)
          "unsupported" (line_column u.at) u.construct) gaps;
      Printf.fprintf out "%s\n" sources_mark;
      List.iter (fun source ->
        Printf.fprintf out "%s\t%s\n" (Digest.to_hex (Digest.file source)) source)
        sources)) tables;
  (program, List.concat_map (function
    | _, Ok _ -> []
    | (f : func), Error list ->
        List.map (fun u -> (Printf.sprintf "function '%s'" f.name, u)) list) results
  @ List.map (fun (name, u) -> (Printf.sprintf "global '%s'" name, u)) gaps)
