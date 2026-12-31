/* QEMU plugin (GitHub issue #2531): ends the run at the first load or store
 * whose address is not a multiple of its size. The takibi-hardware SoC traps
 * there, and QEMU does the access. scripts/qemu_alignment.py compiles this file
 * and gives it to the riscv32 lanes.
 *
 * The declarations of the plugin API are written out here: no package that
 * this repository uses installs qemu-plugin.h, and these calls are the same in
 * version 1 and version 2. QEMU 8.2 takes only version 1, and QEMU 10.2 takes
 * 2 or later (GitHub issue #2910), so api_version picks the one at load time.
 * A QEMU that has dropped version 2 refuses the plugin, and so the run, by
 * itself. */
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

typedef uint64_t plugin_id;
typedef uint32_t meminfo;
struct qemu_plugin_tb;
struct qemu_plugin_insn;
void qemu_plugin_register_vcpu_tb_trans_cb(plugin_id,
                                           void (*)(plugin_id, struct qemu_plugin_tb *));
size_t qemu_plugin_tb_n_insns(const struct qemu_plugin_tb *);
struct qemu_plugin_insn *qemu_plugin_tb_get_insn(const struct qemu_plugin_tb *, size_t);
uint64_t qemu_plugin_insn_vaddr(const struct qemu_plugin_insn *);
void qemu_plugin_register_vcpu_mem_cb(struct qemu_plugin_insn *,
                                      void (*)(unsigned, meminfo, uint64_t, void *),
                                      int no_registers, int reads_and_writes, void *);
unsigned qemu_plugin_mem_size_shift(meminfo);

#define EXPORT __attribute__((visibility("default")))
EXPORT int qemu_plugin_version = 1;

/* Present since version 2 (QEMU 9.0); null in an older QEMU. */
extern void *qemu_plugin_scoreboard_new(size_t) __attribute__((weak));

/* Runs inside dlopen, before QEMU reads qemu_plugin_version. */
__attribute__((constructor)) static void api_version(void)
{
    if (qemu_plugin_scoreboard_new)
        qemu_plugin_version = 2;
}

static void access_done(unsigned cpu, meminfo info, uint64_t address, void *pc)
{
    unsigned bytes = 1u << qemu_plugin_mem_size_shift(info);

    if ((address & (bytes - 1)) == 0)
        return;
    /* scripts/qemu_alignment.py's REFUSED is the start of this line. */
    dprintf(2, "\nmisaligned access: cpu=%u pc=0x%lx address=0x%lx bytes=%u\n",
            cpu, (unsigned long)(uintptr_t)pc, (unsigned long)address, bytes);
    _exit(99);
}

static void translated(plugin_id id, struct qemu_plugin_tb *tb)
{
    size_t count = qemu_plugin_tb_n_insns(tb);

    (void)id;
    for (size_t k = 0; k < count; k++) {
        struct qemu_plugin_insn *insn = qemu_plugin_tb_get_insn(tb, k);

        qemu_plugin_register_vcpu_mem_cb(
            insn, access_done, 0, 3, (void *)(uintptr_t)qemu_plugin_insn_vaddr(insn));
    }
}

EXPORT int qemu_plugin_install(plugin_id id, const void *info, int argc, char **argv)
{
    (void)info, (void)argc, (void)argv;
    qemu_plugin_register_vcpu_tb_trans_cb(id, translated);
    return 0;
}
