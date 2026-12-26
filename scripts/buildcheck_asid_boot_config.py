#!/usr/bin/env python3
"""Check the real ASID initializer API and linked debugger-visible defaults.

api <takibi> compiles separate-file positive and authority-bypass controls.
image <elf> <structs.tsv> checks actual symbols, payload layout and 8/255
file-backed defaults and the secondary handoff in each normal/debug image. Neither mode runs
a guest. The exact source/caller admission is a separate build boundary.
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile

from buildcheck_kernel_asm_invariants import (
    LLVM_OBJDUMP, linked_branch_targets, linked_calls, linked_function_body,
    parse_instructions,
)
from check_asid_boot_config import PATH, WORDS, layout_problems
from pass_line import report_pass
from struct_layout_gdb import read_structs

ROOT = Path(__file__).resolve().parent.parent
BOOT_STORAGE = 'address_space_backing_root0'
BOOT_WRITER = 'boot_root_activate'
BOOT_READER = 'kernel_mmu_init_secondary'
BOOT_PUBLISH = 'kernel_boot_publish_secondary_root'
MMU_ACTIVATE = 'kernel_mmu_activate'


def symbol_records(text, names=(*WORDS, BOOT_STORAGE)):
    records = []
    for line in text.splitlines():
        fields = line.split()
        if len(fields) == 8 and fields[0].endswith(':') and fields[-1] in names:
            records.append(dict(name=fields[7], address=int(fields[1], 16),
                                size=int(fields[2]), kind=fields[3],
                                binding=fields[4], visibility=fields[5], section=fields[6]))
    return records


def section_records(text):
    pattern = re.compile(r'^\s*\[\s*(\d+)\]\s+\S+\s+(\S+)\s+'
                         r'([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+([0-9a-fA-F]+)\s+', re.M)
    return {index: (kind, int(address, 16), int(offset, 16), int(size, 16))
            for index, kind, address, offset, size in pattern.findall(text)}


def image_problems(data, symbols, sections, structs):
    found = list(layout_problems(structs))
    if (len(data) < 64 or data[:7] != b'\x7fELF\x02\x01\x01'
            or int.from_bytes(data[18:20], 'little') != 183):
        found.append('expected an AArch64 little-endian ELF64 image')
    addresses = []
    for name, default in zip(WORDS, (8, 255)):
        matches = [s for s in symbols if s['name'] == name]
        if len(matches) != 1:
            found.append(f'{name}: expected exactly one defined eight-byte symbol')
            continue
        symbol = matches[0]
        if (symbol['kind'], symbol['binding'], symbol['visibility'], symbol['size']) != (
                'OBJECT', 'GLOBAL', 'DEFAULT', 8) or symbol['address'] % 8:
            found.append(f'{name}: retain the aligned global eight-byte object symbol')
            continue
        section = sections.get(symbol['section'])
        if section is None or section[0] != 'PROGBITS':
            found.append(f'{name}: initial value must remain file-backed data, not BSS')
            continue
        _, address, offset, size = section
        relative = symbol['address'] - address
        at = offset + relative
        if relative < 0 or relative + 8 > size or at < 0 or at + 8 > len(data):
            found.append(f'{name}: symbol payload is outside its file-backed section')
            continue
        if int.from_bytes(data[at:at + 8], 'little') != default:
            found.append(f'{name}: linked payload must initially contain {default}')
        addresses.append(symbol['address'])
    if len(addresses) == 2 and addresses[0] == addresses[1]:
        found.append('ASID configuration words must remain separate storage')
    return tuple(found)


def handoff_layout_problems(symbols, sections, structs):
    expected = [('l1_physical', '0'), ('asid', '8'), ('.size', '16'), ('.members', '2')]
    if structs.get('SecondaryBootstrapHandoff') != expected:
        return ('secondary handoff must contain two consecutive eight-byte words',)
    outer = dict(structs.get('BootRootStorage', ()))
    if outer.get('secondary') != '0' or int(outer.get('backing', '0')) < 16:
        return ('secondary handoff must start the boot storage, disjoint from runtime backing',)
    matches = [symbol for symbol in symbols if symbol['name'] == BOOT_STORAGE]
    if len(matches) != 1:
        return ('expected one linked boot root storage symbol',)
    symbol = matches[0]
    section = sections.get(symbol['section'])
    if (symbol['kind'] != 'OBJECT' or symbol['address'] % 16 or
            str(symbol['size']) != outer.get('.size') or
            section is None or section[0] != 'NOBITS'):
        return ('boot root storage must be a 16-byte-aligned BSS object of the checked layout',)
    return ()


def handoff_base(pair, storage):
    """Recover the proven aligned address from this linked ADRP/ADD pair."""
    page = re.fullmatch(r'adrp (x\d+), (0x[0-9a-f]+)(?: <[^>]+>)?', pair[0])
    if page is None:
        return None
    base, address = page.groups()
    offset = re.fullmatch(rf'add {base}, {base}, #(0x[0-9a-f]+|[0-9]+)', pair[1])
    if offset is None or int(address, 16) + int(offset[1], 0) != storage:
        return None
    return base


def linked_word(data, sections, address):
    """The file-backed eight bytes at a linked address, or None."""
    for kind, start, offset, size in sections.values():
        if kind == 'PROGBITS' and start and start <= address <= start + size - 8:
            at = offset + address - start
            return int.from_bytes(data[at:at + 8], 'little')
    return None


def handoff_order_holds(before, between, storage, word_at):
    """Follow registers from the entry to the publication and to activation.

    The two words must be stored at the record's address, the publication must
    get that address, and activation the same two values, which only
    callee-saved registers carry over the first call. An instruction other
    than the stack saves of the prologue, ADRP, ADD of an immediate, a load of
    the record's address from the GOT, a register move and the pair store refuses.
    """
    registers = {}
    memory = {}

    def value(name):
        return registers.get(name, f'initial {name}')

    def step(text):
        if (re.fullmatch(r'st[pr] (x\d+, )+\[sp(, #-?0x[0-9a-f]+)?\]!?', text)
                or text == 'mov x29, sp'):
            return True
        page = re.fullmatch(r'adrp (x\d+), (0x[0-9a-f]+)(?: <[^>]+>)?', text)
        add = re.fullmatch(r'add (x\d+), (x\d+), #(0x[0-9a-f]+|[0-9]+)', text)
        load = re.fullmatch(r'ldr (x\d+), \[(x\d+)(?:, #(0x[0-9a-f]+|[0-9]+))?\]', text)
        move = re.fullmatch(r'mov (x\d+), (x\d+)', text)
        store = re.fullmatch(r'stp (x\d+), (x\d+), \[(x\d+)\]', text)
        if page:
            registers[page[1]] = int(page[2], 16)
        elif add and isinstance(value(add[2]), int):
            registers[add[1]] = value(add[2]) + int(add[3], 0)
        elif (load and isinstance(value(load[2]), int)
              and word_at(value(load[2]) + int(load[3] or '0', 0)) == storage):
            registers[load[1]] = storage
        elif move:
            registers[move[1]] = value(move[2])
        elif store and isinstance(value(store[3]), int):
            memory[value(store[3])] = (value(store[1]), value(store[2]))
        else:
            return False
        return True

    if not all(step(text) for text in before):
        return False
    words = memory.get(storage)
    if (len(memory) != 1 or words is None or len(set(words)) != 2
            or any(isinstance(word, int) for word in words) or value('x0') != storage):
        return False
    for number in range(31):
        if not 19 <= number <= 28:
            registers[f'x{number}'] = f'lost x{number}'
    return (all(step(text) for text in between) and len(memory) == 1
            and memory[storage] == words and (value('x0'), value('x1')) == words)


def handoff_instruction_problems(instructions, storage, word_at=lambda address: None):
    """Check the current straight-line MMU-off handoff in linked instructions."""
    if storage % 16:
        return ('secondary handoff access requires a 16-byte-aligned linked base',)

    def calls(body, name):
        positions = {pc: i for i, pc in enumerate(body)}
        return [positions[pc] for pc in linked_calls(body, name)]

    def straight_line(body, start, end):
        pcs = list(body)
        first, last = pcs[start], pcs[end]
        if pcs[start:end + 1] != list(range(first, last + 1, 4)):
            return False
        try:
            return not any(first < target <= last for text in body.values()
                           for target in linked_branch_targets(text))
        except ValueError:
            return False

    producer = linked_function_body(instructions, BOOT_WRITER)
    publish = calls(producer, BOOT_PUBLISH)
    activate = calls(producer, MMU_ACTIVATE)
    producer_problem = ('primary must store both aligned 64-bit handoff words before '
                        'publishing and activating the same values')
    if len(publish) != 1 or len(activate) != 1 or activate[0] <= publish[0]:
        return (producer_problem,)
    body = list(producer.values())
    if (not straight_line(producer, 0, activate[0])
            or not handoff_order_holds(body[:publish[0]],
                                       body[publish[0] + 1:activate[0]], storage,
                                       word_at)):
        return (producer_problem,)

    reader = linked_function_body(instructions, BOOT_READER)
    reader_problem = ('secondary must load both aligned 64-bit handoff words from '
                      'the same linked base directly into the activation arguments')
    calls_reader = calls(reader, MMU_ACTIVATE)
    if len(calls_reader) != 1 or calls_reader[0] < 3:
        return (reader_problem,)
    end = calls_reader[0]
    start = end - 3
    window = list(reader.values())[start:end]
    base = handoff_base(window[:2], storage)
    if (base is None or window[2] != f'ldp x0, x1, [{base}]'
            or not straight_line(reader, start, end)):
        return (reader_problem,)
    return ()


def image(elf, facts):
    structs = read_structs(facts)
    symbols = symbol_records(subprocess.check_output(
        ['llvm-readelf-20', '--symbols', '--wide', str(elf)], text=True))
    sections = section_records(subprocess.check_output(
        ['llvm-readelf-20', '--sections', '--wide', str(elf)], text=True))
    found = (image_problems(elf.read_bytes(), symbols, sections, structs) +
             handoff_layout_problems(symbols, sections, structs))
    if not found:
        storage = next(symbol['address'] for symbol in symbols if symbol['name'] == BOOT_STORAGE)
        disassembly = subprocess.check_output(
            [LLVM_OBJDUMP, '-d', f'--disassemble-symbols={BOOT_WRITER},{BOOT_READER}', str(elf)],
            text=True)
        data = elf.read_bytes()
        found = handoff_instruction_problems(
            parse_instructions(disassembly.splitlines()), storage,
            lambda address: linked_word(data, sections, address))
    if found:
        raise ValueError('; '.join(found))
    report_pass('asid-boot-config image',
                'ASID defaults, aligned secondary handoff stores before activation, and matching loads verified',
                words=len(symbols))


POSITIVE = '''
fn hardware_width() -> usize {
    let field: usize = (mrs_id_aa64mmfr0_el1() >> 4) & 0xF;
    if (field == 2) { return 16; }
    return 8;
}
fn plain_consumer() -> usize { return asid_highest_value(); }
fn main() !{mmu_off, unsafe} {
    let before: usize = asid_width_bits();
    let before_limit: usize = asid_highest_value();
    asid_boot_config_initialize(hardware_width());
    let after: usize = asid_width_bits();
    let after_limit: usize = asid_highest_value();
}
'''
# From another file: neither a word, its value, its mint nor its set is reached.
NEGATIVE = (
    ('private-global', 'fn main() { asid_bits.value = 16; }', 'is a private global'),
    ('private-field', 'fn main() { let mut cell: BootDefaultWord; cell.value = 16; }',
     "field 'BootDefaultWord.value' is private"),
    ('whole-copy', 'fn main() { let mut cell: BootDefaultWord; let mut copy: BootDefaultWord = cell; }',
     'cannot be copied by value'),
    ('whole-replace', 'fn main() { let mut cell: BootDefaultWord; let mut other: BootDefaultWord; cell = other; }',
     'cannot be assigned as a whole'),
    ('forged-view', 'let mut own: BootDefaultWord; fn main() { let writer = view BootDefaultWriter[&own]; }',
     "cannot mint private view 'BootDefaultWriter'"),
    ('private-mint', 'let mut own: BootDefaultWord; fn main() !{mmu_off, unsafe} '
     '{ let writer = boot_default_writer_mint(&own); }',
     "private function"),
)
# Appended to a copy of the library: what the types refuse beside the words.
# The copy keeps the library's path below the temporary directory, because the
# compiler takes BootDefaultWord as a protection only from that file (#2138).
INSIDE = (
    ('reused-writer', 'fn main() !{mmu_off, unsafe} { let writer = boot_default_writer_mint(&asid_bits); '
     'boot_default_set(&asid_bits, writer, 16); boot_default_set(&asid_bits, writer, 8); }',
     "linear value 'writer' was already consumed"),
    ('other-word', 'fn main() !{mmu_off, unsafe} { let writer = boot_default_writer_mint(&asid_bits); '
     'boot_default_set(&asid_last, writer, 16); }',
     'asid_last'),
    ('unused-writer', 'fn main() !{mmu_off, unsafe} { let writer = boot_default_writer_mint(&asid_bits); }',
     'never consumed'),
    ('no-writer', 'fn main() !{mmu_off, unsafe} { boot_default_set(&asid_bits, 16); }',
     'boot_default_set'),
    ('global-writer', 'let mut escaped: BootDefaultWriter[&asid_bits]; fn main() {}',
     'cannot hold an erased view'),
)


def api(compiler):
    accepted, rejected = 0, 0
    with tempfile.TemporaryDirectory(prefix='takibi-asid-api-') as temporary:
        work = Path(temporary)
        library = (ROOT / PATH).read_text(encoding='ascii')
        consumer = f'use "{ROOT / PATH}";\n'
        for prefix, name, body, diagnostic in (
                (consumer, 'valid', POSITIVE, ''),
                *((consumer, *case) for case in NEGATIVE),
                (library, 'valid-copy', 'fn main() {}', ''),
                *((library, *case) for case in INSIDE)):
            source = work / (name + '.tkb')
            if prefix is library:
                source = work / name / PATH
                source.parent.mkdir(parents=True)
            source.write_text(prefix + body + '\n', encoding='ascii')
            result = subprocess.run(
                [str(compiler.resolve()), str(source), '--target', 'aarch64-none-elf',
                 '--cpu', 'cortex-a53', '--internal-allow-unused', '-o', str(work / (name + '.o'))],
                capture_output=True, text=True, timeout=30)
            output = result.stdout + result.stderr
            if not diagnostic:
                if result.returncode != 0:
                    raise ValueError(f'{name}: valid real API rejected: {output}')
                accepted += 1
            else:
                if result.returncode == 0:
                    raise ValueError(f'{name}: invalid real API accepted')
                if diagnostic not in output:
                    raise ValueError(f'{name}: expected {diagnostic!r}, received {output}')
                rejected += 1
    report_pass('asid-boot-config API',
                'real MMU-off initialization/plain reads compile; consumer mutation and forged/reused/escaping authority fail',
                accepted=accepted, rejected=rejected)


def main(argv):
    try:
        if len(argv) == 3 and argv[1] == 'api':
            api(Path(argv[2]))
        elif len(argv) == 4 and argv[1] == 'image':
            image(Path(argv[2]), Path(argv[3]))
        else:
            raise ValueError('usage: buildcheck_asid_boot_config.py api <takibi> | image <elf> <structs.tsv>')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print('FAIL asid-boot-config: ' + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main(sys.argv))
