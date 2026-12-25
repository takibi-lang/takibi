(* GitHub issue #2136: what each instruction of the common IR does to places
   and to the values it is given. Every analysis that has to know when
   something ends asks here, so the answer is written once.

   There is no wildcard case below. A new instruction does not compile until
   this file says what it does. *)

open Ir

type event =
  | Reads of place          (* its content or its address; it stays as it was *)
  | Moves_out of place      (* the content leaves: nothing is left behind *)
  | Writes of place         (* what was there is overwritten *)
  | Starts of int           (* the local's storage begins, and is empty *)
  | Stops of int            (* it ends, with whatever it holds *)
  | Takes of operand
      (* The operation gets the value. An authority in it is given up; the
         type of the operand says whether there is one, or only a borrow. *)

(* In the order they happen: the operands, then the places. *)
let of_op op =
  let takes = List.map (fun o -> Takes o) in
  (* An index is an operand. An access under a guard or a token also needs its
     holder to be there. *)
  let through p = if p.path = [] && (match p.root with Pointee _ -> false | _ -> true) then []
    else takes (place_operands p)
         @ List.map (fun h -> Reads h) (List.tl (nested_places p)) in
  match op with
  | Storage_live id -> [Starts id]
  | Storage_dead id -> [Stops id]
  | Load (p, _, Move) -> through p @ [Moves_out p]
  | Load (p, _, (Copy | Reborrow _)) -> through p @ [Reads p]
  | Store (p, _, v) -> through p @ [Takes v; Writes p]
  | Borrow (_, _, p) | Discriminant p -> through p @ [Reads p]
  | Subslice { base; lo; hi; _ } -> through base @ takes [lo; hi] @ [Reads base]
  (* The old content is the result, so nothing is lost. *)
  | Exchange (p, v) -> through p @ [Takes v; Moves_out p; Writes p]
  (* The borrow was made, and its place read, by an earlier instruction. *)
  | Activate _ -> []
  (* The authority of a `preempt_off` block is an ordinary value in a local. *)
  | Cpu_begin _ | Cpu_end _ -> []
  | Fence _ | Cpu_event _ -> []
  | Binary { left; right; _ } -> takes [left; right]
  | Bitnot o | Component (o, _) | Length o | Zero_range o | Assume_init o
  | Expect_case { value = o; _ } ->
      takes [o]
  | Convert { operand; _ } -> takes [operand]
  | Aggregate (_, os) | Compute (_, os) | Mint (_, os) -> takes os
  | Slice_equal (a, b) -> takes [a; b]
  | Copy_range { target; source } -> takes [target; source]
  | Machine { operands; _ } -> takes operands
  | Atomic_op { address; operands; _ } -> takes (address :: operands)
  (* The call that follows names the same value again. *)
  | Consume { authority; _ } -> takes [authority]
  | Call { callee = Indirect f; arguments; _ } -> takes (f :: arguments)
  | Call { callee = Direct _ | Extern _; arguments; _ }
  | Pool { arguments; _ } | Protocol { arguments; _ } -> takes arguments
  | Publish _ | Dma _ | Io_span _ -> takes (op_operands op)

let of_term = function
  | Return (Some o) | Branch (o, _, _) | Switch { on = o; _ } -> [Takes o]
  | Return None | Goto _ | Unreachable -> []
