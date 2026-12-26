(* Compiler-owned synchronous byte-I/O descriptors. The two words are private
   to the compiler; source cannot forge or mutate an address/extent pair. *)
open Ast

let read_type = "IoReadSpan"
let write_type = "IoWriteSpan"
let is_type n = n = read_type || n = write_type
let loc = Ast.compiler_loc "io_span"
let system_call = Builtin_safety.Needs
  "the call crosses the synchronous syscall ABI, and the kernel uses the spans \
   only during it"
let table = Builtin_safety.[
  "io_read_span", Safe; "io_write_span", Safe; "io_span_length", Safe;
  "io_span_end", Safe; "io_readv", system_call; "io_writev", system_call]
let names = List.map fst table
let constructor = function
  | "io_read_span" -> Some read_type
  | "io_write_span" -> Some write_type
  | _ -> None

let run prog =
  prog @ List.map (fun name ->
    OwnedStructDef (name, KindLinear, ["loan", TypeUsize],
      ["address", TypeUsize; "length", TypeUsize], false, None,
      ["address"; "length"], false, loc)) [read_type; write_type]
