#!/usr/bin/env python3
"""Drive scripts/checkpoint_rebase.py against scripted throwaway Git repos.

A conflict confined to docs/SPACE_CHECKPOINT.json must resolve to the
branch's review rebound to the rebased sources; a conflict that also touches
any other file must leave the rebase stopped (exit 4); a branch whose own
review was stale must not be blessed (exit 2). Real git, no network.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from pass_line import report_pass
from space_checkpoint import REVIEW, source_digest, tree_entries

SCRIPTS = Path(__file__).resolve().parent
HELPER = SCRIPTS / 'checkpoint_rebase.py'
CHECK = SCRIPTS / 'space_checkpoint.py'


class Repo:
    def __init__(self, root):
        self.root = root
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1',
                        GIT_AUTHOR_NAME='Fixture', GIT_AUTHOR_EMAIL='fixture@example.invalid',
                        GIT_COMMITTER_NAME='Fixture', GIT_COMMITTER_EMAIL='fixture@example.invalid')
        self.git('init', '-q', '-b', 'main')

    def git(self, *args, check=True):
        return subprocess.run(['git', *args], cwd=self.root, env=self.env, text=True,
                              capture_output=True, check=check)

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)

    def commit(self, message, review=None):
        """Commit the tree; with REVIEW text, first stamp a review valid for it."""
        self.git('add', '-A')
        if review is not None:
            self.git('commit', '-q', '-m', message + ' (sources)')
            digest = source_digest(self.entries())
            record = dict(date='2026-10-19', event='incremental', decision='reuse',
                          source_sha256=digest, workload=review, evidence=['docs/evidence.tsv'],
                          assessment='fixture', next_trigger='fixture')
            self.write(REVIEW, json.dumps(record, indent=2) + '\n')
            self.git('add', '-A')
        self.git('commit', '-q', '-m', message)

    def entries(self):
        cwd = os.getcwd()
        os.chdir(self.root)
        try:
            return tree_entries('HEAD')
        finally:
            os.chdir(cwd)

    def run(self, script, *args):
        return subprocess.run([sys.executable, str(script), *args], cwd=self.root, env=self.env,
                              text=True, capture_output=True)


def scenario(tmp, *, mixed=False, stale=False):
    repo = Repo(Path(tmp))
    repo.write('kernel/a.tkb', 'a0\n')
    repo.write('docs/evidence.tsv', 'measured\n')
    repo.write('docs/notes.md', 'base\n')
    repo.commit('base', review='base review')
    repo.git('switch', '-q', '-c', 'topic')
    repo.write('kernel/b.tkb', 'b1\n')
    repo.commit('topic work', review='topic review')
    if mixed:  # same commit as the review, so one stop holds both conflicts
        repo.write('docs/notes.md', 'topic\n')
        repo.git('commit', '-q', '-a', '--amend', '--no-edit')
    if stale:
        repo.write('kernel/b.tkb', 'b2 unreviewed\n')
        repo.commit('topic edit after its review')
    repo.git('switch', '-q', 'main')
    repo.write('kernel/a.tkb', 'a1\n')
    repo.commit('main work', review='main review')
    if mixed:
        repo.write('docs/notes.md', 'main\n')
        repo.git('commit', '-q', '-a', '--amend', '--no-edit')
    repo.git('switch', '-q', 'topic')
    return repo


def main():
    cases = 0
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = scenario(tmp)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'took upstream' in result.stdout and 're-recorded' in result.stdout, result.stdout
        assert repo.git('merge-base', '--is-ancestor', 'main', 'HEAD', check=False).returncode == 0
        assert (repo.root / 'kernel/b.tkb').read_text() == 'b1\n'
        assert (repo.root / 'kernel/a.tkb').read_text() == 'a1\n'
        record = json.loads((repo.root / REVIEW).read_text())
        assert record['workload'].endswith('topic review'), record
        assert 'upstream\'s record was 2026-10-19' in record['workload'], record
        assert record['source_sha256'] == source_digest(repo.entries())
        assert repo.git('status', '--porcelain').stdout == ''
        check = repo.run(CHECK, '--base', 'main', '--head', 'HEAD')
        assert check.returncode == 0, check.stdout + check.stderr
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = scenario(tmp, mixed=True)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 4, result.stdout + result.stderr
        assert 'conflict outside' in result.stderr and 'docs/notes.md' in result.stderr, result.stderr
        assert (repo.root / '.git/rebase-merge').exists(), 'mixed conflict must leave the rebase stopped'
        unmerged = repo.git('diff', '--name-only', '--diff-filter=U').stdout.split()
        assert sorted(unmerged) == sorted(['docs/notes.md', REVIEW]), unmerged
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = scenario(tmp, stale=True)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 2, result.stdout + result.stderr
        assert 'was not current before the rebase' in result.stderr, result.stderr
        assert 'Space checkpoint: re-recorded' not in repo.git('log', '-1', '--format=%s').stdout
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # No conflict at all: the helper is a plain rebase and adds no commit.
        repo = Repo(Path(tmp))
        repo.write('kernel/a.tkb', 'a0\n')
        repo.write('docs/evidence.tsv', 'measured\n')
        repo.commit('base', review='base review')
        repo.git('switch', '-q', '-c', 'topic')
        repo.write('docs/notes.md', 'topic\n')
        repo.commit('docs only')
        repo.git('switch', '-q', 'main')
        repo.write('kernel/a.tkb', 'a1\n')
        repo.commit('main work', review='main review')
        repo.git('switch', '-q', 'topic')
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        assert repo.git('log', '-1', '--format=%s').stdout.strip() == 'docs only'
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = map_scenario(tmp)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'merged stamp-only' in result.stdout and 'restamped' in result.stdout, result.stdout
        subjects = repo.git('log', '-3', '--format=%s').stdout.splitlines()
        assert subjects[0].startswith('Space checkpoint: re-recorded'), subjects
        assert subjects[1].startswith('Model map: restamp'), subjects
        text = (repo.root / MAP).read_text()
        assert 'topic kept' not in text and 'main kept' not in text
        assert text.count(f'`{fake_stamp(repo.root)}`') == 2, text
        assert repo.git('status', '--porcelain').stdout == ''
        check = repo.run(CHECK, '--base', 'main', '--head', 'HEAD')
        assert check.returncode == 0, check.stdout + check.stderr
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = map_scenario(tmp, kept='topic kept')
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 4, result.stdout + result.stderr
        assert MAP in result.stderr, result.stderr
        assert (repo.root / '.git/rebase-merge').exists(), 'non-stamp map conflict must stop'
        assert MAP in repo.git('diff', '--name-only', '--diff-filter=U').stdout.split()
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = ledger_scenario(tmp)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        assert 're-appended' in result.stdout, result.stdout
        series = json.loads((repo.root / LEDGER).read_text())['series']
        assert [e['n'] for e in series] == [1, 2, 3], series
        assert series[1]['changes'] == {'y': 'main'} and series[2]['changes'] == {'x': 'topic'}, series
        assert repo.git('log', '-1', '--format=%s').stdout.startswith('Trust ledger: re-appended')
        assert repo.git('status', '--porcelain').stdout == ''
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1896: a conflicted commit whose subject starts with '#' keeps it
        # (git's default cleanup would strip it as a comment on --continue).
        subject = '#1827 gate fixes: topic ledger'
        repo = ledger_scenario(tmp, subject=subject)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        messages = repo.git('log', '--format=%B%x00', 'main..HEAD').stdout
        assert subject + '\n' in messages, messages
        assert 'Conflicts' not in messages, messages
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        repo = ledger_scenario(tmp, refuse_append=True)
        upstream = repo.git('show', f'main:{LEDGER}').stdout
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 4, result.stdout + result.stderr
        assert 'fixture ledger checker refused append' in result.stderr, result.stderr
        assert 'ledger is left uncommitted' in result.stderr, result.stderr
        assert repo.git('log', '--format=%s', 'main..HEAD').stdout == 'topic ledger\n'
        assert repo.git('show', f'HEAD:{LEDGER}').stdout == upstream
        assert repo.git('show', f'main:{LEDGER}').stdout == upstream
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1443: an append-only log and a row-set TSV conflict; both kept.
        repo = union_scenario(tmp)
        result = repo.run(HELPER, '--onto', 'main')
        assert result.returncode == 0, result.stdout + result.stderr
        assert result.stdout.count('kept both sides') == 2, result.stdout
        log = (repo.root / GP).read_text()
        assert '- main entry' in log and '- topic entry' in log, log
        rows = (repo.root / ROWS).read_text().splitlines()
        assert rows == ['# header', 'keep\tx', 'main-new\tx', 'topic-new\tx'], rows
        assert repo.git('status', '--porcelain').stdout == ''
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1443: a two-branch stack, each appending to the log, rebased bottom-up.
        repo = union_scenario(tmp, stack=True)
        result = repo.run(HELPER, '--onto', 'main', '--stack', 'topic', 'topic2')
        assert result.returncode == 0, result.stdout + result.stderr
        assert repo.git('rev-parse', '--abbrev-ref', 'HEAD').stdout.strip() == 'topic2'
        for ancestor in ('main', 'topic'):
            assert repo.git('merge-base', '--is-ancestor', ancestor, 'topic2',
                            check=False).returncode == 0, ancestor
        log = (repo.root / GP).read_text()
        assert all(e in log for e in ('- main entry', '- topic entry', '- topic2 entry')), log
        assert len(repo.git('log', '--format=%s', 'main..topic2').stdout.split('\n')) == 3
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1900: a stack stopped at a mixed conflict resumes after the hand fix.
        repo = scenario(tmp, mixed=True)
        repo.git('switch', '-q', '-c', 'topic2')
        repo.write('kernel/c.tkb', 'c1\n')
        repo.commit('topic2 work', review='topic2 review')
        repo.git('switch', '-q', 'topic')
        refused = repo.run(HELPER, '--continue')
        assert refused.returncode == 2 and 'nothing to resume' in refused.stderr, refused.stderr
        result = repo.run(HELPER, '--onto', 'main', '--stack', 'topic', 'topic2')
        assert result.returncode == 4, result.stdout + result.stderr
        assert 'resume with' in result.stderr, result.stderr
        again = repo.run(HELPER, '--continue')
        assert again.returncode == 4 and 'docs/notes.md' in again.stderr, again.stdout + again.stderr
        repo.write('docs/notes.md', 'resolved\n')
        repo.git('add', 'docs/notes.md')
        result = repo.run(HELPER, '--continue')
        assert result.returncode == 0, result.stdout + result.stderr
        assert 're-recorded' in result.stdout and 'topic2 rebased' in result.stdout, result.stdout
        assert repo.git('rev-parse', '--abbrev-ref', 'HEAD').stdout.strip() == 'topic2'
        assert repo.git('status', '--porcelain').stdout == ''
        for ancestor in ('main', 'topic'):
            assert repo.git('merge-base', '--is-ancestor', ancestor, 'topic2',
                            check=False).returncode == 0, ancestor
        for base, head in (('main', 'topic'), ('topic', 'topic2')):
            check = repo.run(CHECK, '--base', base, '--head', head)
            assert check.returncode == 0, (base, head, check.stdout + check.stderr)
        assert repo.git('show', 'topic:docs/notes.md').stdout == 'resolved\n'
        assert repo.run(HELPER, '--continue').returncode == 2, 'state must be cleared'
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1922: a stack stop that recorded no state (an older helper copy, as
        # a worker's branch carries it, or a plain git rebase) still resumes:
        # from git's rebase-merge dir, with the stack rest named by --stack.
        repo = scenario(tmp, mixed=True)
        repo.git('switch', '-q', '-c', 'topic2')
        repo.write('kernel/c.tkb', 'c1\n')
        repo.commit('topic2 work', review='topic2 review')
        repo.git('switch', '-q', 'main')
        repo.write('docs/notes.md', 'main2\n')
        repo.git('commit', '-q', '-a', '-m', 'main notes again')
        repo.git('switch', '-q', 'topic')
        old_topic = repo.git('rev-parse', 'topic').stdout.strip()
        stopped = repo.git('rebase', '--rebase-merges', 'main', check=False)
        assert stopped.returncode != 0, stopped.stdout
        refused = repo.run(HELPER, '--continue', '--stack', 'topic2')
        assert refused.returncode == 4 and 'docs/notes.md' in refused.stderr, \
            refused.stdout + refused.stderr
        repo.write('docs/notes.md', 'resolved\n')
        repo.git('add', 'docs/notes.md')
        result = repo.run(HELPER, '--continue')  # state recorded by the refusal above
        assert result.returncode == 0, result.stdout + result.stderr
        assert 'topic2 rebased' in result.stdout, result.stdout
        assert repo.git('rev-parse', '--abbrev-ref', 'HEAD').stdout.strip() == 'topic2'
        assert repo.git('status', '--porcelain').stdout == ''
        for base, head in (('main', 'topic'), ('topic', 'topic2')):
            assert repo.git('merge-base', '--is-ancestor', base, head,
                            check=False).returncode == 0, (base, head)
            check = repo.run(CHECK, '--base', base, '--head', head)
            assert check.returncode == 0, (base, head, check.stdout + check.stderr)
        assert old_topic not in repo.git('rev-list', 'topic2').stdout
        subjects = repo.git('log', '--format=%s', 'topic..topic2').stdout.splitlines()
        assert subjects[0].startswith('Space checkpoint: re-recorded'), subjects
        cases += 1
    with tempfile.TemporaryDirectory(prefix='takibi-ckpt-rebase-') as tmp:
        # #1922: the stop is mid-stack (topic2), and its state file is lost.
        repo = scenario(tmp)
        repo.git('switch', '-q', '-c', 'topic2')
        repo.write('docs/notes.md', 'topic2\n')
        repo.write('kernel/c.tkb', 'c1\n')
        repo.commit('topic2 work', review='topic2 review')
        repo.git('switch', '-q', 'main')
        repo.write('docs/notes.md', 'main\n')
        repo.git('commit', '-q', '-a', '-m', 'main notes')
        repo.git('switch', '-q', 'topic')
        result = repo.run(HELPER, '--onto', 'main', '--stack', 'topic', 'topic2')
        assert result.returncode == 4 and 'stack stopped at topic2' in result.stderr, result.stderr
        os.remove(repo.git('rev-parse', '--absolute-git-dir').stdout.strip()
                  + '/checkpoint-rebase-state.json')
        repo.write('docs/notes.md', 'resolved\n')
        repo.git('add', 'docs/notes.md')
        result = repo.run(HELPER, '--continue')
        assert result.returncode == 0, result.stdout + result.stderr
        assert 're-recorded' in result.stdout, result.stdout
        assert repo.git('rev-parse', '--abbrev-ref', 'HEAD').stdout.strip() == 'topic2'
        assert repo.git('status', '--porcelain').stdout == ''
        for base, head in (('main', 'topic'), ('topic', 'topic2')):
            check = repo.run(CHECK, '--base', base, '--head', head)
            assert check.returncode == 0, (base, head, check.stdout + check.stderr)
        assert repo.run(HELPER, '--continue').returncode == 2, 'nothing left to resume'
        cases += 1
    report_pass('checkpoint-rebase-controls',
                f'{cases} scripted rebases; checkpoint-only conflict re-records, mixed conflict stops, '
                'stale branch review refused, clean rebase untouched, stamp-only model map '
                'conflict restamps, non-stamp model map conflict stops, a branch ledger entry '
                'is re-appended after upstream\'s or left uncommitted on checker refusal, '
                'a conflicted commit subject starting with # survives, '
                'append-only conflicts keep both sides, '
                'a stack rebases bottom-up, '
                'a stack stopped at a hand conflict resumes with --continue, '
                'a stop with no recorded state resumes from git\'s rebase dir', cases=cases)


MAP = 'kernel/models/README.md'
# Stands in for the real checker: restamps every row with a digest of kernel/.
FAKE_MAP_CHECK = '''import hashlib, pathlib, re, sys
root = pathlib.Path(__file__).resolve().parent.parent
digest = hashlib.sha256(b''.join(p.read_bytes() for p in sorted((root / 'kernel').glob('*.tkb')))).hexdigest()[:12]
readme = root / 'kernel/models/README.md'
if sys.argv[1:2] == ['--restamp']:
    (root / 'kernel/models/function_map_digests.tsv').write_text('kernel_a\\t' + digest + '\\n')
    readme.write_text(re.sub(r'`[0-9a-f]+` \\|$', '`' + digest + '` |', readme.read_text(), flags=re.M))
'''


# The real target builds both kernels' call-graph tables first (#987).
FAKE_MAKEFILE = ('model-map-restamp:\n'
                 '\t@python3 scripts/buildcheck_model_function_map.py --restamp q.tsv r.tsv\n')


def fake_stamp(root):
    import hashlib
    return hashlib.sha256(b''.join(p.read_bytes() for p in sorted((root / 'kernel').glob('*.tkb')))).hexdigest()[:12]


def map_text(stamp_a, stamp_b='bbbb', kept='kept'):
    return ('## M.tla\n\n| Action | Function | Kept | Dropped | Reviewed |\n| --- | --- | --- | --- | --- |\n'
            f'| `A` | `kernel_a` | {kept} | nothing | `{stamp_a}` |\n'
            f'| `B` | `kernel_b` | kept | nothing | `{stamp_b}` |\n')


def map_scenario(tmp, kept=None):
    """Both sides restamp row A in the commit that also rewrites the checkpoint."""
    repo = Repo(Path(tmp))
    repo.write('kernel/a.tkb', 'a0\n')
    repo.write('docs/evidence.tsv', 'measured\n')
    repo.write('scripts/buildcheck_model_function_map.py', FAKE_MAP_CHECK)
    repo.write('Makefile', FAKE_MAKEFILE)
    repo.write(MAP, map_text('aaaa'))
    repo.commit('base', review='base review')
    repo.git('switch', '-q', '-c', 'topic')
    repo.write('kernel/b.tkb', 'b1\n')
    repo.write(MAP, map_text('1111', kept=kept or 'kept'))
    repo.commit('topic work', review='topic review')
    repo.git('switch', '-q', 'main')
    repo.write('kernel/a.tkb', 'a1\n')
    repo.write(MAP, map_text('2222', kept='main kept' if kept else 'kept'))
    repo.commit('main work', review='main review')
    repo.git('switch', '-q', 'topic')
    return repo


GP = 'docs/GLOBAL_PROTECTION.md'
ROWS = 'scripts/global_protection_allowlist.tsv'


def union_scenario(tmp, stack=False):
    """Both sides append to the log and change the row set next to each other."""
    repo = Repo(Path(tmp))
    repo.write('docs/evidence.tsv', 'measured\n')
    repo.write(GP, '# Log\n\n- base entry\n')
    repo.write(ROWS, '# header\ngone-main\tx\nkeep\tx\ngone-topic\tx\n')
    repo.commit('base')
    repo.git('switch', '-q', '-c', 'topic')
    repo.write(GP, '# Log\n\n- base entry\n- topic entry\n')
    repo.write(ROWS, '# header\ngone-main\tx\nkeep\tx\ntopic-new\tx\n')
    repo.commit('topic')
    if stack:
        repo.git('switch', '-q', '-c', 'topic2')
        repo.write(GP, '# Log\n\n- base entry\n- topic entry\n- topic2 entry\n')
        repo.commit('topic2')
    repo.git('switch', '-q', 'main')
    repo.write(GP, '# Log\n\n- base entry\n- main entry\n')
    repo.write(ROWS, '# header\nkeep\tx\ngone-topic\tx\nmain-new\tx\n')
    repo.commit('main')
    repo.git('switch', '-q', 'topic')
    return repo


LEDGER = 'docs/TRUST_LEDGER.json'
# Stands in for scripts/check_trust_ledger.py (#1438): entries are numbered,
# the check refuses a gap, and --append adds the next number with its reasons.
FAKE_LEDGER_CHECK = '''import json, os, pathlib, sys
path = pathlib.Path(__file__).resolve().parent.parent / 'docs/TRUST_LEDGER.json'
data = json.loads(path.read_text())
series = data['series']
if sys.argv[1:2] == ['--append']:
    if os.environ['CHECKPOINT_FIXTURE_REFUSE_APPEND'] == '1':
        sys.exit('fixture ledger checker refused append')
    changes = {}
    args = iter(sys.argv[2:])
    for arg in args:
        if arg == '--reason':
            key, _, text = next(args).partition('=')
            changes[key] = text
    series.append({'n': len(series) + 1, 'changes': changes})
    path.write_text(json.dumps(data, indent=2) + '\\n')
    sys.exit(0)
sys.exit(0 if [e['n'] for e in series] == list(range(1, len(series) + 1)) else 1)
'''


def ledger_text(*entries):
    return json.dumps({'series': [dict(n=n, changes=c) for n, c in entries]}, indent=2) + '\n'


def ledger_scenario(tmp, *, refuse_append=False, subject='topic ledger'):
    """Both sides append entry 2; the branch's must come back as entry 3."""
    repo = Repo(Path(tmp))
    repo.write('kernel/a.tkb', 'a0\n')
    repo.write('docs/evidence.tsv', 'measured\n')
    repo.env['CHECKPOINT_FIXTURE_REFUSE_APPEND'] = str(int(refuse_append))
    repo.write('scripts/check_trust_ledger.py', FAKE_LEDGER_CHECK)
    repo.write(LEDGER, ledger_text((1, {'*': 'first'})))
    repo.commit('base', review='base review')
    repo.git('switch', '-q', '-c', 'topic')
    repo.write('docs/notes.md', 'topic\n')
    repo.write(LEDGER, ledger_text((1, {'*': 'first'}), (2, {'x': 'topic'})))
    repo.commit(subject)
    repo.git('switch', '-q', 'main')
    repo.write(LEDGER, ledger_text((1, {'*': 'first'}), (2, {'y': 'main'})))
    repo.commit('main ledger')
    repo.git('switch', '-q', 'topic')
    return repo


if __name__ == '__main__':
    main()
