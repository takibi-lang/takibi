#!/usr/bin/env python3
"""The land queue against a real Git fixture and a local bare remote (#1852).

The real scripts/land.sh, land_queue.py, checkpoint_rebase.py and
defect_rebase.py run in a temporary clone whose origin is a local bare
repository; nothing reaches the network. `make` is a local provider whose
allcheck is red exactly when the tested tree holds a planted culprit file,
and the Python gates land.sh calls (space checkpoint, trust ledger, lane
budget and cache, figures) are stubs that pass. The cases:

- three green queued branches land as one stack under ONE allcheck;
- a planted culprit in the middle of a 3-branch stack: the bisect lands the
  green first branch, names the culprit, and leaves the third queued;
- a red whose only failed lane was killed while queued for vCPUs (#1907)
  stops as ABORTED-infra: nothing bisected, pushed or dropped;
- a plain single-branch land refuses while another entry is queued, runs
  no make, and proceeds with a logged TAKIBI_LAND_SINGLE_REASON;
- a plain land of the only queued branch is allowed and empties the queue;
- two branches that took the same D id: the second is renumbered and its
  own reference follows, the first's is untouched, and its cited commit is
  rewritten to the rebased hash;
- an entry already based on the stack top lands unrewritten, without main's
  rebase helper (#1909);
- a queued branch whose rebase conflicts is dropped as blocked and the
  rest still land;
- a pull request branch (#2449) queued behind another branch, on a main that
  moved since, keeps its author's commits: the approved head is an ancestor
  of what is pushed, the follow-up commit and its D id come along; one that
  no longer merges is blocked; a plain land that would rewrite the author's
  commits is refused before make runs;
- a branch whose red build modifies tracked files it commits (#1885) is
  named and dropped as dirty, the others stay queued, and main ends on
  origin/main with a clean tree; a build that dirties a file no entry
  touches drops nothing.

A mutant land.sh without the guard must fail the refusal case, one without
the pull request check must fail the rewritten case, and a
land_queue.py that does not restore the tree must fail the dirty case.
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

from control_patch import replace_once
from pass_line import report_pass

REPO = Path(__file__).resolve().parents[1]
os.environ.pop('TAKIBI_LAND_ALLCHECK', None)
os.environ.pop('TAKIBI_LANE_TIMING_DIR', None)
os.environ.pop('TAKIBI_AWAIT_TIMING_LANE', None)
os.environ.pop('TAKIBI_RESOURCE_LEASE_HELD', None)
os.environ.pop('TAKIBI_LANE_CACHE_TESTED', None)
os.environ.pop('TAKIBI_LANE_CACHE_DIR', None)
os.environ.pop('TAKIBI_LAND_FULL', None)
os.environ.pop('TAKIBI_LAND_SINGLE_REASON', None)
os.environ.pop('GIT_DIR', None)
os.environ.pop('GIT_WORK_TREE', None)

REAL = ('land.sh', 'land_queue.py', 'checkpoint_rebase.py', 'defect_rebase.py', 'land_route.sh',
        'land_light_paths', 'pull_merge.py', 'land_lock_paths', 'vcpu_lease.sh', 'resource_lease.sh',
        'summarize_lane_timing.py')
STUB_OK = ('find_stale_issue_workarounds.py', 'check_trust_ledger.py', 'lane_delta.py',
           'check_lane_budget.py', 'land_figures.py', 'perf_records.py', 'lane_cache.py')
SPACE_STUB = '''import sys
REVIEW = 'docs/SPACE_CHECKPOINT.json'
def production_source(path): return False
def source_digest(entries): return ''
def tree_entries(rev): return {}
def validate_review(review, digest, entries): return None
if __name__ == '__main__': sys.exit(0)
'''
LEDGER_STUB = '''import pathlib, sys
rows = pathlib.Path('docs/defects.tsv').read_text().splitlines()[1:]
if '--write' in sys.argv:
    pathlib.Path('docs/DEFECTS.md').write_text(''.join(r.split('\\t')[0] + '\\n' for r in rows))
'''
MAKE = '''#!/bin/sh
printf '%s\\t%s\\n' "$*" "$(git rev-parse HEAD)" >> "$TAKIBI_QUEUE_CONTROL_TRACE"
if [ "$1" = allcheck ] && [ -e PLANTED_CULPRIT ]; then
    echo 'fixture: planted culprit is red'; exit 2
fi
if [ "$1" = allcheck ] && [ -e PLANTED_STARVED ]; then
    mkdir -p _build/lane-timing
    printf '{"lane":"q","start":1,"finish":2,"elapsed":1,"status":2}\\n' > _build/lane-timing/q.jsonl
    printf '{"lane":"q","vcpus":2,"wait_start":1,"granted":null}\\n' > _build/lane-timing/vcpu-lease.waits
    echo 'fixture: lane q was killed while queued for vCPUs'; exit 2
fi
if [ "$1" = allcheck ] && [ -e PLANTED_DIRTY ]; then
    for path in $(cat PLANTED_DIRTY); do echo regenerated >> "$path"; done
    echo 'fixture: the build rewrote tracked files and is red'; exit 2
fi
exit 0
'''
HEADER = 'id\tdate\tcommits\n'


def sh(cwd, *args, env=None, check=True):
    result = subprocess.run(args, cwd=cwd, text=True, capture_output=True, env=env)
    if check and result.returncode != 0:
        raise AssertionError(f'{args} failed: {result.stdout}{result.stderr}')
    return result


class Fixture:
    def __init__(self, tmp, land_source=None):
        self.root = Path(tmp)
        remote = self.root / 'remote.git'
        sh(self.root, 'git', 'init', '--quiet', '--bare', '-b', 'main', str(remote))
        self.work = self.root / 'work'
        sh(self.root, 'git', 'clone', '--quiet', str(remote), str(self.work))
        w = self.work
        for key, value in (('user.name', 'Fixture'), ('user.email', 'fixture@example.invalid'),
                           ('commit.gpgsign', 'false')):
            sh(w, 'git', 'config', key, value)
        (w / 'scripts').mkdir()
        for name in REAL:
            shutil.copy(REPO / 'scripts' / name, w / 'scripts' / name)
        if land_source is not None:
            (w / 'scripts/land.sh').write_text(land_source)
        for name in STUB_OK:
            (w / 'scripts' / name).write_text('import sys\nsys.exit(0)\n')
        (w / 'scripts/space_checkpoint.py').write_text(SPACE_STUB)
        (w / 'scripts/check_defect_ledger.py').write_text(LEDGER_STUB)
        (w / 'docs').mkdir()
        (w / 'docs/defects.tsv').write_text(HEADER + 'D0001\t2026-12-01\t-\n')
        (w / 'docs/DEFECTS.md').write_text('D0001\n')
        (w / 'shared.txt').write_text('base\n')
        (w / '.gitignore').write_text('__pycache__/\n')
        sh(w, 'git', 'checkout', '--quiet', '-b', 'main')
        sh(w, 'git', 'add', '-A')
        sh(w, 'git', 'commit', '--quiet', '-m', 'base')
        sh(w, 'git', 'push', '--quiet', 'origin', 'main')
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        (bin_dir / 'make').write_text(MAKE)
        (bin_dir / 'make').chmod(0o755)
        self.trace = self.root / 'trace.tsv'
        self.trace.write_text('')
        self.env = dict(os.environ, PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}',
                        TAKIBI_QUEUE_CONTROL_TRACE=str(self.trace),
                        TAKIBI_SESSION_REGISTRY=str(self.root / 'registry'),
                        RESOURCE_LEASE_OTHERS_CMD=':', PYTHONDONTWRITEBYTECODE='1',
                        GIT_AUTHOR_NAME='Fixture', GIT_AUTHOR_EMAIL='fixture@example.invalid',
                        GIT_COMMITTER_NAME='Fixture', GIT_COMMITTER_EMAIL='fixture@example.invalid')

    def git(self, *args, check=True):
        return sh(self.work, 'git', *args, env=self.env, check=check)

    def branch(self, name, files, message=None):
        """A branch off origin/main with FILES {path: text} in one commit."""
        self.git('checkout', '--quiet', '-b', name, 'origin/main')
        for path, text in files.items():
            target = self.work / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
            self.git('add', path)
        self.git('commit', '--quiet', '-m', message or f'{name} work')
        head = self.git('rev-parse', 'HEAD').stdout.strip()
        self.git('checkout', '--quiet', 'main')
        return head

    def queue(self, *args):
        return sh(self.work, sys.executable, 'scripts/land_queue.py', *args, env=self.env)

    def land(self, *args, env=None):
        return sh(self.work, 'bash', 'scripts/land.sh', *args, env=env or self.env, check=False)

    def remote_tree(self, path):
        self.git('fetch', '--quiet', 'origin')
        shown = self.git('show', f'origin/main:{path}', check=False)
        return shown.stdout if shown.returncode == 0 else None

    def allchecks(self):
        return [line for line in self.trace.read_text().splitlines() if line.startswith('allcheck')]

    def queued(self):
        path = self.work / '.git/takibi-land/queue.tsv'
        return [line.split('\t')[1] for line in path.read_text().splitlines()] if path.exists() else []


def case_green_stack(tmp, source):
    f = Fixture(tmp, source)
    for name in ('a', 'b', 'c'):
        f.branch(name, {f'{name}.txt': name + '\n'})
        f.queue('add', name)
    result = f.land('--queue')
    assert result.returncode == 0, result.stdout + result.stderr
    assert len(f.allchecks()) == 1, f.allchecks()
    assert all(f.remote_tree(f'{n}.txt') == n + '\n' for n in 'abc'), 'not all landed'
    assert f.queued() == [], f.queued()


def case_planted_culprit(tmp, source):
    f = Fixture(tmp, source)
    f.branch('a', {'a.txt': 'a\n'})
    f.branch('b', {'b.txt': 'b\n', 'PLANTED_CULPRIT': 'red\n'})
    f.branch('c', {'c.txt': 'c\n'})
    for name in 'abc':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 1, output
    assert 'CULPRIT b ' in output, output
    # Top (abc) red, prefix a green and pushed, prefix ab red.
    assert len(f.allchecks()) == 3, f.allchecks()
    assert f.remote_tree('a.txt') == 'a\n', 'the green prefix did not land'
    assert f.remote_tree('b.txt') is None and f.remote_tree('PLANTED_CULPRIT') is None
    assert f.remote_tree('c.txt') is None
    assert f.queued() == ['c'], f.queued()
    # main is left at what was pushed, never at the red stack's top.
    assert f.git('rev-parse', 'main').stdout == f.git('rev-parse', 'origin/main').stdout
    log = (f.work / '.git/takibi-land/queue.log').read_text()
    assert '\tculprit\tb\t' in log and '\tlanded\ta\t' in log, log


def case_lease_starved(tmp, source):
    f = Fixture(tmp, source)
    f.branch('a', {'a.txt': 'a\n'})
    f.branch('b', {'b.txt': 'b\n', 'PLANTED_STARVED': 'infra\n'})
    f.branch('c', {'c.txt': 'c\n'})
    for name in 'abc':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 5, output
    assert 'ABORTED-infra' in output and 'CULPRIT' not in output, output
    assert len(f.allchecks()) == 1, f.allchecks()
    assert f.remote_tree('a.txt') is None, 'an infrastructure red pushed something'
    assert f.queued() == ['a', 'b', 'c'], f.queued()
    assert f.git('rev-parse', 'main').stdout == f.git('rev-parse', 'origin/main').stdout


def case_refusal(tmp, source):
    f = Fixture(tmp, source)
    f.branch('queued', {'q.txt': 'q\n'})
    f.queue('add', 'queued')
    f.branch('solo', {'s.txt': 's\n'})
    f.git('merge', '--quiet', '--ff-only', 'solo')
    result = f.land()
    output = result.stdout + result.stderr
    assert result.returncode == 2 and 'REFUSED a single-branch land' in output, output
    assert f.trace.read_text() == '', 'a refused land ran make'
    assert f.remote_tree('s.txt') is None
    env = dict(f.env, TAKIBI_LAND_SINGLE_REASON='fixture: a hotfix that cannot wait')
    result = f.land(env=env)
    output = result.stdout + result.stderr
    assert result.returncode == 0 and 'OVERRIDE single-branch land' in output, output
    assert f.remote_tree('s.txt') == 's\n'
    overrides = (f.work / '.git/takibi-land/queue-overrides.log').read_text()
    assert 'a hotfix that cannot wait' in overrides and 'queued' in overrides, overrides
    log = next((f.work / '.git/takibi-land').glob('allcheck-*.log')).read_text()
    assert 'OVERRIDE' in log, log
    assert f.queued() == ['queued'], f.queued()


def case_single_queued(tmp, source):
    f = Fixture(tmp, source)
    f.branch('only', {'o.txt': 'o\n'})
    f.queue('add', 'only')
    f.git('merge', '--quiet', '--ff-only', 'only')
    result = f.land()
    assert result.returncode == 0, result.stdout + result.stderr
    assert f.remote_tree('o.txt') == 'o\n' and f.queued() == [], f.queued()


def case_defect_ids(tmp, source):
    f = Fixture(tmp, source)
    fix_a = f.branch('a', {'a.txt': 'fix a\n'}, 'fix a')
    f.git('checkout', '--quiet', 'a')
    (f.work / 'docs/defects.tsv').write_text(HEADER + 'D0001\t2026-12-01\t-\n'
                                             f'D0002\t2026-12-10\t{fix_a[:9]}\n')
    (f.work / 'a-note.txt').write_text('see D0002\n')
    f.git('add', '-A')
    f.git('commit', '--quiet', '-m', 'a ledger')
    f.git('checkout', '--quiet', 'main')
    fix_b = f.branch('b', {'b.txt': 'fix b\n'}, 'fix b')
    f.git('checkout', '--quiet', 'b')
    (f.work / 'docs/defects.tsv').write_text(HEADER + 'D0001\t2026-12-01\t-\n'
                                             f'D0002\t2026-12-09\t{fix_b[:9]}\n')
    (f.work / 'b-note.txt').write_text('see D0002 and D0001\n')
    f.git('add', '-A')
    f.git('commit', '--quiet', '-m', 'b ledger')
    f.git('checkout', '--quiet', 'main')
    f.queue('add', 'a')
    f.queue('add', 'b')
    result = f.land('--queue')
    assert result.returncode == 0, result.stdout + result.stderr
    table = f.remote_tree('docs/defects.tsv').splitlines()
    assert [row.split('\t')[0] for row in table[1:]] == ['D0001', 'D0002', 'D0003'], table
    landed_b = f.git('log', '--format=%H', '--grep=^fix b$', 'origin/main').stdout.split()
    assert len(landed_b) == 1 and landed_b[0] != fix_b, landed_b
    # b's row: renumbered, dated after a's row, citing the landed fix.
    assert table[3] == f'D0003\t2026-12-10\t{landed_b[0][:9]}', table
    assert f.remote_tree('b-note.txt') == 'see D0003 and D0001\n'
    assert f.remote_tree('a-note.txt') == 'see D0002\n'
    assert f.remote_tree('docs/DEFECTS.md') == 'D0001\nD0002\nD0003\n'


def case_based_entry_not_rebased(tmp, source):
    """#1909: an entry whose head already has the stack top as an ancestor
    lands as it is; main's rebase helper (here one that refuses every run)
    is not run on it, so an old helper cannot rewrite a fixed branch."""
    f = Fixture(tmp, source)
    (f.work / 'scripts/checkpoint_rebase.py').write_text(
        'import os, sys\nif "--chain" in sys.argv:\n'
        '    open(os.environ["TAKIBI_QUEUE_CONTROL_TRACE"], "a").write("helper\\n")\n'
        '    sys.exit("fixture: main\'s helper must not run on a based entry")\n')
    # land.sh's own rebase (no --chain) runs the stack top's copy, a no-op here.
    f.git('commit', '--quiet', '-am', 'main carries a helper that refuses')
    f.git('push', '--quiet', 'origin', 'main')
    head = f.branch('based', {'based.txt': 'based\n'})
    f.queue('add', 'based')
    result = f.land('--queue')
    assert result.returncode == 0, result.stdout + result.stderr
    assert 'helper' not in f.trace.read_text().split(), f.trace.read_text()
    f.git('fetch', '--quiet', 'origin')
    assert f.git('rev-parse', 'origin/main').stdout.strip() == head, 'the entry was rewritten'
    assert f.queued() == [], f.queued()


def case_blocked(tmp, source):
    f = Fixture(tmp, source)
    f.branch('a', {'shared.txt': 'from a\n'})
    f.branch('d', {'shared.txt': 'from d\n'})
    f.branch('e', {'e.txt': 'e\n'})
    for name in 'ade':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 1 and 'BLOCKED d' in output, output
    assert f.remote_tree('shared.txt') == 'from a\n' and f.remote_tree('e.txt') == 'e\n'
    assert len(f.allchecks()) == 1 and f.queued() == [], (f.allchecks(), f.queued())


def case_blocked_middle_old_base(tmp, source):
    """#1852's first real queue run: a stopped middle entry left the checkout
    on its own old base, whose rebase helper had no --chain, and every later
    entry was dropped as blocked. The run must use its own helpers."""
    f = Fixture(tmp, source)
    real = (f.work / 'scripts/checkpoint_rebase.py').read_text()
    (f.work / 'scripts/checkpoint_rebase.py').write_text(
        'import sys\nif "--chain" in sys.argv:\n'
        '    sys.exit("checkpoint_rebase.py: error: unrecognized arguments: --chain")\n')
    f.git('commit', '--quiet', '-am', 'an old helper without --chain')
    f.git('push', '--quiet', 'origin', 'main')
    f.branch('d', {'shared.txt': 'from d\n'})
    f.branch('e', {'e.txt': 'e\n'})
    (f.work / 'scripts/checkpoint_rebase.py').write_text(real)
    f.git('commit', '--quiet', '-am', 'the current helper')
    f.git('push', '--quiet', 'origin', 'main')
    f.branch('a', {'shared.txt': 'from a\n'})
    for name in 'ade':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 1 and 'BLOCKED d' in output, output
    assert 'BLOCKED e' not in output, output
    assert f.remote_tree('shared.txt') == 'from a\n' and f.remote_tree('e.txt') == 'e\n', output
    assert f.queued() == [], f.queued()


def case_stacked_entry_cites_earlier_entry(tmp, source):
    """#1852's third queue run: b was stacked on a and its ledger row cited
    a's commit; the queue rebased a, and b's row kept a's old hash."""
    f = Fixture(tmp, source)
    fix_a = f.branch('a', {'a.txt': 'fix a\n'}, 'fix a')
    f.git('checkout', '--quiet', '-b', 'b', 'a')
    (f.work / 'docs/defects.tsv').write_text(HEADER + 'D0001\t2026-12-01\t-\n'
                                             f'D0002\t2026-12-10\t{fix_a[:9]}\n')
    f.git('commit', '--quiet', '-am', 'b ledger citing a')
    f.git('checkout', '--quiet', 'main')
    # main moves, so the queue must rebase a to new hashes.
    (f.work / 'main.txt').write_text('moved\n')
    f.git('add', 'main.txt')
    f.git('commit', '--quiet', '-m', 'main moves')
    f.git('push', '--quiet', 'origin', 'main')
    f.queue('add', 'a')
    f.queue('add', 'b')
    result = f.land('--queue')
    assert result.returncode == 0, result.stdout + result.stderr
    landed_a = f.git('log', '--format=%H', '--grep=^fix a$', 'origin/main').stdout.split()
    assert len(landed_a) == 1 and landed_a[0] != fix_a, landed_a
    table = f.remote_tree('docs/defects.tsv').splitlines()
    assert table[-1] == f'D0002\t2026-12-10\t{landed_a[0][:9]}', (table, landed_a)


def case_dirty_build(tmp, source, queue_source=None):
    f = Fixture(tmp, source)
    if queue_source is not None:
        (f.work / 'scripts/land_queue.py').write_text(queue_source)
        f.git('commit', '--quiet', '-am', 'mutant queue')
        f.git('push', '--quiet', 'origin', 'main')
    f.branch('a', {'a.txt': 'a\n'})
    f.branch('b', {'gen/x.facts': 'committed\n', 'PLANTED_DIRTY': 'gen/x.facts\n'})
    f.branch('c', {'c.txt': 'c\n'})
    for name in 'abc':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 2 and 'DIRTY' in output, output
    assert 'Dropped: b.' in output and 'gen/x.facts' in output, output
    assert f.queued() == ['a', 'c'], f.queued()
    assert f.remote_tree('a.txt') is None, 'pushed after a dirty build'
    assert f.git('rev-parse', 'main').stdout == f.git('rev-parse', 'origin/main').stdout
    assert f.git('symbolic-ref', '--short', 'HEAD').stdout.strip() == 'main'
    assert f.git('status', '--porcelain', '--untracked-files=no').stdout == '', 'left dirty'
    log = (f.work / '.git/takibi-land/queue.log').read_text()
    assert '\tdirty\tb\t' in log, log


def pull_branch(f, number, files):
    """A pull request on origin/main in two commits, and its land branch."""
    f.branch(f'pr-{number}', files)
    f.git('checkout', '--quiet', f'pr-{number}')
    (f.work / f'second-{number}.txt').write_text('second\n')
    f.git('add', '-A')
    # A trailer in an author's own commit is not the receiver's record.
    f.git('commit', '--quiet', '-m', 'second\n\nPull-request: #1 ' + '0' * 40)
    head = f.git('rev-parse', 'HEAD').stdout.strip()
    sh(f.work, sys.executable, 'scripts/pull_merge.py', 'start', str(number), head, env=f.env)
    return head


def move_main(f, files):
    f.branch('mover', files)
    f.git('push', '--quiet', 'origin', 'mover:main')
    f.git('fetch', '--quiet', 'origin')
    f.git('checkout', '--quiet', 'main')
    f.git('merge', '--quiet', '--ff-only', 'origin/main')


def case_pull_request_keeps_hashes(tmp, source):
    f = Fixture(tmp, source)
    f.branch('a', {'docs/defects.tsv': HEADER + 'D0001\t2026-12-01\t-\nD0002\t2026-12-02\ta\n',
                   'docs/DEFECTS.md': 'D0001\nD0002\n'})
    head = pull_branch(f, 7, {'pr.txt': 'pr\n'})
    (f.work / 'docs/defects.tsv').write_text(HEADER + 'D0001\t2026-12-01\t-\nD0002\t2026-12-02\tpr\n')
    (f.work / 'docs/DEFECTS.md').write_text('D0001\nD0002\n')
    f.git('commit', '--quiet', '-am', 'ledger row of the pull request')
    f.git('checkout', '--quiet', 'main')
    move_main(f, {'moved.txt': 'moved\n'})
    f.queue('add', 'a')
    f.queue('add', 'land-pr-7')
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 0, output
    f.git('fetch', '--quiet', 'origin')
    assert f.git('merge-base', '--is-ancestor', head, 'origin/main', check=False).returncode == 0, output
    assert 'holds pull request #7' in output, output
    assert len(f.allchecks()) == 1, f.allchecks()
    rows = f.remote_tree('docs/defects.tsv')
    assert 'D0002\t2026-12-02\ta' in rows and 'D0003\t2026-12-02\tpr' in rows, rows
    assert f.remote_tree('pr.txt') == 'pr\n' and f.remote_tree('moved.txt') == 'moved\n'


def case_pull_request_conflict(tmp, source):
    f = Fixture(tmp, source)
    pull_branch(f, 8, {'shared.txt': 'pr\n'})
    f.git('checkout', '--quiet', 'main')
    move_main(f, {'shared.txt': 'moved\n'})
    f.branch('c', {'c.txt': 'c\n'})
    f.queue('add', 'land-pr-8')
    f.queue('add', 'c')
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 1 and 'BLOCKED land-pr-8' in output, output
    assert f.remote_tree('c.txt') == 'c\n' and f.remote_tree('shared.txt') == 'moved\n', output


def case_pull_request_rewritten(tmp, source):
    f = Fixture(tmp, source)
    pull_branch(f, 9, {'pr.txt': 'pr\n'})
    f.git('checkout', '--quiet', 'main')
    move_main(f, {'moved.txt': 'moved\n'})
    f.git('checkout', '--quiet', '-B', 'main', 'land-pr-9')
    result = f.land()
    output = result.stdout + result.stderr
    assert result.returncode == 2 and 'commits were rewritten' in output, output
    assert f.trace.read_text() == '', 'make ran before the refusal'
    assert f.remote_tree('pr.txt') is None, 'pushed a rewritten pull request'


def case_dirty_unowned(tmp, source):
    f = Fixture(tmp, source)
    f.branch('a', {'a.txt': 'a\n', 'PLANTED_DIRTY': 'shared.txt\n'})
    f.branch('c', {'c.txt': 'c\n'})
    for name in 'ac':
        f.queue('add', name)
    result = f.land('--queue')
    output = result.stdout + result.stderr
    assert result.returncode == 2 and 'no entry touches them' in output, output
    assert f.queued() == ['a', 'c'], f.queued()
    assert f.git('rev-parse', 'main').stdout == f.git('rev-parse', 'origin/main').stdout
    assert f.git('status', '--porcelain', '--untracked-files=no').stdout == ''


CASES = (case_pull_request_keeps_hashes, case_pull_request_conflict, case_pull_request_rewritten,
         case_dirty_build, case_dirty_unowned, case_stacked_entry_cites_earlier_entry, case_blocked_middle_old_base, case_green_stack, case_planted_culprit, case_lease_starved, case_refusal, case_single_queued,
         case_defect_ids, case_blocked, case_based_entry_not_rebased)


def run(case, source):
    with tempfile.TemporaryDirectory(prefix='takibi-land-queue-') as tmp:
        case(tmp, source)


def main():
    source = (REPO / 'scripts/land.sh').read_text()
    for case in CASES:
        run(case, source)
    mutant = replace_once(source, 'if ! queue_guard=$(python3 scripts/land_queue.py guard '
                          '--head "$pre_rebase"); then', 'if ! queue_guard=$(true); then')
    refused = 0
    try:
        run(case_refusal, mutant)
    except AssertionError:
        refused += 1
    if not refused:
        raise AssertionError('a land.sh without the queue guard was accepted')
    unchecked = replace_once(source, 'if ! python3 scripts/pull_merge.py check origin/main "$tested"; then',
                             'if false; then')
    try:
        run(case_pull_request_rewritten, unchecked)
    except AssertionError:
        refused += 1
    if refused != 2:
        raise AssertionError('a land.sh without the pull request check was accepted')
    queue_source = (REPO / 'scripts/land_queue.py').read_text()
    queue_mutant = replace_once(queue_source, '    dirty = modified_tracked()\n    if dirty:',
                                '    dirty = []\n    if dirty:')
    try:
        run(lambda tmp, src: case_dirty_build(tmp, src, queue_mutant), source)
    except (AssertionError, SystemExit):
        refused += 1
    if refused != 3:
        raise AssertionError('a land_queue.py that does not restore a dirty build was accepted')
    report_pass('land-queue-controls',
                f'{len(CASES)} queue lands against a local bare remote (one allcheck per green '
                'stack, a planted middle culprit isolated with its green prefix landed, refusal '
                'and logged override, a lease-starved red aborted as infra, D id renumbering, a blocked rebase, a build that dirties '
                'tracked files named and restored, a based entry landed unrewritten, a pull request landed with its hashes, one blocked and '
                'one refused when rewritten) and 3 mutants refused', cases=len(CASES), mutants=refused)


if __name__ == '__main__':
    main()
