// Enable the frame metadata option missing from LLVM 20's public C API.
#include <llvm-c/Core.h>
#include <llvm-c/TargetMachine.h>
#include <llvm/Analysis/TargetLibraryInfo.h>
#include <llvm/Config/llvm-config.h>
#include <llvm/Target/TargetMachine.h>
#include <llvm/TargetParser/Triple.h>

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

// #2343: whether LLVM knows this name as a function of the C library. LLVM's
// own table answers, so no list of names is kept here.
extern "C" CAMLprim value takibi_llvm_is_c_library_name(value triple,
                                                        value name) {
  llvm::TargetLibraryInfoImpl info{llvm::Triple(String_val(triple))};
  llvm::LibFunc known;
  return Val_bool(info.getLibFunc(
      llvm::StringRef(String_val(name), caml_string_length(name)), known));
}
