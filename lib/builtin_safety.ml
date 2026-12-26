(* Whether a compiler built-in counts as an `unsafe fn` (GitHub issue #2137;
   docs/MEMORY_MODEL.md section 8). Every row of the built-in tables
   (Language_words, Instr_spec, Atomic_spec, Io_span) states it, so a new
   built-in is not added without the decision. *)

type t =
  | Safe               (* no argument can break a memory rule *)
  | Needs of string    (* what the caller has to show, for the error *)

let condition = function
  | Safe -> None
  | Needs condition -> Some condition
