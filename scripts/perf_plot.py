#!/usr/bin/env python3
"""Plot the weekly docs/perf/ series on demand, outside the tree (#1158).

Writes one self-contained SVG of small multiples -- one panel per figure
(each program's median wall time and rate, and each kernel section size) --
as percent change against the first record, with optional milestone markers
(`--milestone COMMIT=LABEL`, repeatable). Plots are not committed
(maintainer, 2026-12-09), so the output path must lie outside the
repository. Standard library only.

    python3 scripts/perf_plot.py --out /tmp/perf.svg [--platform rpi5]
"""

import argparse
import html
import pathlib
import sys

import perf_records as pr

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
PANEL_W, PANEL_H, COLUMNS, PAD = 260, 150, 4, 36


def series(rows):
    """{panel title: [(index, value or None)]}, in a stable order."""
    panels = {}
    for index, row in enumerate(rows):
        for name in pr.PROGRAMS:
            program = row["programs"].get(name, {})
            for metric in ("host_seconds", "ops_per_real_second", "reported_seconds"):
                value = program.get(metric, {}).get("median")
                panels.setdefault(f"{name} {metric}", []).append((index, value))
        space = row["kernel"].get("space") or {}
        for key in pr.SPACE_KEYS:
            panels.setdefault(f"space {key}", []).append((index, space.get(key)))
    return {title: points for title, points in panels.items()
            if any(value is not None for _, value in points)}


def percent(points):
    base = next((value for _, value in points if value), None)
    return [(index, None if value is None or not base else 100.0 * (value - base) / base)
            for index, value in points]


def panel_svg(title, points, count, markers, x0, y0, breaks=()):
    values = [value for _, value in points if value is not None]
    top = max([5.0] + [abs(value) for value in values])
    def px(index):
        return x0 + PAD + (PANEL_W - 2 * PAD) * (index / max(1, count - 1))
    def py(value):
        return y0 + PANEL_H / 2 - (PANEL_H / 2 - PAD / 2) * value / top
    out = [f'<rect x="{x0}" y="{y0}" width="{PANEL_W}" height="{PANEL_H}" '
           'fill="none" stroke="#ccc"/>',
           f'<text x="{x0 + 6}" y="{y0 + 14}" font-size="11">{html.escape(title)}</text>',
           f'<text x="{x0 + 6}" y="{y0 + PANEL_H - 6}" font-size="9" fill="#666">'
           f'+/-{top:.1f}% vs first</text>',
           f'<line x1="{px(0)}" x2="{px(count - 1)}" y1="{py(0)}" y2="{py(0)}" '
           'stroke="#999" stroke-dasharray="2,2"/>']
    for index, label in markers:
        out.append(f'<line x1="{px(index)}" x2="{px(index)}" y1="{y0 + 18}" '
                   f'y2="{y0 + PANEL_H - 14}" stroke="#c60"/>'
                   f'<title>{html.escape(label)}</title>')
    for segment in segments(points, breaks):
        line = [f"{px(i):.1f},{py(v):.1f}" for i, v in segment if v is not None]
        if line:
            out.append(f'<polyline points="{" ".join(line)}" fill="none" stroke="#24c"/>')
            out += [f'<circle cx="{xy.split(",")[0]}" cy="{xy.split(",")[1]}" r="2" '
                    'fill="#24c"/>' for xy in line]
    return out


def image_breaks(rows):
    """[(index, label)] where the measured image changes (#1799)."""
    out = []
    for index, row in enumerate(rows):
        image = pr.record_image(row)
        if index and image != pr.record_image(rows[index - 1]):
            out.append((index, f"image: {image}"))
    return out


def segments(points, breaks):
    """points split at each break, so no line joins two images."""
    cuts = sorted(index for index, _ in breaks)
    out, current = [], []
    for index, value in points:
        if cuts and index >= cuts[0]:
            while cuts and index >= cuts[0]:
                cuts.pop(0)
            out.append(current)
            current = []
        current.append((index, value))
    return out + [current]


def render(rows, markers):
    panels = series(rows)
    count = len(rows)
    breaks = image_breaks(rows)
    markers = list(markers) + breaks
    lines = max(1, -(-len(panels) // COLUMNS))
    body = []
    for slot, (title, points) in enumerate(panels.items()):
        body += panel_svg(title, percent(points), count, markers,
                          (slot % COLUMNS) * PANEL_W, 20 + (slot // COLUMNS) * PANEL_H,
                          breaks)
    first, last = rows[0]["date"][:10], rows[-1]["date"][:10]
    head = (f'<svg xmlns="http://www.w3.org/2000/svg" width="{COLUMNS * PANEL_W}" '
            f'height="{20 + lines * PANEL_H}" font-family="sans-serif">'
            f'<text x="4" y="14" font-size="12">{html.escape(rows[0]["platform"])}: '
            f'{count} records, {first} to {last}; median, % change vs the first</text>')
    return head + "".join(body) + "</svg>\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--platform", choices=pr.PLATFORMS, default="rpi5")
    parser.add_argument("--out", required=True, help="SVG path outside the repository")
    parser.add_argument("--milestone", action="append", default=[],
                        help="COMMIT=LABEL; a marker at that commit's first record")
    parser.add_argument("--include-failed", action="store_true")
    args = parser.parse_args()
    out = pathlib.Path(args.out).resolve()
    if out.is_relative_to(REPO_ROOT):
        parser.error("plots are not committed; write them outside the repository")
    rows, problems = pr.read_records(REPO_ROOT / pr.PERF_DIR)
    for problem in problems:
        print(f"perf-plot: skipped {problem}", file=sys.stderr)
    rows = [row for row in rows if row["platform"] == args.platform
            and (args.include_failed or row["status"] == "ok")]
    rows.sort(key=lambda row: row["date"])
    if not rows:
        parser.exit(1, f"perf-plot: no {args.platform} record to plot\n")
    markers = []
    for item in args.milestone:
        commit, _, label = item.partition("=")
        index = next((i for i, row in enumerate(rows)
                      if row["commit"].startswith(commit)), None)
        if index is None:
            print(f"perf-plot: milestone {commit} has no record", file=sys.stderr)
        else:
            markers.append((index, label or commit))
    out.write_text(render(rows, markers), encoding="ascii")
    print(f"perf-plot: {len(rows)} records -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
