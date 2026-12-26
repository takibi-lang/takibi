#!/usr/bin/env python3
"""Keep unproven RegionPool inspection at five named stopped mint sites.

The compiler checks borrowed stop/pool identities and local witness lifetimes.
This source gate checks the finite mint set and completeness of physical
context annotations. It does not prove CPU holding or metadata correctness.
"""
import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only, function_header, kernel_tree, per_file

ROOT = pathlib.Path(__file__).resolve().parents[1]
MINTS = {
    ('kernel/mm/process_image.tkb', 'process_image_inspect_stopped'): 'ProcessImageRecord',
    ('kernel/mm/address_space.tkb', 'address_space_inspect_stopped'): 'AddressSpaceBacking',
    ('kernel/kernel/fd_table.tkb', 'fd_context_inspect_stopped'): 'ProcessFdContext',
    ('kernel/kernel/thread_group.tkb', 'thread_group_inspect_stopped'): 'ThreadGroup',
    ('kernel/kernel/fd_table.tkb', 'fd_block_inspect_stopped'): 'FdBlock',
    ('kernel/kernel/process.tkb', 'process_record_inspect_stopped'): 'ProcessRecord',
}
FUNCTION = function_header(suffix=r"\(")
MINT = re.compile(r'\bregion_pool_inspect_unproven__(\w+)\b')


def functions(source):
    # GitHub issue #818: block comments too, so a header fragment kept only
    # in a comment does not pass for the borrow or the effect it names.
    code = code_only(source)
    starts = list(FUNCTION.finditer(code))
    return {match.group(1): code[match.start():starts[i + 1].start()
            if i + 1 < len(starts) else len(code)]
            for i, match in enumerate(starts)}


@per_file
def file_scan(relative, source):
    """(mint references, ((function, failure or None), ...)) of one file,
    cached by content (#808): a control plants one file in a copied tree, so
    the others are scanned once for the whole control set."""
    references = len(MINT.findall(code_only(source)))
    minted = []
    for name, body in functions(source).items():
        calls = MINT.findall(body)
        if not calls:
            continue
        key = relative, name
        # GitHub issue #567: which functions may call an inspection is the
        # caller set of rows in scripts/allowed_callers.tsv, read from the
        # call-graph table (calls and function values). Here: each reviewed
        # mint calls its own inspection exactly once.
        if key not in MINTS:
            continue
        if calls != [MINTS.get(key)]:
            minted.append((name, f'{relative}:{name}: unreviewed inspection mint {calls}'))
            continue
        header = body.split('{', 1)[0]
        if not header.startswith('private fn ') or \
                'stopped: borrow MachineStopped[&kernel_world_stop]' not in header or \
                'irq_masking_guard' not in body.split('}', 1)[0] or \
                f'&kernel_world_stop' not in body[body.find('return '):]:
            minted.append((name, f'{name}: private mint must borrow the production stop and retain IRQ exclusion'))
            continue
        minted.append((name, None))
    return references, tuple(minted)


def problems(root):
    failures, found, references = [], set(), 0
    for path in kernel_tree(root, '*.tkb'):
        relative = str(path.relative_to(root))
        file_references, minted = file_scan(relative, path.read_text(encoding='ascii'))
        references += file_references
        for name, failure in minted:
            found.add((relative, name))
            if failure is not None:
                failures.append(failure)
    if references != len(found):
        failures.append('inspection references must be one call per declared function, with no global or duplicate use')
    for key in sorted(MINTS.keys() - found):
        failures.append(f'{key[1]}: declared inspection mint is missing')
    occupancy = functions((root / 'kernel/lib/occupancy.tkb').read_text(encoding='ascii'))
    for name in ('world_stop_resume', 'cpu_start_reserve', 'cpu_start_gate_release'):
        effect = re.search(r'!\{([^}]+)\}', occupancy.get(name, ''))
        header = effect.group(1) if effect else ''
        for kind in MINTS.values():
            if f'changes_witness_RegionInspection__{kind}' not in header:
                failures.append(f'{name}: missing invalidation for RegionInspection__{kind}')
    return failures


def main():
    failures = problems(ROOT)
    for failure in failures:
        print('FAIL stopped-pool-inspection: ' + failure, file=sys.stderr)
    if failures:
        return 1
    report_pass('stopped-pool-inspection',
                'five private mints borrow full machine authority; resume and participant changes invalidate every production inspection type',
                references=sum(len(MINT.findall(code_only(path.read_text(encoding='ascii'))))
                               for path in kernel_tree(ROOT, '*.tkb')))
    return 0


if __name__ == '__main__':
    sys.exit(main())
