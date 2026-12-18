#!/usr/bin/env python3
"""Summarize a worktree's worker lane receipts (GitHub issue #1854).

Reads the directory the Makefile keeps for top-level makes outside an
aggregate (_build/worker-lane-timing by default, or the directories given):
the per-lane JSONL receipts scripts/lane_timing.sh writes, and the
vcpu-lease.waits and land-lock.waits records scripts/vcpu_lease.sh writes.
A wait is charged to the receipt whose [start, finish] contains its start.
Prints one row per run and a per-lane total:

  lane  start(UTC)  wall  cpu  land-wait  vcpu-wait  run(= wall - waits)  status

`--json` prints the rows as JSON lines for posting or comparing.
"""
import argparse
import json
import pathlib
import sys
import time


def load(directory):
    receipts, waits = [], []
    for path in sorted(directory.glob('*.jsonl')):
        for line in path.read_text(errors='replace').splitlines():
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if 'start' in record and 'finish' in record:
                receipts.append(record)
    for name, kind in (('land-lock.waits', 'land'), ('vcpu-lease.waits', 'vcpu')):
        path = directory / name
        if not path.exists():
            continue
        for line in path.read_text(errors='replace').splitlines():
            try:
                record = json.loads(line)
            except ValueError:
                continue
            end = record.get('ended', record.get('granted'))
            if isinstance(record.get('wait_start'), (int, float)) and isinstance(end, (int, float)):
                waits.append((kind, record['wait_start'], end))
    return receipts, waits


def rows(receipts, waits):
    out = []
    for r in sorted(receipts, key=lambda r: r['start']):
        inside = [(k, s, e) for k, s, e in waits if r['start'] <= s <= r['finish']]
        land = sum(e - s for k, s, e in inside if k == 'land')
        # vCPU waits of concurrent guests overlap; charge their union.
        spans = sorted((s, e) for k, s, e in inside if k == 'vcpu')
        vcpu, cur = 0.0, None
        for s, e in spans:
            if cur and s <= cur[1]:
                cur = (cur[0], max(cur[1], e))
            else:
                if cur:
                    vcpu += cur[1] - cur[0]
                cur = (s, e)
        if cur:
            vcpu += cur[1] - cur[0]
        wall = r['finish'] - r['start']
        out.append({'lane': r['lane'], 'start': r['start'], 'wall': round(wall, 1),
                    'cpu': r.get('cpu'), 'land_wait': round(land, 1),
                    'vcpu_wait': round(vcpu, 1), 'run': round(max(0.0, wall - land - vcpu), 1),
                    'status': r.get('status')})
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('dirs', nargs='*', default=['_build/worker-lane-timing'])
    parser.add_argument('--json', action='store_true')
    args = parser.parse_args(argv)
    receipts, waits = [], []
    for d in args.dirs:
        got = load(pathlib.Path(d))
        receipts += got[0]
        waits += got[1]
    table = rows(receipts, waits)
    if not table:
        print('summarize_worker_lanes: no receipts in ' + ', '.join(args.dirs), file=sys.stderr)
        return 1
    if args.json:
        for row in table:
            print(json.dumps(row, sort_keys=True))
        return 0
    print(f"{'lane':40} {'start(UTC)':16} {'wall':>7} {'cpu':>7} {'land':>7} {'vcpu':>7} {'run':>7} st")
    for row in table:
        cpu = '-' if row['cpu'] is None else f"{row['cpu']:.0f}"
        print(f"{row['lane'][:40]:40} {time.strftime('%m-%d %H:%M', time.gmtime(row['start'])):16} "
              f"{row['wall']:7.0f} {cpu:>7} {row['land_wait']:7.0f} {row['vcpu_wait']:7.0f} "
              f"{row['run']:7.0f} {row['status']}")
    totals = {}
    for row in table:
        t = totals.setdefault(row['lane'], [0, 0.0, 0.0, 0.0, 0.0])
        t[0] += 1
        t[1] += row['wall']
        t[2] += row['land_wait']
        t[3] += row['vcpu_wait']
        t[4] += row['run']
    print('\nper lane: runs, wall, land wait, vcpu wait, run (seconds)')
    for lane, (n, wall, land, vcpu, run) in sorted(totals.items(), key=lambda kv: -kv[1][1]):
        print(f'{lane[:40]:40} {n:4d} {wall:8.0f} {land:8.0f} {vcpu:8.0f} {run:8.0f}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
