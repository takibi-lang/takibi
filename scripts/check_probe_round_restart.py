#!/usr/bin/env python3
"""Refuse invocation-local round batches in re-entered secondary probes.

The idle dispatcher may call an armed probe again after it returns. A local
0..<ROUNDS loop then restarts against the previous invocation's rendezvous
words, as the freelist probe did in CI. Finite phase rounds must instead use
shared completion state. This lexical check catches that observed shape,
not helper-hidden loops, numeric bounds, local while loops or arbitrary
phase-admission protocols; the actual two-core regression remains necessary.
"""

import re
import subprocess
import sys
from pathlib import Path

from function_source import function_body, masked_sources
from pass_line import report_pass
from source_scan import function_header

DRIVER = 'kernel/arch/arm64/kernel/secondary.tkb'
# GitHub issue #1630: the boot probes' entries are the test root's
# kernel_idle_test_probes, which the idle loop calls; both files dispatch.
TEST_DRIVER = 'kernel/init/contention_probes.tkb'
# The call passes nothing or the idle loop's core id (GitHub issue #756).
CALL = re.compile(r'\b(\w+_secondary_run)\s*\(\s*(?:core_id)?\s*\)\s*;')
DEFINITION = function_header(r"\w+_secondary_run", r"\s*\(")
LOCAL_ROUNDS = re.compile(
    r'\bfor\s+\w+\s*:\s*usize\s+in\s+0\s*\.\.<\s*[A-Z][A-Z_0-9]*ROUNDS\s*\{')


def problems(sources):
    errors = []
    calls = sorted(set(CALL.findall(masked_sources(
        sources.get(DRIVER, '') + sources.get(TEST_DRIVER, '')))))
    if not calls:
        errors.append('no secondary probe entries found in the idle dispatcher')
    definitions = {}
    for path, source in sources.items():
        if '_secondary_run' not in source:
            continue
        for match in DEFINITION.finditer(masked_sources(source)):
            definitions.setdefault(match[1], []).append((path, source))
    # GitHub issue #899: every defined probe entry must be among the calls
    # matched, so a call shape CALL does not recognise cannot hide an entry
    # from the round check below.
    for name in sorted(set(definitions) - set(calls)):
        errors.append(f'{name}: defined but no call in {DRIVER} or {TEST_DRIVER} matched; '
                      'widen CALL or remove the dead entry')
    for name in calls:
        candidates = definitions.get(name, [])
        if len(candidates) != 1:
            errors.append(f'{name}: expected one maintained body, found {len(candidates)}')
            continue
        path, source = candidates[0]
        body = function_body(name, source)
        if body is None:
            errors.append(f'{path}: {name}: cannot locate the body')
            continue
        for match in LOCAL_ROUNDS.finditer(masked_sources(body)):
            errors.append(f'{path}: {name}: invocation-local round batch restarts '
                          'on idle-loop re-entry; bound rounds by shared phase completion')
    return calls, errors


def tracked_sources():
    paths = subprocess.check_output(
        ['git', 'ls-files', 'kernel/**/*.tkb'], text=True).splitlines()
    return {path: Path(path).read_text(encoding='ascii') for path in paths}


def main(sources=None):
    calls, errors = problems(tracked_sources() if sources is None else sources)
    if errors:
        for error in errors:
            print(f'ERROR probe-round-restart: {error}')
        return 1
    report_pass('probe-round-restart',
                're-entered secondary probe entries have no invocation-local 0..<ROUNDS batch',
                entries=len(calls))
    return 0


if __name__ == '__main__':
    sys.exit(main())
