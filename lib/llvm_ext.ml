(* Narrow project-local bindings for LLVM APIs absent from LLVM 20's OCaml
   package. Keep this surface caller-driven rather than mirroring Core.h. *)

external build_atomic_cmpxchg :
  Llvm.llvalue -> Llvm.llvalue -> Llvm.llvalue ->
  Llvm.AtomicOrdering.t -> Llvm.AtomicOrdering.t -> bool -> string ->
  Llvm.llbuilder -> Llvm.llvalue
  = "takibi_llvm_build_atomic_cmpxchg_bytecode"
    "takibi_llvm_build_atomic_cmpxchg_native"

external create_type_attr :
  Llvm.llcontext -> string -> Llvm.lltype -> Llvm.llattribute
  = "takibi_llvm_create_type_attr"

external gep_source_element_type : Llvm.llvalue -> Llvm.lltype
  = "takibi_llvm_gep_source_element_type"

external allocated_type : Llvm.llvalue -> Llvm.lltype
  = "takibi_llvm_allocated_type"

external enable_stack_size_section : Llvm_target.TargetMachine.t -> unit
  = "takibi_llvm_enable_stack_size_section" [@@noalloc]

(* #1596: lib/llvm_target_stubs.cpp writes TargetOptions at the offsets of
   the LLVM headers it was compiled against.  If the opam bindings link a
   different LLVM major, those writes land at wrong offsets (an unpinned
   reinstall of llvm.20-static against LLVM 19 headers dropped .stack_sizes
   from every kernel object).  Refuse to run instead. *)
external header_major : unit -> int = "takibi_llvm_header_major" [@@noalloc]
external linked_major : unit -> int = "takibi_llvm_linked_major" [@@noalloc]

let major_mismatch ~header ~linked =
  if header = linked then None
  else
    Some
      (Printf.sprintf
         "takibi: LLVM major mismatch (#1596): lib/llvm_target_stubs.cpp was \
          compiled against LLVM %d headers, but the executable links LLVM %d \
          (opam llvm bindings).  Reinstall the pinned bindings with `opam \
          install llvm.%d-static` (see .devcontainer/devcontainer.json and \
          takibi.opam), then rebuild."
         header linked header)

let check_linked_major () =
  match major_mismatch ~header:(header_major ()) ~linked:(linked_major ()) with
  | None -> ()
  | Some msg -> prerr_endline msg; exit 2
