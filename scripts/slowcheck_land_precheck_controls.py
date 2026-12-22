#!/usr/bin/env python3
"""Run the real publication shell with deterministic local command providers.

No Git repository, network, board, suite lease or actual build is touched.
The trace verifies which make/git operations the shell really requests.
"""
from control_patch import replace_once
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass

# GitHub issue #1389: run inside a land, these come from the outer land.sh;
# a case that wants one sets it on that one call.
os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)

PROVIDER = r'''#!/bin/sh
command=${0##*/}
trace="$TAKIBI_LAND_CONTROL_ROOT/trace.tsv"
printf '%s' "$command" >> "$trace"
for argument in "$@"; do printf '\t%s' "$argument" >> "$trace"; done
printf '\n' >> "$trace"
case "$command" in
    make)
        if [ "$1" = langcheck ] && [ -n "$TAKIBI_LAND_CONTROL_MODEL" ]; then
            exec "$TAKIBI_LAND_CONTROL_PYTHON" "$TAKIBI_LAND_CONTROL_MODEL" "$TAKIBI_LAND_CONTROL_ROOT/stale-readme.md"
        fi
        if [ "$1" = "$TAKIBI_LAND_CONTROL_FAIL" ]; then
            printf 'fixture diagnostic: %s\n' "$1"
            if [ "$1" = allcheck ]; then
                # A failing lane's capture, as a runner leaves it (#875).
                mkdir -p "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane"
                printf 'failing uart\n' > "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane/uart.log"
                printf 'image\n' > "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane/ext2.img"
                # A runner's own failure archive (#1956), named as
                # scripts/archive_kernel_failure.sh names it (#1997).
                mkdir -p "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane-failures/20261220T000000Z"
                printf 'reason: fixture\n' > "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane-failures/20261220T000000Z/MANIFEST"
                printf 'archived full capture to: %s\n' "$TAKIBI_LAND_CONTROL_ROOT/_build/kernel-fixture-lane-failures/20261220T000000Z"
            fi
            exit 7
        fi
        if [ -n "$TAKIBI_LAND_CONTROL_PROBE" ]; then
            # GitHub issue #2006: what a worker, and a second land, that
            # arrive while this target runs would be told.
            env -u TAKIBI_LAND_ALLCHECK TAKIBI_LAND_WAIT_TIMEOUT=0 bash -c '
                . "$TAKIBI_LAND_CONTROL_ROOT/scripts/vcpu_lease.sh"
                worker=waits; second=refused
                resource_lease_land_wait QEMU load 2>/dev/null && worker=starts
                (resource_lease_land_hold second) 2>/dev/null && second=admitted
                printf "%s worker %s, second land %s\n" "$1" "$worker" "$second"' probe "$1" \
                >> "$TAKIBI_LAND_CONTROL_ROOT/probes"
        fi
        printf 'fixture pass: %s\n' "$1"
        ;;
    python3)
        if [ "$*" = 'scripts/check_trust_ledger.py --require-attributed-falls' ] &&
                [ "$TAKIBI_LAND_CONTROL_FAIL" = trust-ledger ]; then
            printf 'fixture diagnostic: unattributed trust fall\n'
            exit 1
        fi
        case "$*" in *scripts/riscv_tier.py\ --lanes\ full)
            # GitHub issue #1687: the lock route's lanes, one FPGA lane among
            # them that the route must drop.
            printf 'riscv32-bare-qemu\nhardware-linux-sim\nriscv32-bare-soc\nfpga-i9-kernel-smoke\n'
            exit 0 ;;
        esac
        case "$*" in scripts/lane_delta.py*)
            case "$TAKIBI_LAND_CONTROL_FAIL" in
                lane-delta) printf 'FAIL lane-delta: fixture projection over the budget\n'; exit 1 ;;
                lane-delta-error) printf 'FAIL lane-delta: fixture read error\n'; exit 2 ;;
            esac
            printf 'lane-delta: fixture projection within the budget\n'
            ;;
        esac
        exit 0
        ;;
    git)
        case "$*" in
            'rev-parse --show-toplevel') printf '%s\n' "$TAKIBI_LAND_CONTROL_ROOT" ;;
            'symbolic-ref --quiet --short HEAD') printf 'main\n' ;;
            'rev-parse HEAD') printf '1111111111111111111111111111111111111111\n' ;;
            'rev-parse origin/main')
                if [ -n "$TAKIBI_LAND_CONTROL_EQUAL" ]; then
                    printf '1111111111111111111111111111111111111111\n'
                else
                    printf '2222222222222222222222222222222222222222\n'
                fi
                ;;
            'status --porcelain --untracked-files=no') : ;;
            'ls-files --others --exclude-standard') printf '%b' "$TAKIBI_LAND_CONTROL_UNTRACKED" ;;
            'log -1 --format=%an'|'log -1 --format=%ae') printf 'Fixture\n' ;;
            "diff --no-renames --name-only origin/main 1111111111111111111111111111111111111111")
                printf '%b' "$TAKIBI_LAND_CONTROL_DIFF" ;;
            pull*|fetch*|push*|merge-base*) : ;;
            *) printf 'unexpected git command: %s\n' "$*" >&2; exit 42 ;;
        esac
        ;;
    *) printf 'unexpected provider: %s\n' "$command" >&2; exit 42 ;;
esac
'''


LAND_PATH_RE = re.compile(r'scripts/[A-Za-z0-9_.-]+')


SOURCED_SIBLING_RE = re.compile(r'dirname "\$\{BASH_SOURCE\[0\]\}"\)/([A-Za-z0-9_.-]+)')


def code_paths(text):
    """scripts/ paths a shell text names outside comments, plus siblings it
    sources as `. "$(dirname "${BASH_SOURCE[0]}")/x.sh"`."""
    names = set()
    for line in text.splitlines():
        if line.lstrip().startswith('#'):
            continue
        names.update(LAND_PATH_RE.findall(line))
        names.update('scripts/' + n for n in SOURCED_SIBLING_RE.findall(line))
    return names


def land_script_files(source):
    """GitHub issue #1384: every scripts/ file land.sh needs, derived from
    the script and, transitively, from each shell file it pulls in (#1145's
    vcpu_lease.sh sources resource_lease.sh), so a file it starts to read is
    in the fixture without a hand-kept list. Python entries are stubbed by
    the provider; copying them is harmless."""
    repo = Path(__file__).resolve().parents[1]
    names = code_paths(source)
    names.discard('scripts/land.sh')
    todo = sorted(n for n in names if n.endswith('.sh'))
    while todo:
        name = todo.pop()
        if not (repo / name).is_file():
            continue
        for found in code_paths((repo / name).read_text()):
            if found not in names and found != 'scripts/land.sh':
                names.add(found)
                if found.endswith('.sh'):
                    todo.append(found)
    missing = sorted(n for n in names if not (repo / n).is_file())
    assert not missing, f'land.sh names files that do not exist: {missing}'
    assert 'scripts/land_light_paths' in names, sorted(names)
    return sorted(names)


def run_case_outer(source, fail='', equal=False, real_model=False, diff='compiler/main.ml\n', route=None,
                   untracked='', runs=1, logs_out=None, probes_out=None):
    with tempfile.TemporaryDirectory(prefix='takibi-land-precheck-') as tmp:
        root = Path(tmp)
        (root / 'scripts').mkdir()
        (root / 'scripts/land.sh').write_text(source)
        repo = Path(__file__).resolve().parents[1]
        for name in land_script_files(source):
            (root / name).write_bytes((repo / name).read_bytes())
        if route is not None:
            (root / 'scripts/land_route.sh').write_text(route)
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        for name in ('git', 'make', 'python3'):
            script = bin_dir / name
            script.write_text(PROVIDER)
            script.chmod(0o755)
        model_runner = ''
        if real_model:
            # A real langcheck member with a stale input. It was the model
            # map until GitHub issue #987 moved that check to the kernel
            # build, where it reads the compiler's call-graph tables.
            repo = Path(__file__).resolve().parents[1]
            table = (repo / 'docs/KNOWN_INTERMITTENTS.md').read_text()
            (root / 'stale-readme.md').write_text(table + '| zz-stale-row |\n')
            runner = root / 'real-model-check.py'
            runner.write_text('import sys, pathlib\n'
                              'sys.dont_write_bytecode = True\n'
                              'sys.path.insert(0, ' + repr(str(repo / 'scripts')) + ')\n'
                              'import check_known_intermittents as check\n'
                              'check.TABLE = pathlib.Path(sys.argv[1])\n'
                              'raise SystemExit(check.main())\n')
            model_runner = str(runner)
        env = dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ['PATH'],
                   TAKIBI_LAND_CONTROL_ROOT=str(root), TAKIBI_LAND_CONTROL_FAIL=fail,
                   TAKIBI_LAND_CONTROL_EQUAL='1' if equal else '',
                   TAKIBI_LAND_CONTROL_DIFF=diff, TAKIBI_LAND_CONTROL_UNTRACKED=untracked,
                   TAKIBI_SESSION_REGISTRY=str(root / 'registry'),
                   TAKIBI_LAND_CONTROL_PROBE='' if probes_out is None else '1',
                   TAKIBI_LAND_CONTROL_MODEL=model_runner, TAKIBI_LAND_CONTROL_PYTHON=sys.executable)
        # GitHub issue #1857: runs > 1 re-lands the same commit in the same
        # checkout; every attempt's log is handed back through logs_out.
        for _ in range(runs):
            result = subprocess.run(['bash', str(root / 'scripts/land.sh')],
                                    env=env, capture_output=True, text=True)
        trace = [line.split('\t') for line in (root / 'trace.tsv').read_text().splitlines()]
        attempts = sorted((root / '.git/takibi-land').glob('allcheck-' + '1' * 40 + '-*.log'),
                          key=lambda path: int(path.stem.rsplit('-', 1)[1]))
        if probes_out is not None:
            probes_out.extend((root / 'probes').read_text().splitlines())
        if logs_out is not None:
            logs_out.extend((path.name, path.read_text()) for path in attempts)
        log = attempts[-1] if attempts else root / 'missing.log'
        # GitHub issue #1865: captures are kept per attempt, <sha>-<n>/.
        land_dir = root / '.git/takibi-land'
        kept = sorted(str(path.relative_to(land_dir)) for kept_dir in land_dir.glob('1' * 40 + '*')
                      if kept_dir.is_dir() for path in kept_dir.rglob('*') if path.is_file())
        return (result.returncode, result.stdout + result.stderr, trace,
                log.read_text() if log.exists() else '', kept)


def verify(source, route=None):
    def run_case(*args, **kwargs):
        return run_case_outer(*args, route=route, **kwargs)

    lanes = ('langcheck',)
    cases = 0
    for position, lane in enumerate(lanes):
        status, output, trace, log, kept = run_case(source, fail=lane)
        assert status == 1, (lane, status, output)
        assert 'land: FAIL precheck ' + lane in output, (lane, output)
        assert 'fixture diagnostic: ' + lane in log, (lane, log)
        assert [call[1] for call in trace if call[0] == 'make'] == list(lanes[:position + 1]), trace
        assert not any(call[:2] == ['git', 'push'] for call in trace), trace
        cases += 1
    status, output, trace, log, kept = run_case(source)
    assert status == 0, output
    assert [call[1] for call in trace if call[0] == 'make'] == [*lanes, 'clean', 'allcheck'], trace
    assert ['git', 'push', 'origin', '1' * 40 + ':refs/heads/main'] in trace, trace
    # The rebase goes through the checkpoint-conflict resolver (#832), before
    # the space gate, which therefore checks the re-recorded review.
    rebase = ['python3', 'scripts/checkpoint_rebase.py', '--onto', 'origin/main']
    assert rebase in trace and not any(call[:2] == ['git', 'pull'] for call in trace), trace
    assert trace.index(rebase) < next(i for i, call in enumerate(trace)
                                      if call[:2] == ['python3', 'scripts/space_checkpoint.py']), trace
    assert all('fixture pass: ' + lane in log for lane in (*lanes, 'clean', 'allcheck')), log
    cases += 1
    # GitHub issue #1569 (D17 (A)): the lane CPU estimate runs on the
    # tested commit before the first precheck, and an over-budget projection
    # or an estimate error is a warning in the log; the land still pushes.
    delta = ['python3', 'scripts/lane_delta.py', '--base', 'origin/main', '--head', '1' * 40]
    assert delta in trace and trace.index(delta) < trace.index(["make", "langcheck"]), trace
    assert 'fixture projection within the budget' in log and 'WARNING' not in output, output
    cases += 1
    for fail, warning in (('lane-delta', 'over the budget; the land continues'),
                          ('lane-delta-error', 'could not estimate (exit 2); the land continues')):
        status, output, trace, log, kept = run_case(source, fail=fail)
        assert status == 0, (fail, output)
        assert warning in output and warning in log, (fail, output)
        assert [call[1] for call in trace if call[0] == 'make'] == [*lanes, 'clean', 'allcheck'], trace
        assert ['git', 'push', 'origin', '1' * 40 + ':refs/heads/main'] in trace, trace
        cases += 1
    # GitHub issue #1857: a re-land of the same commit keeps the earlier
    # attempt's log (a red run's diagnostic survives the rerun), and each
    # log carries its own phase timestamps in run order.
    logs = []
    status, output, trace, log, kept = run_case(source, fail='allcheck', runs=2, logs_out=logs)
    sha = '1' * 40
    assert [name for name, _ in logs] == [f'allcheck-{sha}-1.log', f'allcheck-{sha}-2.log'], logs
    # GitHub issue #1865: each attempt's captures in their own directory.
    assert kept == [f'{sha}-{n}/{path}' for n in (1, 2) for path in (
        'kernel-fixture-lane-failures/20261220T000000Z/MANIFEST', 'kernel-fixture-lane/uart.log')], kept
    assert f'kept 2 lane capture(s) of the failed check in .git/takibi-land/{sha}-2' in output, output
    for number, (name, text) in enumerate(logs, 1):
        assert f'land: attempt {number} for {sha}' in text, (name, text)
        assert 'fixture diagnostic: allcheck' in text, (name, text)
        phases = re.findall(r'^land: phase (.+?) at \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ \(\+\d+s\)$',
                            text, re.M)
        assert phases == ['start', 'rebased', 'lease-wait', 'lane-delta', 'precheck langcheck',
                          'clean', 'allcheck', 'exit 1'], (name, phases)
    status, output, trace, log, kept = run_case(source)
    phases = re.findall(r'^land: phase (.+?) at ', log, re.M)
    assert phases[-3:] == ['budget', 'push', 'exit 0'], phases
    cases += 1
    # GitHub issue #1771: an untracked, not-ignored file is refused by name
    # before any gate, rebase or push; ignored outputs are never listed.
    status, output, trace, log, kept = run_case(source, untracked='new.src\n')
    assert status == 2 and 'land: untracked file: new.src' in output, output
    assert not any(call[0] == 'make' for call in trace), trace
    assert not any(call[:2] in (['git', 'push'], ['python3', 'scripts/checkpoint_rebase.py'])
                   for call in trace), trace
    cases += 1
    status, output, trace, log, kept = run_case(source, fail='clean')
    assert status == 1 and 'land: FAIL clean' in output, output
    assert [call[1] for call in trace if call[0] == 'make'] == [*lanes, 'clean'], trace
    assert not any(call[:2] == ['git', 'push'] for call in trace), trace
    cases += 1
    status, output, trace, log, kept = run_case(source, fail='allcheck')
    assert status == 1 and 'land: FAIL allcheck' in output, output
    assert not any(call[:2] == ['git', 'push'] for call in trace), trace
    # GitHub issue #875: the failed run's lane captures survive a rerun,
    # under the tested commit, without the disk image.
    assert kept == ['1' * 40 + '-1/kernel-fixture-lane-failures/20261220T000000Z/MANIFEST',
                    '1' * 40 + '-1/kernel-fixture-lane/uart.log'], kept
    assert 'land: kept 2 lane capture(s)' in output, output
    # GitHub issue #1956: the log a reader opens names where they went.
    assert 'land: kept 2 lane capture(s) of the failed check in .git/takibi-land/' + '1' * 40 + '-1' in log, log
    # GitHub issue #1997: with the path the runner printed, which is gone.
    printed = re.search(r'^archived full capture to: (.+)$', log, re.M).group(1)
    assert ('land: failure archive .git/takibi-land/' + '1' * 40
            + f'-1/kernel-fixture-lane-failures/20261220T000000Z (was {printed}): reason: fixture') in log, log
    cases += 1
    status, output, trace, log, kept = run_case(source, equal=True)
    assert status == 0 and 'nothing to push' in output, output
    assert not any(call[0] == 'make' for call in trace), trace
    cases += 1
    # A real maintained check, with an actually stale review stamp, must be
    # reported as the first quick lane failure before any long operation.
    status, output, trace, log, kept = run_case(source, real_model=True)
    assert status == 1 and 'land: FAIL precheck langcheck' in output, output
    assert 'FAIL known-intermittents' in log and 'zz-stale-row' in log, log
    assert [call[1] for call in trace if call[0] == 'make'] == ['langcheck'], trace
    assert not any(call[:2] == ['git', 'push'] for call in trace), trace
    cases += 1
    strict_gate = ['python3', 'scripts/check_trust_ledger.py', '--require-attributed-falls']
    for diff in ('compiler/main.ml\n', 'DECISIONS.md\n'):
        status, output, trace, log, kept = run_case(source, diff=diff, fail='trust-ledger')
        assert status == 1 and trace.count(strict_gate) == 1, (status, output, trace)
        assert 'fixture diagnostic: unattributed trust fall' in output, output
        assert 'land: current trust ledger required' in output, output
        assert not any(call[0] == 'make' or call[:2] == ['git', 'push'] for call in trace), trace
        cases += 1
    # Light route: only listed paths changed, so langcheck alone gates the
    # push. One unlisted path -- a contract document at the root, or anything
    # under docs/ -- takes the full route.
    status, output, trace, log, kept = run_case(source, diff='DECISIONS.md\n.github/workflows/ci.yml\n')
    assert status == 0, output
    assert [call[1] for call in trace if call[0] == 'make'] == ['langcheck'], trace
    assert trace.count(strict_gate) == 1 and trace.index(strict_gate) < trace.index(['make', 'langcheck']), trace
    assert ['git', 'push', 'origin', '1' * 40 + ':refs/heads/main'] in trace, trace
    cases += 1
    status, output, trace, log, kept = run_case(source, diff='DECISIONS.md\n', fail='langcheck')
    assert status == 1 and 'land: FAIL light langcheck' in output, output
    assert not any(call[:2] == ['git', 'push'] for call in trace), trace
    cases += 1
    for diff in ('DECISIONS.md\nEFFECTS.md\n', 'docs/DECISIONS.md\n', 'README.md.orig\n', ''):
        status, output, trace, log, kept = run_case(source, diff=diff)
        assert status == 0, (diff, output)
        assert [call[1] for call in trace if call[0] == 'make'] == [*lanes, 'clean', 'allcheck'], (diff, trace)
        cases += 1
    # GitHub issue #1687: the lock route. hardware.lock with record paths runs
    # langcheck and the lanes that read the lock, not the FPGA lane, and
    # pushes; a failing lane stops it; a kernel file or script beside the
    # lock, or a record path without it, takes the full route.
    lock_lanes = ['langcheck', 'fb-contract-check', 'riscv32-bare-qemu', 'hardware-linux-sim',
                  'riscv32-bare-soc']
    status, output, trace, log, kept = run_case(source, diff='hardware.lock\ndocs/defects.tsv\ndocs/DEFECTS.md\n')
    assert status == 0, output
    assert [call[1] for call in trace if call[0] == 'make'] == lock_lanes, trace
    assert log.startswith('land: route lock for ' + '1' * 40), log
    assert ['git', 'push', 'origin', '1' * 40 + ':refs/heads/main'] in trace, trace
    cases += 1
    # GitHub issue #2006: workers start beside the simulator, whose verdict no
    # host clock changes, and beside no other lane of the route, the ones
    # after it included; no lane lets a second land in. The full and light
    # routes release nothing.
    for diff, targets in (('hardware.lock\n', lock_lanes), ('DECISIONS.md\n', ['langcheck']),
                          ('compiler/main.ml\n', [*lanes, 'clean', 'allcheck'])):
        probes = []
        status, output, trace, log, kept = run_case(source, diff=diff, probes_out=probes)
        assert status == 0, (diff, output)
        assert probes == [
            f'{lane} worker {"starts" if lane == "hardware-linux-sim" else "waits"}, second land refused'
            for lane in targets], (diff, probes)
        cases += 1
    status, output, trace, log, kept = run_case(source, diff='hardware.lock\n', fail='riscv32-bare-qemu')
    assert status == 1 and 'land: FAIL lock route riscv32-bare-qemu' in output, output
    assert not any(call[:2] == ['git', 'push'] for call in trace), trace
    cases += 1
    for diff in ('hardware.lock\nkernel/new.tkb\n', 'hardware.lock\nscripts/new.sh\n', 'docs/defects.tsv\n'):
        status, output, trace, log, kept = run_case(source, diff=diff)
        assert status == 0, (diff, output)
        assert [call[1] for call in trace if call[0] == 'make'] == [*lanes, 'clean', 'allcheck'], (diff, trace)
        assert log.startswith('land: route full for '), log
        cases += 1
    return cases


def main():
    source = (Path(__file__).resolve().parents[1] / 'scripts/land.sh').read_text()
    cases = CaseCount()
    route = (Path(__file__).resolve().parents[1] / 'scripts/land_route.sh').read_text()
    total = verify(source)
    # The checker must itself notice a reverted quick gate, a swallowed
    # failing make status, or a light-path match that accepts anything. Each
    # mutation preserves the rest of the real shell.
    mutants = [replace_once(source, 'for lane in langcheck;', 'for lane in ;'),
               # GitHub issue #845: the light path's status, named by the
               # make line above it, since replace_once refuses a repeat.
               replace_once(source, 'make langcheck 2>&1 | tee -a "$log"\n    status=${PIPESTATUS[0]}',
                            'make langcheck 2>&1 | tee -a "$log"\n    status=0'),
               # #875: a failed allcheck that forgets its captures.
               replace_once(source, '        keep_failed_captures\n', '\n'),
               # #1569: an estimate that stops the land, or that is dropped.
               replace_once(source, 'is over the budget; the land continues" | tee -a "$log"\n',
                            'is over the budget; the land continues" | tee -a "$log"\n        exit 1\n'),
               replace_once(source, 'python3 scripts/lane_delta.py --base origin/main --head "$tested"',
                            'true'),
               # #1857: a re-land that truncates the earlier attempt's log,
               # and a phase stamp dropped.
               replace_once(source, 'while [ -e "$log_dir/allcheck-$tested-$attempt.log" ]; do',
                            'while false; do'),
               replace_once(source, '    land_phase allcheck\n', '\n'),
               # #1865: a re-land's captures merged into one <sha>/ directory.
               replace_once(source, 'local dest="$log_dir/$tested-$attempt"', 'local dest="$log_dir/$tested"'),
               # #1956: the kept-captures path told to stderr only.
               replace_once(source, 'of the failed check in $dest" | tee -a "$log" >&2',
                            'of the failed check in $dest" >&2'),
               # #1997: a kept archive that does not name the runner's path.
               replace_once(source, ' (was $PWD/_build/${capture_dir#"$dest"/})', ''),
               # #2006: the quiet not taken back after the simulator.
               replace_once(source, 'if ! resource_lease_land_quiet_keep >> "$log"; then', 'if false; then'),
               # #1771: the untracked-file refusal dropped.
               replace_once(source, 'untracked=$(git ls-files --others --exclude-standard)',
                            'untracked=')]
    # The path match moved to scripts/land_route.sh (#1687): a match that
    # accepts anything, and a lock route that keeps no lane of the tier.
    route_mutants = [replace_once(route, '*) [ "$path" = "$entry" ] && return 0 ;;', '*) return 0 ;;'),
                     replace_once(route, "printf '%s\\n' \"$lanes\" | grep -v '^fpga-'", ':'),
                     # #2006: a simulator that keeps workers waiting, and a
                     # wall-clock-bounded lane that lets them in.
                     replace_once(route, '        hardware-linux-sim) return 1 ;;\n', ''),
                     replace_once(route, '        hardware-linux-sim) return 1 ;;\n',
                                  '        hardware-linux-sim|riscv32-bare-soc) return 1 ;;\n')]
    for mutant, mutant_route in [(m, None) for m in mutants] + [(source, m) for m in route_mutants]:
        cases.note()
        try:
            verify(mutant, mutant_route)
        except AssertionError:
            continue
        raise AssertionError('broken precheck control was accepted')
    # #1384: the fixture's file list follows the script. A commented path
    # is not copied, a named one is, and a named file that does not exist
    # is refused rather than skipped.
    planted = 'x < scripts/land_light_paths\n# scripts/no_such_file\npython3 scripts/land_figures.py\n'
    assert land_script_files(planted) == ['scripts/land_figures.py', 'scripts/land_light_paths']
    cases.note()
    try:
        land_script_files(planted + 'cat scripts/no_such_file\n')
    except AssertionError:
        cases.note()
    else:
        raise AssertionError('a land.sh naming a missing file was accepted')
    report_pass('land-precheck-controls',
                f'{total} publication traces and {cases.ran} broken-gate refusals; failures name the lane, skip clean/allcheck/push, and green retains the clean aggregate',
                cases=total + cases.ran)


if __name__ == '__main__':
    main()
