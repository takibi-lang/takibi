#!/usr/bin/env python3
"""Refuse weakened ASID source, layout and linked-default premises."""

from buildcheck_asid_boot_config import (
    BOOT_READER, BOOT_WRITER, handoff_instruction_problems, image_problems,
    section_records, symbol_records,
)
from check_asid_boot_config import ASID, BOOT, ENTRIES, PATH, evidence_counts, layout_problems, read_sources, source_problems
from control_patch import replace_in_function, replace_once
from pass_line import CaseCount, report_pass

CASES = CaseCount()


def expect(ok, label):
    CASES.note()
    assert ok, label


def handoff_instruction_controls():
    storage = 0x8160
    writer = [
        'adrp x26, 0x8000 <preceding_symbol+0x40>',
        'add x26, x26, #0x160',
        'ldr x24, [sp, #0x10]',
        'mov x0, x26',
        'stp x24, x25, [x26]',
        'bl 0x2000 <kernel_boot_publish_secondary_root>',
        'mov x0, x24',
        'mov x1, x25',
        'bl 0x4000 <kernel_mmu_activate>',
    ]
    reader = [
        'adrp x8, 0x8000',
        'add x8, x8, #0x160',
        'ldp x0, x1, [x8]',
        'bl 0x4000 <kernel_mmu_activate>',
    ]

    def problems(primary=writer, secondary=reader, base=storage):
        instructions = [(pc + 4 * i, text, name)
                        for pc, name, body in ((0x1000, BOOT_WRITER, primary),
                                               (0x3000, BOOT_READER, secondary))
                        for i, text in enumerate(body)]
        return handoff_instruction_problems(instructions, base)

    expect(not problems(), 'linked handoff pair accesses')
    reordered_setup = [*writer[:2], writer[4], writer[3], *writer[5:]]
    expect(not problems(reordered_setup), 'same valid publish argument setup after store')
    expect(problems(writer[:4] + writer[5:]), 'missing producer store')
    expect(problems(writer[:4] + writer[5:] + writer[4:5]), 'store after activation')
    expect(problems(writer[:4] + ['stp w24, w25, [x26]'] + writer[5:]), 'narrow store')
    expect(problems(writer[:4] + ['stp x24, x25, [x26, #8]'] + writer[5:]), 'wrong store offset')
    expect(problems(writer[:6] + ['mov x0, x25', 'mov x1, x24'] + writer[8:]), 'swapped primary inputs')
    caller_saved = [word.replace('x24', 'x12') for word in writer]
    expect(problems(caller_saved), 'published argument in caller-saved register')
    expect(problems(writer + ['b 0x1014 <address_space_initialize_boot_root+0x14>']),
           'branch can bypass handoff stores')
    expect(problems(secondary=reader[:2] + ['ldp w0, w1, [x8]'] + reader[3:]), 'narrow load')
    expect(problems(secondary=reader[:2] + ['ldp x1, x0, [x8]'] + reader[3:]), 'swapped secondary inputs')
    expect(problems(secondary=[reader[0], 'add x8, x8, #0x168', *reader[2:]]), 'wrong reader base')
    expect(problems(base=storage + 8), 'misaligned linked base')


def main():
    handoff_instruction_controls()
    sources = read_sources()
    expect(not source_problems(sources), 'maintained source')
    expect(evidence_counts(sources) == (2, 2), 'report counts actual declarations and mints')
    expect(evidence_counts({}) == (0, 0), 'missing source has no report evidence')
    expect(evidence_counts({PATH: '// private let mut asid_bits: BootDefaultWord; let w = boot_default_writer_mint(&asid_bits);\n'}) == (0, 0),
           'prose has no report evidence')
    changes = [
        (PATH, replace_once(sources[PATH], 'struct no_copy BootDefaultWord', 'struct BootDefaultWord')),
        (PATH, replace_once(sources[PATH], 'private value: usize;', 'value: usize;')),
        (PATH, replace_once(sources[PATH], 'private linear view BootDefaultWriter', 'linear view BootDefaultWriter')),
        (PATH, replace_once(sources[PATH], 'private fn boot_default_writer_mint(', 'fn boot_default_writer_mint(')),
        (PATH, replace_once(sources[PATH], 'private fn boot_default_set(', 'fn boot_default_set(')),
        (PATH, replace_once(sources[PATH], 'writer: sink BootDefaultWriter[id]', 'writer: borrow BootDefaultWriter[id]')),
        (PATH, replace_once(sources[PATH], '= { 8 };', '= { 0 };')),
        (PATH, replace_once(sources[PATH], '= { 255 };', '= { 0 };')),
        (PATH, replace_once(sources[PATH], 'return asid_bits.value;', 'return 16;')),
        (PATH, sources[PATH] + '\nfn overwrite() { asid_bits.value = 16; }\n'),
        (PATH, sources[PATH] + '\nfn mint_again() !{mmu_off, unsafe} { boot_default_set(&asid_bits, boot_default_writer_mint(&asid_bits), 9); }\n'),
        (PATH, sources[PATH] + '\nprivate let alias: *BootDefaultWord = &asid_bits;\n'),
        (ASID, replace_in_function(sources[ASID], 'fn asid_init(',
                                  'asid_boot_config_initialize(mmu_asid_bits());',
                                  'asid_boot_config_initialize(mmu_asid_bits()); asid_boot_config_initialize(8);')),
        (ASID, replace_in_function(sources[ASID], 'fn asid_init(',
                                  'asid_boot_config_initialize(mmu_asid_bits());', '')),
        (BOOT, replace_in_function(sources[BOOT], 'fn kernel_mmu_init(',
                                  'asid_init();', 'asid_init(); asid_init();')),
        (BOOT, replace_in_function(sources[BOOT], 'fn kernel_mmu_init(',
                                  'page_allocator_init();\n    asid_init();',
                                  'asid_init();\n    page_allocator_init();')),
        (BOOT, replace_in_function(sources[BOOT], 'fn kernel_mmu_init(',
                                  'while (true) { cpu_wait_for_interrupt(); }', 'return;')),
        (BOOT, replace_in_function(sources[BOOT], 'fn address_space_initialize_boot_root(',
                                  'PageRunAllocResult::OutOfMemory => {\n            return AddressSpaceAllocateResult::OutOfMemory;',
                                  'PageRunAllocResult::OutOfMemory => {\n            return AddressSpaceAllocateResult::Ok;')),
        (BOOT, replace_in_function(sources[BOOT], 'fn address_space_initialize_boot_root(',
                                  'page_run_owner_transfer(run);', '')),
        (BOOT, replace_in_function(sources[BOOT], 'fn address_space_initialize_boot_root(',
                                  'kernel_mmu_activate(l1_physical, numeric_asid);\n            '
                                  'address_space_backing_root0.backing.l1_physical = l1_physical;',
                                  'address_space_backing_root0.backing.l1_physical = l1_physical;\n            '
                                  'kernel_mmu_activate(l1_physical, numeric_asid);')),
        (BOOT, replace_in_function(sources[BOOT], 'fn address_space_initialize_boot_root(',
                                  'address_space_backing_root0.secondary.asid = numeric_asid;',
                                  'address_space_backing_root0.backing.asid = numeric_asid;')),
        (BOOT, replace_in_function(sources[BOOT], 'fn kernel_mmu_init_secondary(',
                                  'address_space_backing_root0.secondary.l1_physical,',
                                  'address_space_backing_root0.backing.l1_physical,')),
        (BOOT, sources[BOOT] + '\nfn overwrite_handoff() { address_space_backing_root0.secondary.asid = 0; }\n'),
    ]
    for path in ENTRIES:
        changes.extend([
            (path, replace_once(sources[path], 'bl      kernel_mmu_init\n',
                                'bl      kernel_mmu_init\n    bl      kernel_mmu_init\n')),
            (path, replace_once(sources[path], 'bl      kernel_mmu_init\n', '')),
        ])
    for path, source in changes:
        changed = {**sources, path: source}
        expect(bool(source_problems(changed)), 'changed exact source: ' + path)
    expect(not source_problems({**sources, PATH: sources[PATH] + '\n// asid_bits.value = 0;\n'}), 'comments do not change code')
    for path in sources:
        expect(bool(source_problems({k: v for k, v in sources.items() if k != path})), 'missing source: ' + path)
    structs = {'BootDefaultWord': [('value', '0'), ('.size', '8'), ('.members', '1')]}
    expect(not layout_problems(structs), 'compiled layout')
    expect(bool(layout_problems({})), 'missing compiled layout')
    expect(bool(layout_problems({'BootDefaultWord': [('value', '8'), ('.size', '16'), ('.members', '2')]})), 'changed compiled layout')

    data = bytearray(80)
    data[:7] = b'\x7fELF\x02\x01\x01'
    data[18:20] = (183).to_bytes(2, 'little')
    data[64:72] = (8).to_bytes(8, 'little')
    data[72:80] = (255).to_bytes(8, 'little')
    symbol_text = '''
    1: 0000000000001000 8 OBJECT GLOBAL DEFAULT 1 asid_bits
    2: 0000000000001008 8 OBJECT GLOBAL DEFAULT 1 asid_last
'''
    symbols = symbol_records(symbol_text)
    expect(not symbol_records(''), 'missing symbol table has no report evidence')
    sections = section_records('  [ 1] .data PROGBITS 0000000000001000 000040 000010 00 WA 0 0 8\n')
    expect(not image_problems(data, symbols, sections, structs), 'linked byte/layout parser')
    image_cases = [
        (b'', symbols, sections, structs),
        (data, symbols[:1], sections, structs),
        (data, [], sections, structs),
        (data, symbols + symbols[:1], sections, structs),
        (data, [dict(symbols[0], size=16), symbols[1]], sections, structs),
        (data, [dict(symbols[0], kind='FUNC'), symbols[1]], sections, structs),
        (data, [dict(symbols[0], address=0x1001), symbols[1]], sections, structs),
        (data, symbols, {'1': ('NOBITS', 0x1000, 64, 16)}, structs),
        (data, symbols, {}, structs),
        (data, [dict(symbols[0], address=0x2000), symbols[1]], sections, structs),
        (data[:64] + bytes(16), symbols, sections, structs),
        (data, [symbols[0], dict(symbols[1], address=0x1000)], sections, structs),
        (data, symbols, sections, {}),
    ]
    for args in image_cases:
        expect(bool(image_problems(*args)), 'missing or changed linked image premise')
    report_pass('asid-boot-config controls',
                'exact source, mints, layout, linked defaults and linked handoff checks fail closed',
                cases=CASES.ran)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
