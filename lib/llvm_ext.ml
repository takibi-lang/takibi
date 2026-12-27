(* Narrow project-local bindings for LLVM APIs absent from LLVM 20's OCaml
   package. Keep this surface caller-driven rather than mirroring Core.h. *)

external build_atomic_cmpxchg :
  Llvm.llvalue -> Llvm.llvalue -> Llvm.llvalue ->
  Llvm.AtomicOrdering.t -> Llvm.AtomicOrdering.t -> bool -> string ->
  Llvm.llbuilder -> Llvm.llvalue
  = "takibi_llvm_build_atomic_cmpxchg_bytecode"
    "takibi_llvm_build_atomic_cmpxchg_native"

(* GitHub issue #2182: makes a built load or store an LLVM atomic with the
   relaxed ("monotonic") ordering, aligned to [bytes]. *)
external set_relaxed : Llvm.llvalue -> int -> unit
  = "takibi_llvm_set_relaxed" [@@noalloc]

external create_type_attr :
  Llvm.llcontext -> string -> Llvm.lltype -> Llvm.llattribute
  = "takibi_llvm_create_type_attr"

external gep_source_element_type : Llvm.llvalue -> Llvm.lltype
  = "takibi_llvm_gep_source_element_type"

external allocated_type : Llvm.llvalue -> Llvm.lltype
  = "takibi_llvm_allocated_type"

(* GitHub issue #2529: the upstream binding cuts the value to 32 bits. *)
external dibuild_create_enumerator :
  Llvm_debuginfo.lldibuilder -> name:string -> value:int64 ->
  is_unsigned:bool -> Llvm.llmetadata
  = "takibi_llvm_dibuild_create_enumerator"

(* GitHub issue #2669: not TargetMachine.create's ~code_model. The type of
   the OCaml binding lacks LLVM's [Tiny], so its CodeModel.Kernel is the C
   API's Small: the object then takes addresses as 32 zero-extended bits,
   which no link in the top 2 GiB can hold (llvm.20-static). *)
external set_kernel_code_model : Llvm_target.TargetMachine.t -> unit
  = "takibi_llvm_set_kernel_code_model" [@@noalloc]

(* GitHub issue #2669: the C API cannot say that a symbol is defined in the
   same link. *)
external set_dso_local : Llvm.llvalue -> unit
  = "takibi_llvm_set_dso_local" [@@noalloc]

external enable_stack_size_section : Llvm_target.TargetMachine.t -> unit
  = "takibi_llvm_enable_stack_size_section" [@@noalloc]

(* #2155: the ConstantHoisting pass of every later code generation in this
   process, so each compilation says what it wants. *)
external set_constant_hoisting : bool -> unit
  = "takibi_llvm_set_constant_hoisting"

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

(* GitHub issue #2343: whether LLVM knows [name] as a C library function. *)
external is_c_library_name_raw : string -> string -> bool
  = "takibi_llvm_is_c_library_name"
let is_c_library_name ~triple name = is_c_library_name_raw triple name

(* GitHub issue #1887: the upstream bindings of these return arrays built
   with caml_alloc_small(0, 0) when empty, which corrupts the OCaml 5 heap.
   The same functions with a valid empty array; llvm_gen.ml opens this
   after Llvm, and scripts/check_llvm_safe_bindings.py refuses a direct
   use of the upstream names. *)
module Safe = struct
  external param_types : Llvm.lltype -> Llvm.lltype array
    = "takibi_llvm_param_types"
  external struct_element_types : Llvm.lltype -> Llvm.lltype array
    = "takibi_llvm_struct_element_types"
  external indices : Llvm.llvalue -> int array = "takibi_llvm_indices"
  external params : Llvm.llvalue -> Llvm.llvalue array = "takibi_llvm_params"
  external call_site_attrs_raw : Llvm.llvalue -> int -> Llvm.llattribute array
    = "takibi_llvm_call_site_attrs"
  external function_attrs_raw : Llvm.llvalue -> int -> Llvm.llattribute array
    = "takibi_llvm_function_attrs"
  let attr_index : Llvm.AttrIndex.t -> int = function
    | Llvm.AttrIndex.Function -> -1
    | Llvm.AttrIndex.Return -> 0
    | Llvm.AttrIndex.Param n -> 1 + n
  let call_site_attrs call index = call_site_attrs_raw call (attr_index index)
  let function_attrs fn index = function_attrs_raw fn (attr_index index)
end
