#!/usr/bin/env python3
"""The land queue: ready branches land together, under one allcheck (#1852).

A land costs ~25 min of clean allcheck, and landing branches one at a time
paid it once per branch. Ready branches are queued instead, and
`scripts/land.sh --queue` lands the whole queue as one stack:

  1. each queued head is rebased, in queue order, onto the previous rebased
     head (scripts/checkpoint_rebase.py --chain, which re-records the space
     checkpoint, the trust ledger and the defect ledger per branch);
     a head whose rebase stops is dropped from this run and from the queue
     ("blocked"), and the rest go on; a branch that holds a pull request
     merge has the merge made again on that head and only the commits after
     it rebased, so the author's hashes stay (scripts/pull_merge.py, #2449);
  2. main is set to the stack's top and scripts/land.sh runs its gates and
     clean allcheck on it, and pushes exactly that commit when green;
  3. on red (land.sh exit 1) the stack is bisected over its prefixes: each
     probe is a full land.sh run on that prefix's top, which pushes when
     green, so the green prefix lands and the first red prefix names the
     culprit branch, which is dropped from the queue ("culprit"). Entries
     after the culprit stay queued, untested, for the next run.

A tracked file the build modifies (GitHub issue #1885: a branch had
committed generated linux_user/*_exe.o.facts files that allcheck rewrote)
makes land.sh refuse, and used to abort the bisect's checkout and leave
main on the unpushed stack. After every land.sh run the queue now lists
the modified tracked files, restores them, names the stack entries whose
commits touch those paths and drops them ("dirty"); the entries it could
not judge stay queued. Whatever ends the run, an error included, main is
forced back to origin/main with a clean tree before the queue exits.

Every pushed commit has therefore passed land.sh's full gates on exactly
that commit; the bisect costs extra allchecks only on red. A red whose
every failed lane was still queued for vCPUs (land.sh exit 5, GitHub issue
#1907) stops the run as ABORTED-infra: nothing is bisected or dropped, and
the unlanded entries stay queued for the next run. A red caused by
an intermittent can blame an innocent branch; the coordinator reads the
failing lane against docs/KNOWN_INTERMITTENTS.md before acting on it.

Enforcement (#1852): a plain `scripts/land.sh` (one branch merged into
main) refuses while another queued entry is not contained in HEAD, unless
TAKIBI_LAND_SINGLE_REASON gives a reason, which is appended to
queue-overrides.log and the land log. A probe of a queue run passes the
guard only for the stack tops the run itself recorded, while it is alive.

State lives in <git common dir>/takibi-land/: queue.tsv (one entry per
branch: time, branch, head, note), queue.log (every add, remove, land,
culprit, blocked and override), stack-run (the live run's pid and tops).

Commands:
  add BRANCH [--note TEXT]     queue BRANCH at its current head (re-add moves it)
  list                         print the queue
  remove BRANCH [--reason T]   drop an entry
  guard --head SHA             exit 1 while an entry is not contained in SHA
  landed --head SHA            drop the entries contained in SHA (after a push)
  land                         land the queue (what `scripts/land.sh --queue` runs)
"""
import argparse
import fcntl
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
import pull_merge

SINGLE_REASON_ENV = 'TAKIBI_LAND_SINGLE_REASON'
# The rebase helpers a queue run takes from its own tree (checkpoint_rebase.py
# imports the other two from its directory).
HELPERS = ('checkpoint_rebase.py', 'defect_rebase.py', 'space_checkpoint.py')


def git(*args, check=True):
    result = subprocess.run(['git', *args], text=True, capture_output=True)
    if check and result.returncode != 0:
        raise SystemExit(f'land_queue: git {" ".join(args)} failed:\n{result.stderr}')
    return result


def out(*args):
    return git(*args).stdout.strip()


def state_dir():
    common = out('rev-parse', '--path-format=absolute', '--git-common-dir')
    path = Path(common) / 'takibi-land'
    path.mkdir(parents=True, exist_ok=True)
    return path


def now():
    return time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())


class Queue:
    """queue.tsv under an exclusive flock for the whole command."""

    def __init__(self):
        self.dir = state_dir()
        self.path = self.dir / 'queue.tsv'
        self.lock = open(self.dir / 'queue.lock', 'w')
        fcntl.flock(self.lock, fcntl.LOCK_EX)

    def entries(self):
        if not self.path.exists():
            return []
        rows = []
        for line in self.path.read_text().splitlines():
            cells = line.split('\t')
            if len(cells) == 4:
                rows.append(dict(zip(('time', 'branch', 'head', 'note'), cells)))
        return rows

    def write(self, rows):
        tmp = self.path.with_suffix('.tmp')
        tmp.write_text(''.join('\t'.join((r['time'], r['branch'], r['head'], r['note'])) + '\n'
                               for r in rows))
        tmp.replace(self.path)

    def log(self, event, branch, head, detail=''):
        with open(self.dir / 'queue.log', 'a') as handle:
            handle.write('\t'.join((now(), event, branch, head, detail.replace('\t', ' '))) + '\n')

    def drop(self, branch, event, detail=''):
        rows = self.entries()
        kept = [r for r in rows if r['branch'] != branch]
        for r in rows:
            if r['branch'] == branch:
                self.log(event, branch, r['head'], detail)
        self.write(kept)
        return len(kept) != len(rows)


def contained(head, target):
    return git('merge-base', '--is-ancestor', head, target, check=False).returncode == 0


def cmd_add(args):
    head = out('rev-parse', '--verify', args.branch + '^{commit}')
    q = Queue()
    rows = [r for r in q.entries() if r['branch'] != args.branch]
    rows.append({'time': now(), 'branch': args.branch, 'head': head,
                 'note': (args.note or '-').replace('\t', ' ') or '-'})
    q.write(rows)
    q.log('add', args.branch, head, args.note or '')
    print(f'land_queue: queued {args.branch} at {head[:12]} ({len(rows)} queued)')
    return 0


def cmd_list(_args):
    rows = Queue().entries()
    for r in rows:
        print(f"{r['time']}\t{r['branch']}\t{r['head'][:12]}\t{r['note']}")
    if not rows:
        print('land_queue: the queue is empty')
    return 0


def cmd_remove(args):
    if not Queue().drop(args.branch, 'remove', args.reason or ''):
        print(f'land_queue: {args.branch} is not queued', file=sys.stderr)
        return 1
    print(f'land_queue: removed {args.branch}')
    return 0


def stack_run_tops(q):
    """The live queue run's recorded tops, or an empty set."""
    path = q.dir / 'stack-run'
    try:
        lines = path.read_text().split()
        pid = int(lines[0])
        os.kill(pid, 0)
    except (OSError, ValueError, IndexError):
        return set()
    return set(lines[1:])


def cmd_guard(args):
    q = Queue()
    others = [r for r in q.entries() if not contained(r['head'], args.head)]
    if not others:
        return 0
    if args.head in stack_run_tops(q):
        print(f'land_queue: {args.head[:12]} is a top of the running queue land')
        return 0
    names = ', '.join(f"{r['branch']} ({r['head'][:12]})" for r in others)
    reason = os.environ.get(SINGLE_REASON_ENV, '').strip()
    if reason:
        with open(q.dir / 'queue-overrides.log', 'a') as handle:
            handle.write('\t'.join((now(), args.head, reason.replace('\t', ' '), names)) + '\n')
        q.log('override', '-', args.head, f'{reason} (queued: {names})')
        print(f'land: OVERRIDE single-branch land while queued: {names}; reason: {reason} '
              f'(logged in {q.dir / "queue-overrides.log"})')
        return 0
    print(f'land: REFUSED a single-branch land while other ready entries are queued: {names}.\n'
          f'land: run scripts/land.sh --queue to land them together (#1852), or set '
          f'{SINGLE_REASON_ENV}="<why this one cannot wait>" to override; the override is logged.',
          file=sys.stderr)
    return 1


def cmd_landed(args):
    q = Queue()
    for r in q.entries():
        if contained(r['head'], args.head):
            q.drop(r['branch'], 'landed', args.head)
            print(f"land_queue: {r['branch']} landed in {args.head[:12]}")
    return 0


# run_land's status when the build left tracked files modified (#1885).
DIRTY = 'dirty'


def modified_tracked():
    listed = git('diff', '--name-only', '-z', 'HEAD', check=False).stdout
    return [p for p in listed.split('\0') if p]


def run_land(top, q, tops):
    """One full land.sh run with main at TOP: its exit status, or
    (DIRTY, paths) when the run left tracked files modified; those are
    restored before returning."""
    git('checkout', '--quiet', '--force', '-B', 'main', top)
    (q.dir / 'stack-run').write_text(f'{os.getpid()}\n' + '\n'.join(tops) + '\n')
    print(f'land_queue: scripts/land.sh on {top[:12]}', flush=True)
    status = subprocess.run(['bash', 'scripts/land.sh']).returncode
    dirty = modified_tracked()
    if dirty:
        git('checkout', '--quiet', '--force', '-B', 'main', top, check=False)
        return DIRTY, dirty
    return status


def entries_touching(stack, tops, base, upto, paths):
    """The stack entries among the first UPTO whose commits change PATHS."""
    wanted, named = set(paths), []
    for i in range(upto):
        lo = tops[i - 1] if i else base
        changed = set(p for p in git('diff', '--name-only', '-z', lo, tops[i]).stdout.split('\0') if p)
        if changed & wanted:
            named.append(stack[i])
    return named


def dirty_stop(stack, tops, base, upto, paths, landed):
    """Drop the entries that committed the files the build rewrote; the
    rest of the stack stays queued, unjudged."""
    shown = ', '.join(paths[:5]) + (f' and {len(paths) - 5} more' if len(paths) > 5 else '')
    named = entries_touching(stack, tops, base, upto, paths)
    for entry in named:
        drop_entry(entry, 'dirty', f'the build modified tracked files it commits: {shown}')
    left = [e['branch'] for e in stack[landed:] if e not in named]
    print(f'land_queue: DIRTY: the build modified {len(paths)} tracked files ({shown}); restored. '
          f"Dropped: {', '.join(e['branch'] for e in named) or 'none (no entry touches them)'}. "
          f"Still queued: {', '.join(left) or 'none'}.", file=sys.stderr)
    return 2


def cmd_land(_args):
    os.chdir(out('rev-parse', '--show-toplevel'))
    if git('fetch', '--quiet', 'origin', 'main', check=False).returncode != 0:
        print('land_queue: fetch failed', file=sys.stderr)
        return 4
    if not contained('main', 'origin/main'):
        print('land_queue: main has commits origin/main lacks; land or drop them first',
              file=sys.stderr)
        return 2
    status = 4
    try:
        status = land_queue()
    except BaseException as error:
        left = ', '.join(r['branch'] for r in Queue().entries()) or 'none'
        print(f'land_queue: ABORTED ({error!r}); the entries not judged stay queued: {left}',
              file=sys.stderr)
        raise
    finally:
        # Whatever happened, an error included, main ends at what origin/main
        # has (a pushed prefix included) with a clean tree, never at an
        # untested or unpushed stack top (#1885), so the next run, plain or
        # queued, starts from a clean main.
        git('fetch', '--quiet', 'origin', 'main', check=False)
        git('checkout', '--quiet', '--force', '-B', 'main', 'origin/main', check=False)
        if out('rev-parse', 'main') != out('rev-parse', 'origin/main') or modified_tracked():
            print('land_queue: could not put main back on origin/main with a clean tree',
                  file=sys.stderr)
            status = 4
    return status


def land_queue():
    q = Queue()
    entries = q.entries()
    # The queue lock is not held across the run: workers may queue while it
    # lands; what they add waits for the next run.
    fcntl.flock(q.lock, fcntl.LOCK_UN)
    if not entries:
        print('land_queue: the queue is empty; nothing to land')
        return 0
    base = out('rev-parse', 'origin/main')
    # GitHub issue #1852 (first real queue run, 2026-12-18): the rebase
    # helpers ran as scripts/checkpoint_rebase.py from whatever the checkout
    # held. After an entry's rebase stopped, that was the entry's own old
    # base, whose helper had no --chain, so every later entry failed and was
    # dropped as blocked. The run now uses a copy of the helpers taken from
    # this script's tree before the first rebase, and puts the checkout back
    # on the stack's top after each stopped entry.
    helpers = tempfile.mkdtemp(prefix='land-queue-helpers-')
    here = Path(__file__).resolve().parent
    for name in HELPERS:
        shutil.copy2(here / name, helpers)
    try:
        return build_and_land(q, entries, base, helpers)
    finally:
        shutil.rmtree(helpers, ignore_errors=True)


def build_and_land(q, entries, base, helpers):
    stack, tops, blocked = [], [], []
    onto = base
    for entry in entries:
        if contained(entry['head'], onto):
            drop_entry(entry, 'landed', 'already in ' + onto[:12])
            continue
        if contained(onto, entry['head']):
            # GitHub issue #1909: already on the stack top, so there is
            # nothing to rebase. Running main's helpers anyway let an old
            # defect_rebase rewrite a branch that carried its fix (the
            # #1895 relog restored the copies the branch had removed).
            print(f"land_queue: {entry['branch']} is already on {onto[:12]}; not rebased")
            onto = entry['head']
            stack.append(entry)
            tops.append(onto)
            continue
        target, options = onto, []
        try:
            merge = pull_merge.single(onto, entry['head'])
            if merge:
                target = pull_merge.redo(merge, onto)
                options = ['--pull-merge', merge]
        except pull_merge.PullMergeError as error:
            git('checkout', '--quiet', '--force', '--detach', onto, check=False)
            blocked.append(entry)
            drop_entry(entry, 'blocked', str(error))
            print(f"land_queue: BLOCKED {entry['branch']}: {error}; dropped from the queue",
                  file=sys.stderr)
            continue
        result = subprocess.run([sys.executable, os.path.join(helpers, 'checkpoint_rebase.py'),
                                 '--onto', target, '--chain', entry['head'], *options],
                                text=True, capture_output=True)
        sys.stdout.write(result.stdout)
        sys.stderr.write(result.stderr)
        rebased = [line.split('\t')[2] for line in result.stdout.splitlines()
                   if line.startswith('chain\t')]
        if result.returncode != 0 or not rebased:
            # Back on the stack's top (forced: a stopped restamp or ledger
            # re-append leaves generated files modified) for the next entry.
            git('checkout', '--quiet', '--force', '--detach', onto, check=False)
            blocked.append(entry)
            drop_entry(entry, 'blocked', f'rebase onto {onto[:12]} stopped '
                                         f'(checkpoint_rebase exit {result.returncode})')
            print(f"land_queue: BLOCKED {entry['branch']}: its rebase onto the stack stopped; "
                  'it is dropped from the queue (rebase it onto origin/main and queue again)',
                  file=sys.stderr)
            continue
        onto = rebased[0]
        stack.append(entry)
        tops.append(onto)
    if not stack:
        return 1 if blocked else 0
    print('land_queue: stack ' + ', '.join(f"{e['branch']}={t[:12]}" for e, t in zip(stack, tops)),
          flush=True)
    status = run_land(tops[-1], q, tops)
    if isinstance(status, tuple):
        return dirty_stop(stack, tops, base, len(stack), status[1], 0)
    if status == 0:
        land_done(stack, tops[-1])
        return 1 if blocked else 0
    if status == LAND_INFRA:
        return infra_stop('on the stack top')
    if status != 1:
        print(f'land_queue: land.sh exit {status} on the stack top; nothing bisected', file=sys.stderr)
        return status
    lo, hi = 0, len(stack)
    while hi - lo > 1:
        mid = (lo + hi) // 2
        print(f'land_queue: bisect: red stack of {hi}, trying the first {mid}', flush=True)
        status = run_land(tops[mid - 1], q, tops)
        if isinstance(status, tuple):
            return dirty_stop(stack, tops, base, mid, status[1], lo)
        if status == 0:
            land_done(stack[:mid], tops[mid - 1])
            lo = mid
        elif status == 1:
            hi = mid
        elif status == LAND_INFRA:
            return infra_stop(f'on prefix {mid} of {len(stack)}')
        else:
            print(f'land_queue: land.sh exit {status} during the bisect; stopping', file=sys.stderr)
            return status
    culprit = stack[hi - 1]
    drop_entry(culprit, 'culprit', f'red as stack member {hi} of {len(stack)} on {tops[hi - 1][:12]}')
    print(f"land_queue: CULPRIT {culprit['branch']} ({culprit['head'][:12]}): the stack is green "
          f"without it and red with it (prefix {hi} of {len(stack)}); dropped from the queue. "
          f"Landed: {', '.join(e['branch'] for e in stack[:lo]) or 'none'}. "
          f"Still queued: {', '.join(e['branch'] for e in stack[hi:]) or 'none'}.", file=sys.stderr)
    return 1


LAND_INFRA = 5


def infra_stop(where):
    print(f'land_queue: ABORTED-infra {where}: every failed lane was still queued for vCPUs '
          '(land.sh exit 5); no branch is blamed and the unlanded entries stay queued',
          file=sys.stderr)
    return LAND_INFRA


def drop_entry(entry, event, detail):
    Queue().drop(entry['branch'], event, detail)


def land_done(entries, top):
    q = Queue()
    for entry in entries:
        q.drop(entry['branch'], 'landed', top)
        print(f"land_queue: landed {entry['branch']} in {top[:12]}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('add')
    p.add_argument('branch')
    p.add_argument('--note')
    p.set_defaults(func=cmd_add)
    sub.add_parser('list').set_defaults(func=cmd_list)
    p = sub.add_parser('remove')
    p.add_argument('branch')
    p.add_argument('--reason')
    p.set_defaults(func=cmd_remove)
    p = sub.add_parser('guard')
    p.add_argument('--head', required=True)
    p.set_defaults(func=cmd_guard)
    p = sub.add_parser('landed')
    p.add_argument('--head', required=True)
    p.set_defaults(func=cmd_landed)
    sub.add_parser('land').set_defaults(func=cmd_land)
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == '__main__':
    sys.exit(main())
