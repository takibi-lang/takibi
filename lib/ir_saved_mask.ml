(* GitHub issue #2472: which calls give back a saved interrupt mask that is not
   in a guard.

   The order rule of lib/ir_guards.ml follows guards. A saved mask can also be
   a plain integer: `let f = save(); ... restore(f);`. This file says, for each
   function, whether it gives back such an integer that it did not save itself:
   one from its caller, by a parameter, or one from outside, by a global or a
   constant. What it takes from a guard is not listed, because the caller gives
   that guard away and the order rule sees it. For a mask that the function
   saves itself the file names the calls that gave it, and lib/ir_guards.ml
   knows which guards were taken after them.

   The trace is of data, not of time, and it asks too much rather than too
   little: every store to a local counts, whatever field it writes and whether
   or not it comes first, and what a call returns also comes from the integers
   that the call is given, but not from what a pointer refers to.
   Trusted, as before: the word `restores_saved_irq`. *)

open Ir

(* The plain saved masks that a function gives back and did not save. *)
type loose = { params : int list; outside : bool }

type source = {
  from : loose;
  calls : int list;       (* the calls of the function that gave it *)
  guards : int list;      (* the locals of a guard's type that it was in *)
}

let none = { params = []; outside = false }
let nowhere = { from = none; calls = []; guards = [] }
let outside = { nowhere with from = { none with outside = true } }

let union a b = List.sort_uniq compare (a @ b)
let join_loose a b = { params = union a.params b.params; outside = a.outside || b.outside }
let join a b = { from = join_loose a.from b.from; calls = union a.calls b.calls;
                 guards = union a.guards b.guards }

let rec is_address (t : Ast.type_expr) = match t with
  | TypePtr _ | TypeSlice _ | TypeRef _ | TypeRefMut _ -> true
  | TypeSingleton (t, _) | TypeExists (_, _, t) | TypeRefined (_, _, t, _) -> is_address t
  | _ -> false

let params (f : func) = List.filter (fun (l : local) -> match l.kind with
  | Param _ -> true | Binding | Slot -> false) f.locals

(* The type of an operand. *)
let type_of defs = function
  | Const (_, t) -> Some t
  | Value v -> Option.bind (Hashtbl.find_opt defs v) (fun (i : instr) -> i.ty)

(* The source of an operand of [f]. [is_guard]: a value of the type holds a
   guard of the mask. *)
let tracer ~is_guard (f : func) =
  let defs = Hashtbl.create 64 and stores = Hashtbl.create 16 in
  let position = Hashtbl.create 8 and guards = Hashtbl.create 8 in
  List.iteri (fun n (l : local) -> Hashtbl.replace position l.local_id n) (params f);
  List.iter (fun (l : local) ->
    if is_guard l.local_ty then Hashtbl.replace guards l.local_id ()) f.locals;
  List.iter (fun (b : block) -> List.iter (fun (i : instr) ->
    Hashtbl.replace defs i.id i;
    match i.op with
    | Store ({ root = Local l; _ }, _, o) | Exchange ({ root = Local l; _ }, o) ->
        Hashtbl.add stores l o
    | _ -> ()) b.instrs) f.blocks;
  let plain o = match type_of defs o with
    | Some t -> not (is_address t || is_guard t) | None -> true in
  let rec operands seen = List.fold_left (fun s o -> join s (operand seen o)) nowhere
  and operand seen = function
    | Const _ -> nowhere
    | Value v -> (match Hashtbl.find_opt defs v with
        | None -> nowhere
        | Some i -> match i.op with
          | Load (p, _, _) | Borrow (_, _, p) | Exchange (p, _) -> place seen p
          | Machine _ -> { nowhere with calls = [v] }
          | op when runs op <> None ->
              join { nowhere with calls = [v] }
                (operands seen (List.filter plain (op_operands op)))
          | op -> operands seen (op_operands op))
  and place seen p = match p.root with
    | Global _ -> outside
    (* Behind an address that a call gave is nothing that the call saved. *)
    | Pointee o ->
        let s = operand seen o in
        if s.calls <> [] then join s outside else s
    | Local l when Hashtbl.mem guards l -> { nowhere with guards = [l] }
    | Local l when List.mem l seen -> nowhere
    | Local l ->
        join { nowhere with from = { none with
                 params = Option.to_list (Hashtbl.find_opt position l) } }
          (operands (l :: seen) (Hashtbl.find_all stores l)) in
  let source o =
    let s = operand [] o in
    if s = nowhere then outside else s in     (* nothing but constants *)
  (* The plain values among the arguments that a callee gives back. *)
  fun loose op ->
    let arguments = Array.of_list (match op with
      | Call { arguments; _ } | Pool { arguments; _ } | Protocol { arguments; _ } -> arguments
      | _ -> []) in
    let is_plain o = match type_of defs o with
      | Some t -> not (is_guard t) | None -> true in
    List.filter_map (fun n ->
      if n < Array.length arguments && is_plain arguments.(n)
      then Some (source arguments.(n)) else None) loose.params
    @ if loose.outside then [outside] else []

(* [node] names the callee of an instruction as the call graph does, [callers]
   lists the callers of a name, and [scoped] the functions that a scoped
   callback stands for. [restorers]: declared restores_saved_irq. *)
let table (program : Ir.program) ~is_guard ~node ~callers ~scoped ~restorers =
  let found = Hashtbl.create 32 and functions = Hashtbl.create 1024 in
  List.iter (fun (f : func) -> Hashtbl.replace functions f.key f) program.functions;
  (* A restore gives back whatever it is given. *)
  List.iter (fun key ->
    let types = match Hashtbl.find_opt functions key with
      | Some f -> List.map (fun (l : local) -> Some l.local_ty) (params f)
      | None -> List.concat_map (function
          | External_function { name; params; _ } when name = key -> params
          | _ -> []) program.externals in
    let plain = List.concat (List.mapi (fun n t -> match t with
      | Some t when is_guard t -> [] | _ -> [n]) types) in
    Hashtbl.replace found key { params = plain; outside = types = [] }) restorers;
  let summary key = match Hashtbl.find_opt functions key with
    | None -> List.fold_left (fun all target -> match Hashtbl.find_opt found target with
        | Some loose -> join_loose all loose | None -> all) none (scoped key)
    | Some f ->
        let sources = lazy (tracer ~is_guard f) and name = node f in
        List.fold_left (fun all (b : block) -> List.fold_left (fun all (i : instr) ->
          match Option.bind (name i) (Hashtbl.find_opt found) with
          | None -> all
          | Some loose -> List.fold_left (fun all s -> join_loose all s.from) all
              ((Lazy.force sources) loose i.op)) all b.instrs) none f.blocks in
  let pending = Queue.of_seq (List.to_seq restorers) in
  while not (Queue.is_empty pending) do
    List.iter (fun caller -> if not (List.mem caller restorers) then begin
      let next = summary caller in
      if next <> none && Hashtbl.find_opt found caller <> Some next then begin
        Hashtbl.replace found caller next; Queue.add caller pending end end)
      (List.sort_uniq compare (callers (Queue.pop pending)))
  done;
  found
