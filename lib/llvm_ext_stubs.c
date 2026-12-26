/* Project-local bridge to LLVMBuildAtomicCmpXchg, which LLVM 19 exposes in
   llvm-c/Core.h but omits from its OCaml bindings. */
#include <caml/custom.h>
#include <caml/mlvalues.h>
#include <caml/alloc.h>
#include <caml/memory.h>
#include <llvm-c/Core.h>
#include <llvm-c/DebugInfo.h>

extern value to_val(void *ptr);
extern void *from_val(value v);

#define Value_val(v) ((LLVMValueRef)from_val(v))
#define Builder_val(v) (*(LLVMBuilderRef *)(Data_custom_val(v)))

CAMLprim value takibi_llvm_build_atomic_cmpxchg_native(
    value ptr, value expected, value desired, value success_order,
    value failure_order, value single_thread, value name, value builder) {
  LLVMValueRef instruction = LLVMBuildAtomicCmpXchg(
      Builder_val(builder), Value_val(ptr), Value_val(expected),
      Value_val(desired), Int_val(success_order), Int_val(failure_order),
      Bool_val(single_thread));
  LLVMSetValueName(instruction, String_val(name));
  return to_val(instruction);
}

CAMLprim value takibi_llvm_set_relaxed(value access, value bytes) {
  LLVMSetOrdering(Value_val(access), LLVMAtomicOrderingMonotonic);
  LLVMSetAlignment(Value_val(access), Int_val(bytes));
  return Val_unit;
}

CAMLprim value takibi_llvm_build_atomic_cmpxchg_bytecode(value *argv,
                                                          int argn) {
  (void)argn;
  return takibi_llvm_build_atomic_cmpxchg_native(
      argv[0], argv[1], argv[2], argv[3], argv[4], argv[5], argv[6], argv[7]);
}

/* LLVMCreateTypeAttribute, for `sret(<ty>)` (GitHub issue #962): the OCaml
   bindings create enum and string attributes only. */
CAMLprim value takibi_llvm_create_type_attr(value context, value name,
                                            value type) {
  unsigned kind = LLVMGetEnumAttributeKindForName(String_val(name),
                                                  caml_string_length(name));
  return to_val(LLVMCreateTypeAttribute(
      (LLVMContextRef)from_val(context), kind, (LLVMTypeRef)from_val(type)));
}

/* GitHub issue #2529: the upstream binding passes the value through
   Int_val, so an enum case from 2^31 on had another value in DWARF. */
CAMLprim value takibi_llvm_dibuild_create_enumerator(
    value builder, value name, value number, value is_unsigned) {
  return to_val(LLVMDIBuilderCreateEnumerator(
      *(LLVMDIBuilderRef *)(Data_custom_val(builder)), String_val(name),
      caml_string_length(name), Int64_val(number), Bool_val(is_unsigned)));
}

/* GitHub issue #964: the types a GEP steps through and an alloca holds,
   for measuring which bytes of a local are read. */
CAMLprim value takibi_llvm_gep_source_element_type(value gep) {
  return to_val(LLVMGetGEPSourceElementType(Value_val(gep)));
}

CAMLprim value takibi_llvm_allocated_type(value alloca) {
  return to_val(LLVMGetAllocatedType(Value_val(alloca)));
}

/* GitHub issue #1887: the LLVM 20 OCaml bindings build every array result
   with caml_alloc_tuple_uninit(n), which calls caml_alloc_small(0, 0) for
   an empty result. A zero-size minor block is invalid in OCaml 5: it
   corrupts the minor heap, and a later GC scan reads a raw word as a
   pointer (seen as a segfault in caml_darken). These are the same
   bindings with the empty case returning Atom(0), the shared empty
   array. The fields hold tagged LLVM pointers (to_val sets bit 0) or
   tagged ints, so filling an uninitialised block without caml_initialize
   is what the upstream code does too; nothing in between allocates. */
static value takibi_alloc_array(mlsize_t n) {
  if (n == 0) return Atom(0);
  if (n <= Max_young_wosize) return caml_alloc_small(n, 0);
  return caml_alloc_shr(n, 0);
}

#define Type_val(v) ((LLVMTypeRef)from_val(v))

CAMLprim value takibi_llvm_param_types(value fn_ty) {
  unsigned n = LLVMCountParamTypes(Type_val(fn_ty));
  value tys = takibi_alloc_array(n);
  if (n == 0) return tys;
  LLVMGetParamTypes(Type_val(fn_ty), (LLVMTypeRef *)Op_val(tys));
  for (unsigned i = 0; i < n; ++i)
    Field(tys, i) = to_val((LLVMTypeRef)Field(tys, i));
  return tys;
}

CAMLprim value takibi_llvm_struct_element_types(value struct_ty) {
  unsigned n = LLVMCountStructElementTypes(Type_val(struct_ty));
  value tys = takibi_alloc_array(n);
  if (n == 0) return tys;
  LLVMGetStructElementTypes(Type_val(struct_ty), (LLVMTypeRef *)Op_val(tys));
  for (unsigned i = 0; i < n; ++i)
    Field(tys, i) = to_val((LLVMTypeRef)Field(tys, i));
  return tys;
}

CAMLprim value takibi_llvm_indices(value instr) {
  unsigned n = LLVMGetNumIndices(Value_val(instr));
  const unsigned *indices = LLVMGetIndices(Value_val(instr));
  value arr = takibi_alloc_array(n);
  for (unsigned i = 0; i < n; ++i) Field(arr, i) = Val_int(indices[i]);
  return arr;
}

CAMLprim value takibi_llvm_params(value fn) {
  unsigned n = LLVMCountParams(Value_val(fn));
  value params = takibi_alloc_array(n);
  if (n == 0) return params;
  LLVMGetParams(Value_val(fn), (LLVMValueRef *)Op_val(params));
  for (unsigned i = 0; i < n; ++i)
    Field(params, i) = to_val((LLVMValueRef)Field(params, i));
  return params;
}

CAMLprim value takibi_llvm_call_site_attrs(value call, value index) {
  unsigned n = LLVMGetCallSiteAttributeCount(Value_val(call), Int_val(index));
  value attrs = takibi_alloc_array(n);
  if (n == 0) return attrs;
  LLVMGetCallSiteAttributes(Value_val(call), Int_val(index),
                            (LLVMAttributeRef *)Op_val(attrs));
  for (unsigned i = 0; i < n; ++i)
    Field(attrs, i) = to_val((LLVMAttributeRef)Field(attrs, i));
  return attrs;
}

CAMLprim value takibi_llvm_function_attrs(value fn, value index) {
  unsigned n = LLVMGetAttributeCountAtIndex(Value_val(fn), Int_val(index));
  value attrs = takibi_alloc_array(n);
  if (n == 0) return attrs;
  LLVMGetAttributesAtIndex(Value_val(fn), Int_val(index),
                           (LLVMAttributeRef *)Op_val(attrs));
  for (unsigned i = 0; i < n; ++i)
    Field(attrs, i) = to_val((LLVMAttributeRef)Field(attrs, i));
  return attrs;
}
