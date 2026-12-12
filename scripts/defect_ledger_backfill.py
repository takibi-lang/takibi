#!/usr/bin/env python3
"""One-time, re-runnable backfill of docs/defects.tsv (GitHub issue #1655).

Its input is the private session audits (a directory of Markdown files with
defect tables), so it is not part of any check lane and nothing runs it. It
writes only keyword-classified labels, issue titles (already public), dates
and public ids -- never audit text. Rows come out with classified=auto; the
hand-reviewed sample and rows added later are kept by editing the table, so
re-running overwrites them (merge by hand).

usage: defect_ledger_backfill.py AUDITS_DIR ISSUES_JSON
  ISSUES_JSON: gh issue list --state all --limit 3000 \
      --json number,title,body,createdAt,closedAt,state,stateReason
Run from the repository root; it reads `git log` and docs/.
"""
import glob, json, os, re, sys, pathlib

import subprocess
REPO = pathlib.Path('.')
AUD = pathlib.Path(sys.argv[1])

issues = {i['number']: i for i in json.load(open(sys.argv[2]))}

def found_by_of(n):
    i = issues.get(n)
    if not i:
        return None
    m = re.search(r'Found-by:\s*([a-z-]+)', i['body'] or '')
    return m.group(1) if m else None

FB_MAP = {'debugging': 'review', 'ci': 'test'}
DEFECT_FB = {'type-error', 'compiler-lint', 'runtime-check', 'test', 'qemu', 'hardware', 'review'}

# closing commits
closing = {}
commits_files = {}
cur = None
FILES = subprocess.run(['git', 'log', '--format=%x01%h', '--name-only'], capture_output=True, text=True, check=True).stdout
LOG = subprocess.run(['git', 'log', '--format=%x01%h%x02%ad%x02%B', '--date=short'], capture_output=True, text=True, check=True).stdout
for line in FILES.split('\n'):
    line = line.rstrip('\n')
    if line.startswith('\x01'):
        cur = line[1:]; commits_files[cur] = []
    elif line and cur:
        commits_files[cur].append(line)
for chunk in LOG.split('\x01')[1:]:
    h, date, body = chunk.split('\x02', 2)
    for m in re.finditer(r'\b(?:[Cc]los(?:e|es|ed)|[Ff]ix(?:es|ed)?|[Rr]esolv(?:e|es|ed))\s+#(\d+)', body):
        closing.setdefault(int(m.group(1)), []).append(h)

def clean(s):
    s = s.replace('\t', ' ').replace('|', '/')
    s = s.encode('ascii', 'replace').decode().replace('?', '')
    return re.sub(r'\s+', ' ', s).strip()

def kw(text, table, default):
    for label, pat in table:
        if re.search(pat, text, re.I):
            return label
    return default

CLASS = [
    ('linux_user', r'linux_user'),
    ('model', r'\bmodel|\u30e2\u30c7\u30eb|TLA|PlusCal|Promela'),
    ('compiler', r'compiler|\u30b3\u30f3\u30d1\u30a4\u30e9|lib/|type_inf|codegen|OCaml|lowering|LLVM|typecheck|\u578b\u691c\u67fb'),
    ('docs', r'\bdoc|\u6587\u66f8|\u30b3\u30e1\u30f3\u30c8|comment|AGENTS|SKILL|\.md\b|\u8a18\u8ff0'),
    ('test', r'control|\u5bfe\u7167|\btest|\u30c6\u30b9\u30c8|\blane|\u30ec\u30fc\u30f3|\bview|expectation|harness'),
    ('tooling', r'script|\u30b9\u30af\u30ea\u30d7\u30c8|\bland|checkpoint|Makefile|\bmake\b|\.py\b|\.sh\b|audit'),
    ('hardware', r'RPi5|board|\u30dc\u30fc\u30c9|hardware|FPGA'),
    ('kernel', r'kernel|\u30ab\u30fc\u30cd\u30eb|\.tkb|driver|sched|UART|virtio|ext2|IRQ|\u5272\u308a\u8fbc\u307f'),
]
CAUSE = [
    ('stale text or fixture', r'\u53e4\u3044|stale|\u66f4\u65b0\u3055\u308c\u306a|outdated|\u6b8b\u3063|left over'),
    ('race or ordering', r'race|\u7af6\u5408|\u9806\u5e8f|timing|\u30bf\u30a4\u30df\u30f3\u30b0|interleav|\u4e26\u884c|concurr'),
    ('bound, width or arithmetic', r'overflow|bound|\u7bc4\u56f2|width|\u6841|off-by|\u4e0a\u9650'),
    ('environment or tool state', r'\u74b0\u5883|toolchain|PATH|\block|\u30ed\u30c3\u30af|cache|\u30ad\u30e3\u30c3\u30b7\u30e5|env'),
    ('unchecked assumption', r'\u524d\u63d0|assum|\u60f3\u5b9a|\u4eee\u5b9a|expected'),
    ('missing case or check', r'\u6f0f\u308c|missing|\u6b20|\u629c\u3051|\u672a\u691c\u67fb|no check|\u3057\u306a\u304b\u3063\u305f|\u5fd8\u308c'),
]
RUNG = [
    ('type system', r'\u578b|type system|typestate|witness|compile[- ]time|\u30b3\u30f3\u30d1\u30a4\u30eb\u6642|wont-compile'),
    ('compiler lint', r'lint'),
    ('model check', r'\bmodel|\u30e2\u30c7\u30eb|PlusCal'),
    ('build check', r'check|\u691c\u67fb|buildcheck|script|\u30b9\u30af\u30ea\u30d7\u30c8|control|\u5bfe\u7167|guard'),
    ('test', r'test|\u30c6\u30b9\u30c8|\u56de\u5e30|regression|Alcotest|\bview'),
]

def rung_of(text):
    if re.search(r'^\s*(none|\u306a\u3057|-)\s*$', text, re.I):
        return 'none'
    return kw(text, RUNG, 'none')

rows = []
audited = set()
for f in sorted(AUD.glob('*.md')):
    name = f.stem
    dm = re.match(r'(\d{4}-\d{2}-\d{2})', name)
    if not dm:
        continue
    date = dm.group(1)
    nm = re.search(r'(?:_|-)(\d{3,4})(?!\d)', name[10:])
    primary = int(nm.group(1)) if nm else None
    lines = f.read_text(encoding='utf-8', errors='replace').split('\n')
    i = 0; k = 0
    while i < len(lines):
        if lines[i].startswith('| Defect |'):
            i += 2
            while i < len(lines) and lines[i].startswith('|'):
                c = [x.strip() for x in lines[i].strip().strip('|').split('|')]
                i += 1
                if not c or re.match(r'^(none|\u306a\u3057|-|n/a)\b', c[0], re.I) or not c[0]:
                    continue
                k += 1
                text = ' '.join(c[:2])
                refs = sorted({int(x) for x in re.findall(r'#(\d{2,4})', ' '.join(c)) if int(x) in issues and int(x) not in (952, 955, 1043, 1456)})
                iss = ([primary] if primary else []) + [r for r in refs if r != primary]
                title = issues.get(primary, {}).get('title', '') if primary else ''
                fb = found_by_of(primary) if primary else None
                fb = FB_MAP.get(fb, fb)
                if re.search(r'\u8d64|\bred\b|fail|\u5931\u6557|FAIL|refus|\u843d\u3061', ' '.join(c[:2])):
                    fbv = 'test'
                elif fb in DEFECT_FB:
                    fbv = fb
                else:
                    fbv = 'review'
                cls = kw(text + ' ' + title, CLASS, 'other')
                cause = kw(text, CAUSE, 'unclassified')
                where = f'#{primary}' if primary else 'a session'
                missed = 'no test exercised the path' if re.search(r'\u30c6\u30b9\u30c8\u304c\u306a|no test|\u672a\u691c\u8a3c|exercis|covered', c[1] if len(c) > 1 else '', re.I) else 'not recorded publicly'
                prev = c[3] if len(c) > 3 else ''
                rows.append(dict(date=date, provenance='audit', found_by=fbv, cls=cls,
                    root_cause=f'{cause}; met in {where}',
                    why_missed=missed, rung=rung_of(prev),
                    why_not_higher='backfill: classified from the audit, reason not public',
                    issues=','.join(f'#{n}' for n in iss) or '-',
                    commits=(','.join(closing.get(primary, [])[:3]) if primary else '') or '-',
                    audit=f'{name}:{k}'))
                if primary:
                    audited.add(primary)
        else:
            i += 1

def rung_from_files(fs):
    if any(p.startswith('kernel/models/') for p in fs): return 'model check'
    if any(re.match(r'scripts/(check|buildcheck|slowcheck)_', p) for p in fs): return 'build check'
    if any(p.startswith(('test/', 'linux_user/test', 'kernel/tests', 'kernel/views')) or '/test' in p for p in fs): return 'test'
    return 'none'

for n, i in sorted(issues.items()):
    if i['state'] != 'CLOSED' or i.get('stateReason') != 'COMPLETED' or n in audited:
        continue
    fb = FB_MAP.get(found_by_of(n), found_by_of(n))
    if fb not in DEFECT_FB:
        continue
    cs = closing.get(n, [])
    fs = [p for h in cs for p in commits_files.get(h, [])]
    rows.append(dict(date=i['closedAt'][:10], provenance='issue+commit', found_by=fb,
        cls=kw(i['title'], CLASS, 'other'), root_cause=clean(i['title'])[:160],
        why_missed='not recorded (reconstructed from the issue)', rung=rung_from_files(fs) if cs else 'none',
        why_not_higher='backfill: rung read from the closing commit\'s files',
        issues=f'#{n}', commits=','.join(cs[:3]) or '-', audit='-'))

# known intermittents (open)
ki = (REPO / 'docs/KNOWN_INTERMITTENTS.md').read_text()
for m in re.finditer(r'^\| `([^`]+)` \| .*\| #(\d+) \| (\d{4}-\d{2}-\d{2}) \|$', ki, re.M):
    n = int(m.group(2))
    rows.append(dict(date=m.group(3), provenance='intermittent', found_by='test', cls='kernel',
        root_cause=clean('open intermittent: ' + m.group(1))[:160], why_missed='intermittent; cause not yet known',
        rung='none', why_not_higher='cause not yet known', issues=f'#{n}', commits='-', audit='-'))

for f in sorted((REPO / 'docs/wont-compile').glob('0*.md')):
    t = f.read_text()
    title = re.search(r'^# \d+\. (.*)$', t, re.M).group(1)
    intro = re.search(r'\| Introduced \| (\d{4}-\d{2}-\d{2})([^|]*)\|', t)
    cm = re.findall(r'`([0-9a-f]{8})`', intro.group(2)); im = re.findall(r'#(\d+)', intro.group(2))
    rows.append(dict(date=intro.group(1), provenance='wont-compile', found_by='design', cls='compiler',
        root_cause=clean(f'class: {title} (catalog {f.stem[:4]})'), why_missed='class entry, not one defect',
        rung='type system', why_not_higher='highest rung', issues=','.join('#'+x for x in im) or '-',
        commits=','.join(cm) or '-', audit='-'))

order = {'issue+commit': 0, 'wont-compile': 1, 'audit': 2, 'intermittent': 3}
rows.sort(key=lambda r: (r['date'], order[r['provenance']]))
cols = ['id', 'date', 'provenance', 'found_by', 'class', 'root_cause', 'why_missed', 'rung', 'why_not_higher', 'issues', 'commits', 'audit', 'classified', 'auto_label', 'duplicate_of']
for r in rows:
    r['classified'] = 'auto' if r['provenance'] in ('audit', 'issue+commit') else 'reviewed'
    r['auto_label'] = '-'
    r['duplicate_of'] = '-'
out = ['\t'.join(cols)]
for n, r in enumerate(rows, 1):
    r['id'] = f'D{n:04d}'
    out.append('\t'.join((r['id'] if c == 'id' else clean(r['cls' if c == 'class' else c])) for c in cols))
(REPO / 'docs/defects.tsv').write_text('\n'.join(out) + '\n', encoding='ascii')
import collections
print(len(rows), collections.Counter(r['provenance'] for r in rows))
