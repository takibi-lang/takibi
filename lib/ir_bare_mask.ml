(* GitHub issues #809, #2136: a bare mask, computed on the common IR. An
   instruction that masks interrupts, run with no guard that restores them,
   leaves them masked for the rest of the flow, and a call that needs them
   unmasked there is an error. Which calls need that comes from the effect
   closure of the checker (Expr_types.unmasked_demands).

   A state is (current, depth, saved): [current] 1 unmasked, 2 possibly
   masked; [depth] the saves that are open, 0 to 3; [saved] what the outermost
   of them found. A save opens a level, and a restore, a function marked
   restores_saved_irq, closes one: an inner restore leaves interrupts masked,
   since the outer save masked them, and the outermost puts back [saved].
   Deeper saves than 3 are judged masked until they unwind. A function that
   returns a guard (irq_masking_guard or a lock guard word) leaves the state alone,
   and so does a restore with no open save, which pairs with such a guard:
   lib/ir_guards.ml covers the span the guard is live, including a path where
   the acquire failed and returned no guard, which these states cannot tell
   apart.

   A function that takes a mask guard by `sink`, returns a `usize` and is not
   restores_saved_irq ends the guard and leaves the mask: it hands the saved
   state on as a plain value. A call of it is a save and a mask, so that the
   restore of that value finds its save (#2737). Without this a mask taken
   through `mutex_irq_save` was not seen.

   An extern that says masks_irq returns with interrupts masked, a context
   switch that resumes under the mask (#2740). The walk joins the arms of a
   `match`, so a function that departs on one of its paths only hands the mask
   on in a guard of that path: a function that declares irq_masking_guard
   leaves the state alone here, and lib/ir_guards.ml follows the guard in the
   one variant case that holds it.

   Every other function is summarized for each entry state. An indirect call
   or a callee with no body and without that word leaves the state alone; a
   function that may return with interrupts masked is therefore not a value
   (#2264). *)

open Ir

(* A state is a number, so that a walk allocates nothing. [dead]: the point is
   not reached, or nothing is known of a callee yet. *)
let dead = -1
let entries = 16
let state current depth saved = (current - 1) * 8 + depth * 2 + (saved - 1)
let current s = s / 8 + 1
let depth s = s / 2 mod 4
let saved s = s mod 2 + 1
let plain = state 1 0 1

let join a b =
  if a < 0 then b else if b < 0 then a
  else state (max (current a) (current b)) (max (depth a) (depth b))
      (max (saved a) (saved b))

type action =
  | Keep
  | Save
  | Mask
  | Save_and_mask          (* hands a saved mask on as a plain value (#2737) *)
  | Unmask
  | Restore
  | Summary of string      (* what the function of this key does *)

type step = {
  action : action;
  inside_write : bool;     (* a part of the value that a mask write is given *)
  call : bool;             (* a call of a function, which may need them unmasked *)
  name : string;           (* the callee, as a message names it *)
  loc : Ast.loc;
}

type body = {
  key : string;
  steps : step array array;    (* by block; only the steps that are read *)
  next : int array array;
  returns : bool array;
}

let save s =
  if depth s = 0 then state (current s) 1 (current s)
  else state (current s) (min 3 (depth s + 1)) (saved s)

let apply summaries step s =
  let after = match step.action with
    | Keep -> s
    | Save -> save s
    | Mask -> state 2 (depth s) (saved s)
    | Save_and_mask -> let s = save s in state 2 (depth s) (saved s)
    | Unmask -> state 1 (depth s) (saved s)
    | Restore ->
        (match depth s with
         | 0 -> s
         | 1 -> state (saved s) 0 (saved s)
         | d -> state 2 (d - 1) (saved s))
    | Summary key -> (Hashtbl.find summaries key : int array).(s) in
  (* GitHub issue #2228: the read in csrw_sstatus(csrr_sstatus() | x) is no
     save. *)
  if step.inside_write && after >= 0 then state (current after) (depth s) (saved s)
  else after

(* ---- The steps of a function -------------------------------------------- *)

type roles = {
  guards : (string, unit) Hashtbl.t;
  restorers : (string, unit) Hashtbl.t;
  maskers : (string, unit) Hashtbl.t;     (* declared masks_irq, externs too *)
  savers : (string, unit) Hashtbl.t;      (* see the head of this file *)
  bodies : (string, unit) Hashtbl.t;      (* the functions that are summarized *)
}

let roles (program : Ir.program) =
  let r = { guards = Hashtbl.create 16; restorers = Hashtbl.create 16;
            maskers = Hashtbl.create 16; savers = Hashtbl.create 4;
            bodies = Hashtbl.create 1024 } in
  let rec is_mask_guard (ty : Ast.type_expr) = match ty with
    | (TypeSink t | TypeExists (_, _, t) | TypeSingleton (t, _))
      [@catch_all "a witness's sort says nothing of the guard"] ->
        is_mask_guard t
    | TypeNamed name | TypeIndexed (name, _) | TypeView (name, _) ->
        Hashtbl.mem Expr_types.irq_guards name
    | _ [@catch_all "only a named type can be a mask guard"] -> false in
  List.iter (fun (f : func) ->
    let has word = List.mem word f.effects in
    let guard = has Effect_rules.irq_masking_guard_annotation
      || List.exists (fun w -> Effect_rules.lock_guard_annotation w <> None) f.effects in
    let restorer = has Effect_rules.restores_saved_irq_annotation in
    (* GitHub issue #920: a masks_irq function masks, whatever its body does. *)
    let masker = has Effect_rules.masks_irq_annotation in
    if guard then Hashtbl.replace r.guards f.key ();
    if restorer then Hashtbl.replace r.restorers f.key ();
    if masker then Hashtbl.replace r.maskers f.key ();
    let saver = not (restorer || guard) && f.ret = Ast.TypeUsize
      && List.exists (fun (l : local) ->
           l.kind = Param Sunk && is_mask_guard l.local_ty) f.locals in
    if saver then Hashtbl.replace r.savers f.key ();
    if not (guard || restorer || masker || saver) && f.blocks <> [] then
      Hashtbl.replace r.bodies f.key ()) program.functions;
  (* GitHub issue #2740: an extern has no body to judge, only its word. *)
  List.iter (function
    | External_function { name; effects; _ } ->
        if List.mem Effect_rules.masks_irq_annotation effects then
          Hashtbl.replace r.maskers name ()
    | External_symbol _ -> ()) program.externals;
  r

(* What a call of the function or the instruction of this name does. *)
let action_of r name =
  if Instr_spec.is_irq_save name then Save
  else if Instr_spec.is_irq_mask name || Hashtbl.mem r.maskers name then Mask
  else if Hashtbl.mem r.savers name then Save_and_mask
  else if Instr_spec.is_irq_unmask name then Unmask
  else if Hashtbl.mem r.restorers name then Restore
  else if Hashtbl.mem r.guards name then Keep
  else if Hashtbl.mem r.bodies name then Summary name
  else Keep

(* The instructions whose results are parts of what a mask write is given. *)
let written_parts (f : func) =
  let parts = Hashtbl.create 4 in
  let writes (i : instr) = match i.op with
    | Machine { spec; _ } -> Instr_spec.is_irq_write spec.name
    | _ [@catch_all "only an instruction writes the mask"] -> false in
  if List.exists (fun (b : block) -> List.exists writes b.instrs) f.blocks then begin
    let defs = Hashtbl.create 64 in
    List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
      Hashtbl.replace defs i.id i) b.instrs) f.blocks;
    let rec visit = function
      | Value v ->
          if not (Hashtbl.mem parts v) then begin
            Hashtbl.replace parts v ();
            Option.iter (fun (i : instr) -> List.iter visit (op_operands i.op))
              (Hashtbl.find_opt defs v)
          end
      | Const _ -> () in
    List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
      if writes i then List.iter visit (op_operands i.op)) b.instrs) f.blocks
  end;
  parts

(* [all]: every instruction that can be a call is a step, for the states that
   are recorded, not only the ones that change a state or ask for one. *)
let body_of ?(all = false) r (f : func) =
  let parts = written_parts f in
  let blocks = Array.of_list f.blocks in
  let index = Hashtbl.create 16 in
  Array.iteri (fun n (b : block) -> Hashtbl.replace index b.label n) blocks;
  let step (i : instr) =
    let make ~call name =
      let action = action_of r name in
      if action = Keep && not call && not all then None else
      Some { action; inside_write = Hashtbl.mem parts i.id; call;
             name = Ir_ownership.source_name name; loc = i.loc } in
    match i.op with
    | Machine { spec; _ } -> make ~call:false spec.name
    | op [@catch_all "[runs] says which operations call a function"] ->
        match runs op with
        | Some (Direct key | Extern key) -> make ~call:true key
        | Some (Indirect _) ->
            Some { action = Keep; inside_write = false; call = true;
                   name = "<indirect call>"; loc = i.loc }
        | None -> None in
  { key = f.key;
    steps = Array.map (fun (b : block) ->
      Array.of_list (List.filter_map step b.instrs)) blocks;
    next = Array.map (fun (b : block) ->
      Array.of_list (List.map (Hashtbl.find index) (successors b.term))) blocks;
    (* A noreturn function returns in no state, whatever ends its body. *)
    returns = Array.map (fun (b : block) ->
      match b.term with
      | Return _ -> not (List.mem "noreturn" f.effects)
      | Goto _ | Branch _ | Switch _ | Unreachable -> false) blocks }

(* ---- One walk ----------------------------------------------------------- *)

(* The arrays of a walk, as long as the longest function. Every function is
   walked for up to 16 entry states, so a walk allocates nothing. *)
type walk = {
  incoming : int array;       (* the state at the entry of each block *)
  masker : string array;      (* the callee that last masked on the way there *)
  pending : int array;
  queued : bool array;
}

let walk_of bodies =
  let n = List.fold_left (fun n body -> max n (Array.length body.steps)) 1 bodies in
  { incoming = Array.make n dead; masker = Array.make n "";
    pending = Array.make n 0; queued = Array.make n false }

(* Fills [w] for [body] entered in [entry], and gives the state that the
   function returns in. *)
let flow summaries w body entry =
  let n = Array.length body.steps in
  Array.fill w.incoming 0 n dead;
  Array.fill w.masker 0 n (List.hd Instr_spec.(names_with_role Irq_mask));
  let exit = ref dead and top = ref 1 in
  w.incoming.(0) <- entry;
  w.pending.(0) <- 0;
  w.queued.(0) <- true;
  while !top > 0 do
    decr top;
    let b = w.pending.(!top) in
    w.queued.(b) <- false;
    let s = ref w.incoming.(b) and by = ref w.masker.(b) in
    let steps = body.steps.(b) in
    let k = ref 0 in
    while !s >= 0 && !k < Array.length steps do
      let after = apply summaries steps.(!k) !s in
      if after >= 0 && current after = 2 && current !s <> 2 then by := steps.(!k).name;
      s := after;
      incr k
    done;
    if !s >= 0 then begin
      if body.returns.(b) then exit := join !exit !s;
      let next = body.next.(b) in
      for i = 0 to Array.length next - 1 do
        let j = next.(i) in
        let met = join w.incoming.(j) !s in
        if met <> w.incoming.(j) then begin
          if current !s = 2 && (w.incoming.(j) < 0 || current w.incoming.(j) <> 2) then
            w.masker.(j) <- !by;
          w.incoming.(j) <- met;
          if not w.queued.(j) then begin
            w.queued.(j) <- true;
            w.pending.(!top) <- j;
            incr top
          end
        end
      done
    end
  done;
  !exit

(* ---- The program -------------------------------------------------------- *)

let never = Array.make entries dead
let unchanged = Array.init entries Fun.id

let summarize w bodies =
  let summaries = Hashtbl.create 1024 and callers = Hashtbl.create 1024 in
  List.iter (fun body ->
    Hashtbl.replace summaries body.key never;
    Array.iter (Array.iter (fun step -> match step.action with
      | Summary key -> Hashtbl.add callers key body
      | _ -> ())) body.steps) bodies;
  (* Whether every callee keeps each state or returns from none: then which
     paths run does not depend on the entry state, and one walk answers for
     all of them. *)
  let uniform body = Array.for_all (Array.for_all (fun step -> match step.action with
    | Keep -> true
    | Summary key -> let outs = Hashtbl.find summaries key in
        outs = never || outs = unchanged
    | _ -> false)) body.steps in
  let pending = Queue.create () and queued = Hashtbl.create 1024 in
  let add body = if not (Hashtbl.mem queued body.key) then begin
    Hashtbl.replace queued body.key (); Queue.add body pending end in
  List.iter add bodies;
  while not (Queue.is_empty pending) do
    let body = Queue.pop pending in
    Hashtbl.remove queued body.key;
    let walked entry = flow summaries w body entry in
    let next =
      if uniform body then if walked plain < 0 then never else unchanged
      else Array.init entries walked in
    let old = Hashtbl.find summaries body.key in
    (* Joined with what was found before, so that the rounds end. *)
    let next = if old = never then next else Array.map2 join old next in
    if next <> old then begin
      Hashtbl.replace summaries body.key next;
      List.iter add (Hashtbl.find_all callers body.key)
    end
  done;
  summaries

let errors (program : Ir.program) =
  let demands = Expr_types.unmasked_demands in
  let linear = Expr_types.linear_results in
  let values = !Expr_types.function_values in
  if Hashtbl.length demands = 0 && Hashtbl.length linear = 0 && values = [] then []
  else
    let r = roles program in
    let bodies = List.filter_map (fun (f : func) ->
      if f.blocks = [] then None else Some (f, body_of r f)) program.functions in
    let w = walk_of (List.map snd bodies) in
    let summaries = summarize w (List.filter_map (fun (_, body) ->
      if Hashtbl.mem r.bodies body.key then Some body else None) bodies) in
    let found = ref [] in
    let report loc message = found := (loc, message) :: !found in
    List.iter (fun ((f : func), body) ->
      (* GitHub issue #2227: a linear value that comes back with a save not
         yet restored is what gives the mask back, so its type is an interrupt
         guard. Without the word the order rule would not see it. *)
      if Hashtbl.mem linear f.key
         && not (List.mem Effect_rules.irq_masking_guard_annotation f.effects)
         && not (Hashtbl.mem r.restorers f.key) then begin
        let exit = flow summaries w body plain in
        if exit >= 0 && depth exit > 0 then
          report f.def_loc (Printf.sprintf
            "function '%s' may return a linear value with the interrupt mask \
             saved and not restored, so that value is an interrupt guard; \
             declare !{irq_masking_guard} on it (#2227)"
            (Ir_ownership.source_name f.key))
      end;
      let asks = Array.exists (Array.exists (fun step ->
        step.call && Hashtbl.mem demands (Types.loc_key step.loc))) body.steps in
      if asks then begin
        ignore (flow summaries w body plain);
        Array.iteri (fun b steps ->
          let s = ref w.incoming.(b) and by = ref w.masker.(b) in
          Array.iter (fun step -> if !s >= 0 then begin
            if step.call && current !s = 2 then
              Option.iter (fun what ->
                report step.loc (Printf.sprintf
                  "%s, but function '%s' may \
                   have masked them with no guard earlier on this path (at the \
                   call to '%s'); two cores retrying a world stop with IRQs \
                   masked time each other out forever (#809). Unmask first, or \
                   mask through an irq_masking_guard and release it before the \
                   call"
                  (Lazy.force what) (Ir_ownership.source_name f.key) !by))
                (Hashtbl.find_opt demands (Types.loc_key step.loc));
            let after = apply summaries step !s in
            if after >= 0 && current after = 2 && current !s <> 2 then by := step.name;
            s := after
          end) steps) body.steps
      end) bodies;
    (* A function that returns with interrupts masked is read as a mask at a
       direct call; a function type cannot say so (GitHub issue #2264). *)
    List.iter (fun (loc, key) ->
      let step = { action = action_of r key; inside_write = false; call = false;
                   name = key; loc } in
      let after = apply summaries step plain in
      if after >= 0 && current after = 2 then
        report loc (Printf.sprintf
          "function '%s' cannot be used as a value: it may return with IRQs \
           masked, which a function type cannot state (#2264)"
          (Ir_ownership.source_name key))) values;
    !found

(* GitHub issue #2737: fills the tables of --facts irqmask.tsv (Expr_types):
   at every call whether IRQs may be masked when the function is entered open,
   and when it is entered masked. So one pair of walks serves every caller; who
   enters a function masked is a closure over the calls, which the reader of
   the facts takes. A body none of whose calls changes the mask is not walked
   again: each of its calls is reached as the function was entered. The
   instances of a generic function share their places, so one that changes the
   mask makes them all walked. *)
let record_states (program : Ir.program) =
  let r = roles program in
  let bodies = List.filter_map (fun (f : func) ->
    if f.blocks = [] then None else Some (f, body_of ~all:true r f))
      program.functions in
  let w = walk_of (List.map snd bodies) in
  let summaries = summarize w (List.filter_map (fun (_, body) ->
    if Hashtbl.mem r.bodies body.key then Some body else None) bodies) in
  let changes body =
    not (Hashtbl.mem r.bodies body.key)
    || Array.exists (Array.exists (fun step -> match step.action with
         | Keep -> false
         | Summary key -> let outs = Hashtbl.find summaries key in
             outs <> never && outs <> unchanged
         | Save | Mask | Save_and_mask | Unmask | Restore -> true)) body.steps in
  List.iter (fun ((f : func), body) ->
    (match Hashtbl.find_opt summaries body.key with
     | Some outs when outs.(plain) >= 0 && current outs.(plain) = 2 ->
         Hashtbl.replace Expr_types.irq_returns_masked f.def_loc ()
     | Some _ | None -> ());
    if changes body then Hashtbl.replace Expr_types.irq_walked f.def_loc ())
    bodies;
  (* A second pass: instantiations of one generic function share a place. *)
  List.iter (fun ((f : func), body) ->
    if Hashtbl.mem Expr_types.irq_walked f.def_loc then
      List.iter (fun (entry, bit) ->
        ignore (flow summaries w body entry);
        Array.iteri (fun b steps ->
          let s = ref w.incoming.(b) in
          Array.iter (fun step -> if !s >= 0 then begin
            if current !s = 2 then Expr_types.note_irq_state step.loc bit;
            s := apply summaries step !s
          end) steps) body.steps)
        [ plain, Expr_types.irq_masked_here;
          state 2 0 2, Expr_types.irq_masked_from_entry ]) bodies
