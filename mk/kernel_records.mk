# GitHub issue #1963: a kernel build output without an input record is
# rebuilt. Every recipe that produces an object or ELF under kernel/build
# runs $(record_inputs) (#1949), and a Takibi object also has the compiler's
# <object>.facts/deps.d. An output with neither was built before the record
# existed (or by a recipe that does not write it): make would call it up to
# date while scripts/kernel_elf_freshness.sh refuses every kernel that
# reaches it. Forcing it here makes the rebuild write the record.
# scripts/check_kernel_record_closure_controls.sh includes this file in a
# fabricated build; the includer defines FORCE.
KERNEL_RECORD_DIRS ?= kernel/build/qemu kernel/build/rpi5 kernel/build/user kernel/build/amd64
KERNEL_RECORD_DIRS_PRESENT := $(wildcard $(KERNEL_RECORD_DIRS))
# find with no path would search the current directory.
KERNEL_UNRECORDED_OUTPUTS := $(if $(KERNEL_RECORD_DIRS_PRESENT),$(shell find $(KERNEL_RECORD_DIRS_PRESENT) -type f \( -name '*.o' -o -name '*.elf' \) 2>/dev/null | while read -r f; do [ -e "$$f.inputs" ] || [ -e "$$f.facts/deps.d" ] || printf '%s\n' "$$f"; done))
ifneq ($(strip $(KERNEL_UNRECORDED_OUTPUTS)),)
$(KERNEL_UNRECORDED_OUTPUTS): FORCE
endif
