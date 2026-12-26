(* GitHub issue #2133: where ordinary interrupts are known to be masked.

   Rule P4 of docs/MEMORY_MODEL.md asks this of every per-CPU access, so the
   access carries the answer. So does every call, because an interrupt
   function may be called only while they are masked. [annotate] walks a
   lowered function forward and fills in `Cpu { masked }` and [instr.irq].
   The answer is "masked, and why" or "not known"; not known never means
   unmasked.

   The checker's own walks answer other questions: #528 asks whether a guard
   is live at a call, #809 whether interrupts may be masked. Neither gives
   what holds on every path.

   What is trusted, as in those checks: the effect words irq_masking_guard,
   restores_saved_irq, masks_irq and interrupt, and that an extern function
   leaves the mask as it was. A write to an interrupt controller's register
   is not seen, nor a guard that a call returns inside a variant or a tuple
   (issue #1776 is the same limit of the checker). *)

open Ir

type effect_ =
  | Preserves
  | Masks        (* !{masks_irq} *)
  | Restores     (* !{restores_saved_irq}: to a state some caller saved *)
  | May_unmask   (* reaches an instruction that can, or an unknown callee *)

(* The instructions that touch the mask. *)
let machine_change name =
  if Instr_spec.is_irq_mask name then Some Irq_mask
  else if Instr_spec.is_irq_unmask name then Some Irq_unmask
  else if Instr_spec.is_irq_save name then Some Irq_save
  else if Instr_spec.is_irq_write name then Some Irq_write
  else if name = "csrr_sie" then Some Irq_save
  else None

let writes_mask name = match machine_change name with
  | Some (Irq_unmask | Irq_write) -> true
  | _ -> false

(* The effect of every function, by definition key. *)
let effects (types : Types.program_types) (prog : Ast.toplevel list) =
  let declared = Hashtbl.create 64 in
  List.iter (function
    | Ast.FuncDef { effects = Some words; _ } as item ->
        let f = match item with Ast.FuncDef f -> f | _ -> assert false in
        let key = Call_graph.definition_key types f in
        if List.mem Effect_rules.masks_irq_annotation words then
          Hashtbl.replace declared key Masks
        else if List.mem Effect_rules.restores_saved_irq_annotation words then
          Hashtbl.replace declared key Restores
    | _ -> ()) prog;
  let callers = Hashtbl.create 256 in
  let unmasks = Hashtbl.create 64 in
  let rec mark key =
    if not (Hashtbl.mem unmasks key || Hashtbl.mem declared key) then begin
      Hashtbl.replace unmasks key ();
      List.iter mark (Hashtbl.find_all callers key)
    end in
  let seeds = ref [] in
  Call_graph.iter_references (fun from reference target ->
    match from, reference with
    | Some caller, Call -> Hashtbl.add callers target caller
    | Some caller, Indirect -> seeds := caller :: !seeds
    | Some caller, Builtin when writes_mask target -> seeds := caller :: !seeds
    | _ -> ()) prog types;
  List.iter mark !seeds;
  fun key -> match Hashtbl.find_opt declared key with
    | Some e -> e
    | None -> if Hashtbl.mem unmasks key then May_unmask else Preserves

type holder = In_local of int | In_value of int

(* A live masking guard. [saved] is what holds again once it is released;
   nothing is known of it when the guard was not acquired here. *)
type guard = { holder : holder; saved : mask option }

(* [guards]: the innermost first. [stray]: a guard went into something that is
   not followed, a variant or a field; its release can come at any time, so
   nothing is known from there on. *)
type state = { masked : mask option; guards : guard list; stray : bool }

let nothing = { masked = None; guards = []; stray = false }

let current s =
  if s.stray then None else if s.guards <> [] then Some By_guard else s.masked

(* What holds on both paths. *)
let join a b =
  let masked = match a.masked, b.masked with
    | Some x, Some y -> Some (if x = y then x
        else if x = By_exception || y = By_exception then By_exception
        else By_contract)
    | _ -> None in
  (* Only guards live on both paths, counted from the outermost. *)
  let rec common xs ys = match xs, ys with
    | x :: xs, y :: ys when x.holder = y.holder ->
        { x with saved = if x.saved = y.saved then x.saved else None }
        :: common xs ys
    | _ -> [] in
  { masked; stray = a.stray || b.stray; guards = List.rev (common (List.rev a.guards) (List.rev b.guards)) }

let is_guard ty =
  let rec name (t : Ast.type_expr) = match t with
    | TypeSingleton (t, _) | TypeBorrow t | TypeBorrowMut t | TypeSink t
    | TypeExists (_, _, t) -> name t
    | TypeNamed s | TypeIndexed (s, _) | TypeView (s, _) -> Some s
    | _ -> None in       (* a variant may hold none *)
  match name ty with
  | Some s -> Hashtbl.mem Expr_types.irq_guards s
  | None -> false

(* A guard leaves. One that is not known to be the newest leaves the mask in
   a state only the program knows. *)
let release s holder = match s.guards with
  | g :: rest when g.holder = holder -> { s with masked = g.saved; guards = rest }
  | _ -> { nothing with stray = s.stray }

let rename s holder next =
  { s with guards = List.map (fun g ->
      if g.holder = holder then { g with holder = next } else g) s.guards }

let tracked s holder = List.exists (fun g -> g.holder = holder) s.guards

(* [guards]: the values whose type is a guard. Only a call acquires one. A
   move takes along what is known, never more: a guard that was live when
   something unmasked masks nothing any more. *)
let step effect_of guards s (i : instr) =
  let is_guard_value n = Hashtbl.mem guards n in
  let result_is_guard = is_guard_value i.id in
  match i.op with
  | Load ({ root = Local l; _ }, _, Move)
    when result_is_guard && tracked s (In_local l) ->
      rename s (In_local l) (In_value i.id)
  | Store ({ root = Local l; path = []; _ }, _, Value n) when is_guard_value n ->
      rename s (In_value n) (In_local l)
  | Storage_dead l when tracked s (In_local l) -> release s (In_local l)
  | Consume { authority = Value n; _ } when is_guard_value n ->
      release s (In_value n)
  | Machine { spec; _ } ->
      (match machine_change spec.name with
       | Some Irq_mask -> { s with masked = Some By_instruction }
       | Some (Irq_unmask | Irq_write) -> { nothing with stray = s.stray }
       | _ -> s)
  | op when runs op <> None ->
      let callee = Option.get (runs op) in
      let before = s in
      let s = match callee with
        | Extern _ -> s
        | Indirect _ -> { nothing with stray = s.stray }
        | Direct key ->
            match effect_of key with
            | Preserves -> s
            | Masks -> { s with masked = Some By_instruction }
            | Restores -> { s with masked = None }
            | May_unmask -> { nothing with stray = s.stray } in
      if result_is_guard then
        { s with guards = { holder = In_value i.id; saved = current before }
                          :: s.guards }
      else s
  | Mint _ | Aggregate _ | Exchange _ | Store _ ->
      List.fold_left (fun s o -> match o with
        | Value n when is_guard_value n ->
            if result_is_guard then rename s (In_value n) (In_value i.id)
            else { nothing with stray = true }
        | _ -> s) s (op_operands i.op)
  | _ -> s

(* What is written on the instruction. [guards]: the values that are guards. *)
let note effect_of guards s (i : instr) =
  let changes change = Some { before = current s; change } in
  match i.op with
  | Machine { spec; _ } -> Option.bind (machine_change spec.name) (fun c -> changes (Some c))
  | Consume { authority = Value n; _ } when Hashtbl.mem guards n ->
      changes (Some (Irq_release { last = (match s.guards with
        | g :: _ -> g.holder = In_value n | [] -> false) }))
  | op ->
      match runs op with
      | None -> None
      | Some _ when Hashtbl.mem guards i.id -> changes (Some Irq_acquire)
      | Some (Indirect _) -> changes (Some Irq_may_unmask)
      | Some (Extern _) -> changes None
      | Some (Direct key) ->
          changes (match effect_of key with
            | Preserves -> None | Masks -> Some Irq_mask
            | Restores -> Some Irq_restore | May_unmask -> Some Irq_may_unmask)

let rec fill masked place =
  let authority = function
    | Cpu { holder; _ } -> Cpu { holder = fill masked holder; masked }
    | Guard { holder; lock } ->
        Guard { holder = fill masked holder; lock = (match lock with
          | Lock_place p -> Lock_place (fill masked p) | l -> l) }
    | Stopped { holder } -> Stopped { holder = fill masked holder }
    | Slot_token { holder } -> Slot_token { holder = fill masked holder } in
  if not (List.exists (function
      | Under _ -> true | Field _ | Index _ | Case _ | View_as _ -> false) place.path)
  then place else
  { place with path = List.map (function
      | Under a -> Under (authority a) | step -> step) place.path }

let fill_op masked op =
  let place = fill masked in
  match op with
  | Load (p, a, u) -> Load (place p, a, u)
  | Store (p, a, o) -> Store (place p, a, o)
  | Borrow (k, ph, p) -> Borrow (k, ph, place p)
  | Discriminant p -> Discriminant (place p)
  | Exchange (p, o) -> Exchange (place p, o)
  | Subslice s -> Subslice { s with base = place s.base }
  | op -> op

(* [masked]: every caller is known to have masked them. *)
let annotate ?(masked = false) effect_of (f : func) =
  let start =
    { stray = false; masked = if List.mem "interrupt" f.effects then Some By_contract
        else if List.mem "exception" f.effects || List.mem "nmi" f.effects
        then Some By_exception else if masked then Some By_contract else None;
      guards = List.filter_map (fun l -> match l.kind with
        | Param _ when is_guard l.local_ty ->
            Some { holder = In_local l.local_id; saved = None }
        | _ -> None) f.locals } in
  let guards = Hashtbl.create 8 in
  List.iter (fun b -> List.iter (fun i -> match i.ty with
    | Some t when is_guard t -> Hashtbl.replace guards i.id ()
    | _ -> ()) b.instrs) f.blocks;
  let blocks = Hashtbl.create 16 and entry = Hashtbl.create 16 in
  List.iter (fun b -> Hashtbl.replace blocks b.label b) f.blocks;
  let rec flow = function
    | [] -> ()
    | (label, incoming) :: rest ->
        let next = match Hashtbl.find_opt entry label with
          | None -> Some incoming
          | Some old ->
              let met = join old incoming in
              if met = old then None else Some met in
        match next with
        | None -> flow rest
        | Some s ->
            Hashtbl.replace entry label s;
            let b = Hashtbl.find blocks label in
            let out = List.fold_left (step effect_of guards) s b.instrs in
            flow (List.map (fun n -> (n, out)) (successors b.term) @ rest) in
  (match f.blocks with b :: _ -> flow [(b.label, start)] | [] -> ());
  { f with blocks = List.map (fun b ->
      let s = ref (Option.value (Hashtbl.find_opt entry b.label) ~default:nothing) in
      { b with instrs = List.map (fun i ->
          let filled = { i with op = fill_op (current !s) i.op;
                                irq = note effect_of guards !s i } in
          s := step effect_of guards !s i; filled) b.instrs }) f.blocks }
