#!/usr/bin/env python3
"""A pull request enters main by a merge commit, with its author's hashes (#2449).

GitHub shows a pull request as merged when its head commit becomes reachable
from main. A rebase gives the author's commits new hashes, so the pull request
could only be closed. The receiving side therefore merges the approved head
and never rewrites it:

  start N SHA    create branch land-pr-N: origin/main plus one merge of SHA.
                 Follow-up commits (ledger rows, fixes) go after the merge.
  check BASE TOP refuse a TOP that does not hold every pull request head its
                 merge commits name. scripts/land.sh runs it before allcheck,
                 on the exact commit it would push.

The merge commit's trailer `Pull-request: #N <full sha>` is the record of the
approved head. Only commits on the first-parent line are read for it: an
author's own commit is never there, so a trailer in one has no effect.

`git rebase --rebase-merges` is not enough to keep the hashes: it rewrites the
author's commits when their base is the merge's own first parent. The land
queue (scripts/land_queue.py) therefore makes the merge again on the new base
with redo() and rebases only what follows it.
"""
import argparse
import os
import re
import subprocess
import sys

TRAILER = re.compile(r'^Pull-request: #(\d+) ([0-9a-f]{40})$', re.M)


class PullMergeError(Exception):
    pass


def git(*args, check=True, env=None):
    result = subprocess.run(['git', *args], text=True, capture_output=True, env=env)
    if check and result.returncode != 0:
        raise PullMergeError(f'git {" ".join(args)} failed: {result.stderr.strip()}')
    return result


def out(*args):
    return git(*args).stdout.strip()


def contained(commit, target):
    return git('merge-base', '--is-ancestor', commit, target, check=False).returncode == 0


def pulls(base, top):
    """[(commit, number, approved head)] on TOP's first-parent line, newest first."""
    found = []
    for commit in out('rev-list', '--first-parent', top, f'^{base}').split():
        for number, head in TRAILER.findall(out('show', '--no-patch', '--format=%B', commit)):
            found.append((commit, number, head))
    return found


def check(base, top):
    """The pull requests in BASE..TOP; raises when one lost its approved head."""
    found = pulls(base, top)
    for commit, number, head in found:
        parents = out('show', '--no-patch', '--format=%P', commit).split()
        if len(parents) != 2 or parents[1] != head:
            raise PullMergeError(
                f'{commit[:12]} names pull request #{number} at {head[:12]} but does not merge that '
                'commit: its author\'s commits were rewritten, and GitHub would not show it as merged. '
                f'Queue the branch and land it with scripts/land.sh --queue')
    return found


def single(base, head):
    """The one pull request merge of a queued branch, or None when it has none."""
    found = check(base, head)
    if not found:
        return None
    if len(found) > 1:
        raise PullMergeError('one branch holds several pull request merges; queue one branch for each')
    merge = found[0][0]
    if not contained(f'{merge}^1', base):
        raise PullMergeError(f'commits stand before the pull request merge {merge[:12]}; '
                             'put follow-up commits after it')
    return merge


def redo(merge, onto):
    """Merge the same approved head on ONTO, detached; return the new merge."""
    env = dict(os.environ)
    for key, form in (('NAME', '%an'), ('EMAIL', '%ae')):
        value = out('show', '--no-patch', f'--format={form}', merge)
        env.setdefault(f'GIT_AUTHOR_{key}', value)
        env.setdefault(f'GIT_COMMITTER_{key}', value)
    git('checkout', '--quiet', '--detach', onto)
    result = git('-c', 'rerere.enabled=false', 'merge', '--quiet', '--no-ff', '-m',
                 out('show', '--no-patch', '--format=%B', merge), out('rev-parse', f'{merge}^2'),
                 check=False, env=env)
    if result.returncode != 0:
        paths = out('diff', '--name-only', '--diff-filter=U').split()
        git('merge', '--abort', check=False)
        raise PullMergeError('the pull request does not merge on ' + onto[:12] + ': ' +
                             (', '.join(paths) or result.stderr.strip()))
    return out('rev-parse', 'HEAD')


def start(number, head):
    if not re.fullmatch(r'[0-9a-f]{40}', head):
        raise PullMergeError('give the approved head as a full 40-digit commit id')
    if git('status', '--porcelain', '--untracked-files=no').stdout:
        raise PullMergeError('the tree has uncommitted changes')
    git('rev-parse', '--verify', head + '^{commit}')
    if contained(head, 'origin/main'):
        raise PullMergeError(f'{head[:12]} is already in origin/main')
    branch = f'land-pr-{number}'
    git('switch', '--quiet', '--no-track', '-c', branch, 'origin/main')
    message = f'Merge pull request #{number}\n\nPull-request: #{number} {head}'
    result = git('merge', '--quiet', '--no-ff', '-m', message, head, check=False)
    if result.returncode != 0:
        raise PullMergeError(f'the merge on {branch} stopped: {(result.stdout + result.stderr).strip()}\n'
                             'Resolve and stage it, then `git commit --no-edit`; keep the Pull-request line')
    print(f'pull_merge: {branch} is {out("rev-parse", "HEAD")[:12]}, a merge of {head[:12]}')


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest='command', required=True)
    p = sub.add_parser('start')
    p.add_argument('number', type=int)
    p.add_argument('head')
    p = sub.add_parser('check')
    p.add_argument('base')
    p.add_argument('top')
    args = parser.parse_args()
    try:
        if args.command == 'start':
            start(args.number, args.head)
        else:
            for _, number, head in check(args.base, args.top):
                print(f'pull_merge: holds pull request #{number} at its approved head {head[:12]}')
    except PullMergeError as error:
        print(f'pull_merge: {error}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
