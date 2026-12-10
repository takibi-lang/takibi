// Enable the frame metadata option missing from LLVM 20's public C API.
#include <llvm-c/Core.h>
#include <llvm-c/TargetMachine.h>
#include <llvm/Config/llvm-config.h>
#include <llvm/Target/TargetMachine.h>

#include <caml/custom.h>
#include <caml/mlvalues.h>

static_assert(LLVM_VERSION_MAJOR == 20, "review the LLVM TargetMachine ABI");

// LLVM 20's OCaml target binding stores LLVMTargetMachineRef in a custom
// block. The C target binding wraps llvm::TargetMachine* as that opaque ref.
extern "C" CAMLprim value takibi_llvm_enable_stack_size_section(value machine) {
  auto ref = *static_cast<LLVMTargetMachineRef *>(Data_custom_val(machine));
  reinterpret_cast<llvm::TargetMachine *>(ref)->Options.EmitStackSizeSection = true;
  return Val_unit;
}

// #1596: the header major this file was compiled against, and the major of
// the LLVM library actually linked into the executable.  The write above
// uses header field offsets, so the two must agree before it runs.
extern "C" CAMLprim value takibi_llvm_header_major(value unit) {
  (void)unit;
  return Val_int(LLVM_VERSION_MAJOR);
}

extern "C" CAMLprim value takibi_llvm_linked_major(value unit) {
  (void)unit;
  unsigned major = 0, minor = 0, patch = 0;
  LLVMGetVersion(&major, &minor, &patch);
  return Val_int(major);
}
