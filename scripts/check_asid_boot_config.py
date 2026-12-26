#!/usr/bin/env python3
"""Keep the trusted boundaries of the MMU-off boot closed: the two-word ASID
initializer and root 0's record (#2138).

This is an exact adapter policy using the shared source scanner, not a
general initializer analysis. Existing private/no_copy/linear-view rules
protect consumers. Caller facts and linked image checks supply separate
evidence (scripts/allowed_callers.tsv, enforced by the compiler); the
unsafe mint and assembly boot epoch remain trusted.
"""

from pathlib import Path
import re

from check_process_running_mints import functions
from pass_line import report_pass
from source_scan import code_skeleton, per_file

PATH = 'kernel/mm/asid_boot_config.tkb'
ASID = 'kernel/mm/asid.tkb'
BOOT = 'kernel/mm/address_space.tkb'
ROOT_FILE = 'kernel/mm/boot_root_storage.tkb'
ENTRIES = ('kernel/arch/arm64/boot/entry.S',
           'kernel/arch/arm64/boot/entry_qemu.S')
WORDS = ('asid_bits', 'asid_last')

# The entire small library is closed: extra writers, exports, mints, aliases
# or changed defaults cannot inherit admission from its filename/type name.
API = '''
struct no_copy BootDefaultWord { private value: usize; }
private linear view BootDefaultWriter[cell: addr];
private let mut asid_bits: BootDefaultWord = { 8 };
private let mut asid_last: BootDefaultWord = { 255 };
private fn boot_default_writer_mint(cell: &BootDefaultWord @ id)
        -> BootDefaultWriter[id] !{mmu_off, unsafe} {
    return view BootDefaultWriter[id];
}
private fn boot_default_set(cell: &mut BootDefaultWord @ id,
                            writer: sink BootDefaultWriter[id],
                            value: usize) !{mmu_off} {
    (*cell).value = value;
}
fn asid_boot_config_initialize(bits: usize) !{mmu_off, unsafe} {
    if (bits > 16) { return; }
    let bits_writer = boot_default_writer_mint(&asid_bits);
    let last_writer = boot_default_writer_mint(&asid_last);
    boot_default_set(&asid_bits, bits_writer, bits);
    boot_default_set(&asid_last, last_writer, (1 << bits) - 1);
}
fn asid_width_bits() -> usize { return asid_bits.value; }
fn asid_highest_value() -> usize { return asid_last.value; }
'''
INITIALIZER = '''{
    asid_boot_config_initialize(mmu_asid_bits());
    let mut state: AsidState = unsafe { locked_cell_load_boot(&asid_cell) };
    state.generation = 1;
    state.next = 1;
    unsafe { locked_cell_store_boot(&asid_cell, state); }
}'''
BOOT_BODY = '''{
    unsafe { page_allocator_init(); }
    asid_init();
    match address_space_initialize_boot_root() {
        AddressSpaceAllocateResult::OutOfMemory => {
            while (true) { cpu_wait_for_interrupt(); }
        }
        AddressSpaceAllocateResult::Ok => {}
    }
}'''
BOOT_CONSTRUCTION = '''private fn address_space_initialize_boot_root()
        -> AddressSpaceAllocateResult !{mmu_off, changes_witness_CowMappingLoan, unsafe} {
    match page_alloc_contiguous_boot(MMU_ROOT_PAGE_COUNT, PageOwnerTag::PageTable) {
        PageRunAllocResult::OutOfMemory => {
            return AddressSpaceAllocateResult::OutOfMemory;
        }
        PageRunAllocResult::Allocated(run) => {
            let l1_physical: usize = page_run_physical_address(run);
            let branch_table_physical: usize = mmu_root_branch_table_of(l1_physical);
            let (numeric_asid, generation) = asid_assign_boot();
            mmu_init_kernel_identity_tables();
            mmu_init_root(run);
            unsafe { boot_root_activate(l1_physical, branch_table_physical, numeric_asid, generation); }
            page_run_owner_transfer(run);
            return AddressSpaceAllocateResult::Ok;
        }
    }
}'''

# Root 0's record is reached only inside `unsafe` (#2138), so its file is
# closed: another use, writer or field cannot inherit the reason for that.
ROOT_STORAGE = '''
use "kernel/arch/@/mm/mmu.tkb";
struct no_copy SecondaryBootstrapHandoff {
    private l1_physical: usize;
    private asid: usize;
}
struct BootRootBacking {
    live: bool;
    l1_physical: usize;
    branch_table_physical: usize;
    asid: usize;
    asid_generation: usize;
}
struct no_copy BootRootStorage {
    private secondary: SecondaryBootstrapHandoff;
    private backing: BootRootBacking;
}
private let mut address_space_backing_root0: BootRootStorage align(16);
extern fn kernel_boot_publish_secondary_root(handoff: borrow *SecondaryBootstrapHandoff);
unsafe fn boot_root_activate(l1_physical: usize, branch_table_physical: usize,
                      asid: usize, asid_generation: usize) !{mmu_off, unsafe} {
    unsafe {
        address_space_backing_root0.secondary.l1_physical = l1_physical;
        address_space_backing_root0.secondary.asid = asid;
        kernel_boot_publish_secondary_root(&address_space_backing_root0.secondary);
    }
    unsafe { kernel_mmu_activate(l1_physical, asid); }
    unsafe {
        address_space_backing_root0.backing.l1_physical = l1_physical;
        address_space_backing_root0.backing.branch_table_physical = branch_table_physical;
        address_space_backing_root0.backing.asid = asid;
        address_space_backing_root0.backing.asid_generation = asid_generation;
        address_space_backing_root0.backing.live = true;
    }
}
inline fn boot_root_backing() -> BootRootBacking !{unsafe} {
    return unsafe { address_space_backing_root0.backing };
}
unsafe fn kernel_mmu_init_secondary() !{mmu_off, unsafe} {
    unsafe {
        kernel_mmu_activate(address_space_backing_root0.secondary.l1_physical,
                            address_space_backing_root0.secondary.asid);
    }
}
'''


def compact(source):
    return re.sub(r'\s+', '', code_skeleton(source))


@per_file
def problems(path, source):
    if path == PATH:
        return (() if compact(source) == compact(API) else
                ('ASID library must retain its exact private no_copy words, '
                 '8/255 defaults, one minted writer for each word and plain getters',))
    if path == ROOT_FILE:
        return (() if compact(source) == compact(ROOT_STORAGE) else
                ('the file of root 0 must hold its one private record, its one '
                 'writer in order, the value copy and the secondary entry, and nothing else',))
    if path in ENTRIES:
        code = code_skeleton(source)
        init = list(re.finditer(r'^\s*bl\s+kernel_mmu_init\s*$', code, re.M))
        main = list(re.finditer(r'^\s*bl\s+main\s*$', code, re.M))
        return (() if len(init) == len(main) == 1 and init[0].start() < main[0].start()
                else ('primary assembly entry must initialize the MMU once before main',))
    name, expected, header = (
        ('asid_init', INITIALIZER, 'fnasid_init()!{mmu_off,unsafe}') if path == ASID
        else ('kernel_mmu_init', BOOT_BODY, 'fnkernel_mmu_init()!{mmu_off,unsafe}'))
    bodies = [(h, b) for n, h, b in functions(source) if n == name]
    if len(bodies) != 1:
        return (f'{name}: expected one boot initializer',)
    h, body = bodies[0]
    if compact(h) != header or compact(body) != compact(expected):
        return (f'{name}: retain the exact single initializer and existing MMU-off order',)
    if path == BOOT:
        constructors = [(h, b) for n, h, b in functions(source)
                        if n == 'address_space_initialize_boot_root']
        if (len(constructors) != 1 or
                compact(''.join(constructors[0])) != compact(BOOT_CONSTRUCTION)):
            return ('root 0 must roll back a failed allocation, build its tables and then activate and record itself once',)
    return ()


def read_sources(root=Path('.')):
    return {path: (root / path).read_text(encoding='ascii')
            for path in (PATH, ASID, BOOT, ROOT_FILE, *ENTRIES)}


def source_problems(sources):
    return tuple(f'{path}: {message}'
                 for path in (PATH, ASID, BOOT, ROOT_FILE, *ENTRIES)
                 for message in (problems(path, sources[path]) if path in sources
                                 else ('missing source premise',)))


def layout_problems(structs):
    expected = [('value', '0'), ('.size', '8'), ('.members', '1')]
    return (() if structs.get('BootDefaultWord') == expected else
            ('BootDefaultWord must have one offset-zero eight-byte field',))


def evidence_counts(sources):
    code = code_skeleton(sources.get(PATH, ''))
    words = len(re.findall(r'\bprivate\s+let\s+mut\s+(?:asid_bits|asid_last)\s*:', code))
    mints = len(re.findall(r'=\s*boot_default_writer_mint\s*\(', code))
    return words, mints


def main():
    sources = read_sources()
    found = source_problems(sources)
    for message in found:
        print('FAIL asid-boot-config: ' + message)
    if found:
        return 1
    words, mints = evidence_counts(sources)
    report_pass('asid-boot-config',
                'exact two-word API and single MMU-off initializer retain the boot boundary',
                words=words, mints=mints)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
