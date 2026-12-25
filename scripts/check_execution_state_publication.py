#!/usr/bin/env python3
"""Close the ExecutionState placement writer set and its trace publication.

The owning CPU's four placement fields change only in the small guarded
setters. Each setter publishes before returning, through the same CpuHere.
This is a source-shape check at that trust boundary, not a proof of arbitrary
control flow or a substitute for the kernel trace and PID-zero regression.
"""

from pathlib import Path
import re
import sys

from pass_line import report_pass
from source_scan import code_skeleton, function_header, per_file
from check_lock_rank_wrappers import body_start

SOURCE = Path('kernel/kernel/process.tkb')
SETTERS = {
    'execution_current_set_handle': ('current_handle', 'execution_current_publish'),
    'execution_current_set_live': ('current_live', 'execution_current_publish'),
    'execution_stack_set_handle': ('stack_handle', 'execution_stack_publish'),
    'execution_stack_set_live': ('stack_live', 'execution_stack_publish'),
}
PUBLICATION_FUNCTIONS = {
    'execution_current_publish', 'execution_stack_publish',
    'execution_observed_current_pid', 'execution_observed_stack_pid',
    'kernel_process_cpu_current_pid', 'kernel_process_cpu_stack_pid',
}
FIELDS = '|'.join(field for field, _ in SETTERS.values())
WRITE = re.compile(r'\.\s*(' + FIELDS + r')\s*(?:[-+*/%|&^]|<<|>>)?=(?!=)')
HEADER = function_header()


@per_file
def functions(text):
    code = code_skeleton(text)
    found = []
    for hit in HEADER.finditer(code):
        start = body_start(code, hit.end())
        if start is None:
            continue
        depth, end = 1, start + 1
        while depth and end < len(code):
            depth += {'{': 1, '}': -1}.get(code[end], 0)
            end += 1
        found.append((hit[1], code[hit.start():end]))
    return tuple(found)


def problems(text):
    bodies = dict(functions(text))
    errors = []
    for name, body in bodies.items():
        if re.search(r'\bexecution_observation\s*\.', body) and name not in PUBLICATION_FUNCTIONS:
            errors.append(f'{name}: publication storage is private to its publishers/readers')
        writes = tuple(hit[1] for hit in WRITE.finditer(body))
        expected = (SETTERS[name][0],) if name in SETTERS else ()
        if writes != expected:
            errors.append(f'{name}: placement writes {writes}, expected {expected}')
    for name, (field, publish) in SETTERS.items():
        body = re.sub(r'\s+', '', bodies.get(name, ''))
        tail = f'.{field}='
        at = body.find(tail)
        # These intentionally tiny setters are straight-line: a conditional
        # or early return after their write requires reviewing this boundary.
        wanted = rf'\.{field}=[^;]+;{publish}\(guard,cpu\);\}}$'
        if at < 0 or re.search(wanted, body[at:]) is None:
            errors.append(f'{name}: write must be followed directly by {publish}')
        if 'cpu:CpuHere' not in body or f'execution_state[cpu].{field}=' not in body:
            errors.append(f'{name}: index the typed store directly by its CpuHere')
    for kind in ('current', 'stack'):
        name = f'execution_{kind}_publish'
        body = re.sub(r'\s+', '', bodies.get(name, ''))
        if 'cpu_here_index(cpu)' not in body or 'cpu:CpuHere)' not in body:
            errors.append(f'{name}: derive its index internally from CpuHere')
        # One word, PID plus one, so that no reader sees half of a change: the
        # debugger's stop request comes also inside the run lock (#2562).
        stores = re.findall(r'atomic_word_store_relaxed\(&execution_observation\.(\w+)\[index\],shown\);', body)
        if (stores != [kind] or body.count('execution_observation.') != 1
                or f'if(execution_state[cpu].{kind}_live){{' not in body
                or f'shown=scheduled_process_pid_of_handle(execution_state[cpu].{kind}_handle)+1;' not in body):
            errors.append(f'{name}: publish one word, the PID plus one, or 0 for none')
        load = f'atomic_word_load_relaxed(&execution_observation.{kind}[core])'
        for reader, none in ((f'execution_observed_{kind}_pid', 'PROTOCOL_TRACE_NONE'),
                             (f'kernel_process_cpu_{kind}_pid', '0')):
            text_of = re.sub(r'\s+', '', bodies.get(reader, ''))
            if f'returnexecution_shown_pid({load},{none});' not in text_of:
                errors.append(f'{reader}: read the one word through execution_shown_pid')
    decoder = re.sub(r'\s+', '', bodies.get('execution_shown_pid', ''))
    if not decoder.endswith('{if(word==0){returnnone;}returnword-1;}'):
        errors.append('execution_shown_pid: preserve live PID zero and absent separately')
    return errors


def controls(text):
    # The full source is checked once in main. Run each mutation on the
    # actual functions it exercises without rescanning unrelated bodies.
    control_names = SETTERS.keys() | PUBLICATION_FUNCTIONS | {'execution_shown_pid'}
    text = '\n\n'.join(body for name, body in functions(text) if name in control_names)
    if problems(text):
        raise ValueError('unmodified control functions were refused')
    cases = [
        ('foreign writer', text + '\nfn foreign() { execution_state[index].current_live = false; }'),
        ('alias writer', text + '\nfn foreign() { state.stack_live = false; }'),
        ('foreign publication', text + '\nfn foreign() { atomic_word_store_relaxed(&execution_observation.current[core], 0); }'),
        ('compound writer', text + '\nfn foreign() { state.current_live |= true; }'),
        ('omitted publication', text.replace('execution_current_publish(guard, cpu);', '', 1)),
        ('conditional publication', text.replace('execution_stack_publish(guard, cpu);',
                                               'if (live) { execution_stack_publish(guard, cpu); }', 1)),
        ('independent index', text.replace('let index: {0..<KERNEL_MAX_CORES as usize} = cpu_here_index(cpu);',
                                         'let index: {0..<KERNEL_MAX_CORES as usize} = core;', 1)),
        ('zero sentinel', text.replace('if (word == 0)', 'if (word <= 1)', 1)),
        ('PID zero published as none', text.replace('.stack_handle) + 1;', '.stack_handle);', 1)),
        ('a second word', text.replace('    task_mutex_cpu_owner_publish(index, tag);',
                                       '    atomic_word_store_relaxed(&execution_observation.stack[index], tag);', 1)),
    ]
    for label, planted in cases:
        if planted == text or not problems(planted):
            raise ValueError(f'control not refused: {label}')
    harmless = text + '\nfn equality_only() { if (state.current_live == false) {} }\n'
    if problems(harmless) or problems(text + '\n// state.current_live = false;\n'):
        raise ValueError('equality or comment was treated as a write')
    return len(cases) + 2


def main():
    text = SOURCE.read_text(encoding='ascii')
    errors = problems(text)
    if errors:
        for error in errors:
            print(f'ERROR execution-state-publication: {error}')
        return 1
    count = controls(text)
    report_pass('execution-state-publication',
                f'{len(SETTERS)} placement writers publish through their authority; '
                f'live PID zero is distinct from absence; {count} controls',
                writers=len(SETTERS), controls=count)
    return 0


if __name__ == '__main__':
    sys.exit(main())
