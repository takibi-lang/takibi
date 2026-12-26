#!/usr/bin/env python3
"""Re-record a rebased branch's defect-ledger rows (GitHub issue #1852).

Two branches written in parallel both take the next free D id, and each row
cites the branch's own commits, whose hashes a rebase rewrites. Until #1852
the land fixed both by hand. scripts/checkpoint_rebase.py calls relog()
after each branch's rebase (a plain land and every member of a queue
stack), and takes upstream's side of a docs/defects.tsv or docs/DEFECTS.md
conflict so that this step can rebuild them:

- the rebased table is upstream's rows, with the rows the branch edited
  replaced by the branch's version, then the rows the branch added;
- when an added row's id is not above upstream's highest, every added row
  is renumbered from upstream's highest + 1, in the branch's order, and
  each renumbered id is rewritten in the lines the branch itself added to
  other files (a comment or a document naming the row) and in the text of
  the branch's own rows (#2566); upstream's own lines are never touched,
  since there the same id names upstream's row;
- a row the branch removed is removed from upstream's too (#1895);
- an added row that upstream already holds (every column but id, date and
  commits equal, whatever ids the text names, since a relog rewrites those
  too: an earlier stack entry's row, #1895) is dropped, and its
  id is rewritten to upstream's in the branch's own lines;
- a cited commit that the rebase rewrote (old_base..orig) is replaced by its
  rebased commit, matched by author date and subject, at the same length;
- an added row dated before the row above it takes that row's date, since
  the ledger is in date order; the commit message names every change;
- docs/DEFECTS.md is regenerated with `check_defect_ledger.py --write`.

Nothing is renumbered when nothing collides, and a branch without ledger
rows is left alone. The result is one commit; scripts/land.sh then runs
langcheck (which runs check_defect_ledger.py) and the full check on it.
"""
import re
import subprocess
import sys

TABLE = 'docs/defects.tsv'
DOC = 'docs/DEFECTS.md'
CHECK = 'scripts/check_defect_ledger.py'
ID = re.compile(r'^D(\d{4})$')
# Git abbreviates a hash to 7 digits or more; a shorter word is not one (#2473).
HASH = re.compile(r'[0-9a-f]{7,40}')
NAMED = re.compile(r'\bD\d{4}\b')


def git(*args, check=True, env=None):
    result = subprocess.run(['git', *args], text=True, capture_output=True, env=env)
    if check and result.returncode != 0:
        raise SystemExit(f'defect_rebase: git {" ".join(args)} failed:\n{result.stderr}')
    return result


def lines_at(rev):
    shown = git('show', f'{rev}:{TABLE}', check=False)
    return shown.stdout.splitlines() if shown.returncode == 0 else None


def row_id(line):
    return line.split('\t', 1)[0]


def commit_map(old_base, orig, upstream, head):
    """old full hash -> new full hash, by (author date, subject).

    The new side is old_base..head, not upstream..head (#1852, third queue
    run): a branch stacked on an earlier queue entry cites that entry's
    commits, which the queue rebased into upstream, so their rebased copies
    are in upstream, not in this branch's own range."""
    def listed(span):
        text = git('log', '--format=%H%x00%at%x00%s', span).stdout
        return [line.split('\x00') for line in text.splitlines() if line]
    new = {}
    for sha, at, subject in reversed(listed(f'{old_base}..{head}')):
        new[(at, subject)] = sha  # newest copy wins: this branch's own over upstream's
    return {sha: new[(at, subject)] for sha, at, subject in listed(f'{old_base}..{orig}')
            if (at, subject) in new}


def remap_commits(cell, mapping):
    if cell == '-':
        return cell
    out = []
    for token in cell.split(','):
        found = [new for old, new in mapping.items()
                 if HASH.fullmatch(token) and old.startswith(token)]
        out.append(found[0][:len(token)] if len(found) == 1 else token)
    return ','.join(out)


def added_lines(upstream, head):
    """path -> set of 1-based line numbers the branch added (upstream..head)."""
    diff = git('diff', '-U0', '--no-renames', upstream, head).stdout
    added, path = {}, None
    for line in diff.splitlines():
        if line.startswith('+++ '):
            path = line[6:] if line.startswith('+++ b/') else None
        elif line.startswith('@@') and path:
            match = re.match(r'@@ -\S+ \+(\d+)(?:,(\d+))? @@', line)
            start, count = int(match.group(1)), int(match.group(2) or '1')
            added.setdefault(path, set()).update(range(start, start + count))
    return added


def rewrite_references(renamed, upstream, head):
    """Rewrite renumbered ids in the branch's own added lines; return paths changed."""
    if not renamed:
        return []
    pattern = re.compile(r'\b(' + '|'.join(re.escape(old) for old in renamed) + r')\b')
    changed = []
    for path, numbers in sorted(added_lines(upstream, head).items()):
        if path in (TABLE, DOC):
            continue
        try:
            with open(path, encoding='utf-8') as handle:
                text = handle.read()
        except (OSError, UnicodeDecodeError):
            continue
        lines = text.split('\n')
        touched = False
        for number in numbers:
            if number - 1 < len(lines):
                new = pattern.sub(lambda m: renamed[m.group(1)], lines[number - 1])
                touched |= new != lines[number - 1]
                lines[number - 1] = new
        if touched:
            with open(path, 'w', encoding='utf-8') as handle:
                handle.write('\n'.join(lines))
            changed.append(path)
    return changed


# The columns a relog rewrites in a row it re-appends, so a copy of a landed
# row differs from it only there (check_defect_ledger.py refuses such a copy).
TWIN_IGNORED = ('id', 'date', 'commits', 'duplicate_of')


def twin_key(line, kept):
    cells = line.split('\t')
    return tuple(NAMED.sub('D#', cells[i]) if i < len(cells) else None for i in kept)


def rebuild(base, mine, upstream_rows, mapping):
    """The rebased table's lines, the {old: new} id renames, and notes."""
    base_set = set(base)
    base_ids = {row_id(line) for line in base}
    branch = [line for line in mine[1:] if line not in base_set]
    edited = {row_id(line): line for line in branch if row_id(line) in base_ids}
    added = [line for line in branch if row_id(line) not in base_ids]
    # #1895: a row the branch removed stays removed (ids leave gaps, #1658).
    removed = base_ids - {row_id(line) for line in mine}
    out = [edited.get(row_id(line), line) for line in upstream_rows
           if row_id(line) not in removed]
    # #1895: a branch stacked on an earlier queue entry but cut from an older
    # base counts that entry's rows as its own, and upstream already holds
    # them (renumbered, commits remapped); appending them again made copies.
    # Such a row is dropped and its id renamed to upstream's.
    columns = upstream_rows[0].split('\t')
    kept = [i for i, name in enumerate(columns) if name not in TWIN_IGNORED]
    landed = {}
    if kept:
        for line in out[1:]:
            landed.setdefault(twin_key(line, kept), row_id(line))
    renamed, notes = {}, []
    fresh = []
    for line in added:
        twin = landed.get(twin_key(line, kept)) if kept else None
        if twin is None:
            fresh.append(line)
            continue
        notes.append(f'{row_id(line)} already landed as {twin}; dropped')
        if twin != row_id(line):
            renamed[row_id(line)] = twin
    added = fresh
    top = max((int(m.group(1)) for m in (ID.match(row_id(line)) for line in out[1:]) if m),
              default=0)
    renumber = any(int(ID.match(row_id(line)).group(1)) <= top
                   for line in added if ID.match(row_id(line)))
    for offset, line in enumerate(added, 1):
        cells = line.split('\t')
        if renumber:
            new_id = f'D{top + offset:04d}'
            if new_id != cells[0]:
                renamed[cells[0]] = new_id
                notes.append(f'{cells[0]} -> {new_id}')
            cells[0] = new_id
        last_date = out[-1].split('\t')[1] if len(out) > 1 else ''
        if len(cells) > 1 and cells[1] < last_date:
            notes.append(f'{cells[0]} dated {last_date} (was {cells[1]}, before the row above)')
            cells[1] = last_date
        out.append('\t'.join(cells))
    if renamed:
        # The branch's own rows may name one of its renumbered ids, in
        # duplicate_of (D3745) or in their text (#2566).
        held = set(upstream_rows)
        for index, line in enumerate(out[1:], 1):
            if line in held:
                continue
            cells = line.split('\t')
            for at in range(1, len(cells)):
                fixed = NAMED.sub(lambda m: renamed.get(m.group(0), m.group(0)), cells[at])
                if fixed != cells[at]:
                    name = columns[at] if at < len(columns) else f'column {at + 1}'
                    was = [old for old in NAMED.findall(cells[at]) if old in renamed]
                    notes.append(f'{cells[0]} {name} ' + ', '.join(
                        f'{old} -> {renamed[old]}' for old in dict.fromkeys(was)))
                    cells[at] = fixed
            out[index] = '\t'.join(cells)
    if 'commits' in columns:
        at = columns.index('commits')
        for index, line in enumerate(out[1:], 1):
            if line in upstream_rows:
                continue
            cells = line.split('\t')
            if len(cells) > at:
                fixed = remap_commits(cells[at], mapping)
                if fixed != cells[at]:
                    notes.append(f'{cells[0]} commits {cells[at]} -> {fixed}')
                    cells[at] = fixed
                    out[index] = '\t'.join(cells)
    return out, renamed, notes


def relog(orig, old_base, upstream, env=None):
    """Rebuild the rebased ledger and commit it; False when the result does not write."""
    mine, base, ups = lines_at(orig), lines_at(old_base), lines_at(upstream)
    if mine is None or base is None or ups is None or mine == base:
        return True
    head = git('rev-parse', 'HEAD').stdout.strip()
    mapping = commit_map(old_base, orig, upstream, head)
    rows, renamed, notes = rebuild(base, mine, ups, mapping)
    text = '\n'.join(rows) + '\n'
    current = git('show', f'HEAD:{TABLE}', check=False).stdout
    paths = rewrite_references(renamed, upstream, head)
    if text == current and not paths:
        subprocess.run([sys.executable, CHECK, '--write'], text=True, capture_output=True)
        if git('diff', '--quiet', '--', DOC, check=False).returncode == 0:
            return True
        notes.append(f'{DOC} regenerated')
    with open(TABLE, 'w', encoding='ascii') as handle:
        handle.write(text)
    subprocess.run([sys.executable, CHECK, '--write'], text=True, capture_output=True)
    git('add', '--', TABLE, DOC, *paths)
    if git('diff', '--cached', '--quiet', check=False).returncode == 0:
        return True
    body = ('Written by scripts/defect_rebase.py (#1852): the branch\'s rows were re-recorded '
            'on the rebased tree. ' + ('; '.join(notes) if notes else 'Order restored.'))
    git('commit', '--quiet', '-m', f'Defect ledger: re-recorded after rebase onto {upstream[:8]}',
        '-m', body, env=env)
    print(f'defect_rebase: re-recorded {TABLE} at '
          f'{git("rev-parse", "--short", "HEAD").stdout.strip()}: {"; ".join(notes) or "order"}')
    return True
