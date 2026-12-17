#!/usr/bin/env python3
"""Every hold in the shared armed race kernel runs only when selected (#1802).

scripts/build_qemu_race_window.py --shared builds one armed overlay for the
windows in SHARED_ARMED. Each window's spin and prepared text is inserted
inside `if (race_window_selected(K))`, K being that window's own word value,
so an image with no window selected runs none of them and an image with one
selected runs only that one. This checks the edits the builder makes, from
the tracked builder alone: every inserted line sits inside its own window's
guard, the values are distinct, and the insertion is the window's whole armed
text. Planted controls: an ungated insertion and a guard naming another
window are refused.
"""

from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_qemu_race_window as b  # noqa: E402
from pass_line import report_pass  # noqa: E402


def shared_edits(gate=b.gate):
    """(window, index, inserted texts) of every shared armed edit."""
    out = []
    for name in b.SHARED_ARMED:
        window = b.WINDOWS[name]
        index = b.shared_index(name)
        pieces = []
        for _, before, after in window.get("prepare", []):
            at = after.find(before)
            pieces += [after[:at], after[at + len(before):]]
        if window["spin"] is not None:
            _, _, peer_only = window["spin"]
            pieces.append(b.spin(name, peer_only))
        out.append((name, index, [gate(p, index) for p in pieces if p.strip()]))
    return out


def problems(edits):
    errors = []
    indices = [index for _, index, _ in edits]
    if len(set(indices)) != len(indices) or 0 in indices:
        errors.append("two shared windows share a word value, or one is 0")
    for name, index, texts in edits:
        if not texts:
            errors.append(f"{name}: no armed text to gate")
        for text in texts:
            lines = text.splitlines()
            guard = f"if (race_window_selected({index})) {{"
            if not lines or lines[0].strip() != guard or lines[-1].strip() != "}":
                errors.append(f"{name}: an inserted text is not inside {guard}")
    return errors


def main() -> int:
    edits = shared_edits()
    errors = problems(edits)
    ungated = shared_edits(gate=lambda text, index: text)
    if not problems(ungated):
        errors.append("control: an ungated insertion was accepted")
    wrong = shared_edits(gate=lambda text, index: b.gate(text, index % len(b.SHARED_ARMED) + 1))
    if not problems(wrong):
        errors.append("control: a guard naming another window was accepted")
    if errors:
        for error in errors:
            print(f"ERROR race-window-shared: {error}", file=sys.stderr)
        print("FAIL race-window-shared", file=sys.stderr)
        return 1
    report_pass("race-window-shared",
                "every hold of the shared armed kernel runs only under its own "
                "window's word; an ungated insertion and a wrong guard are refused",
                windows=len(edits),
                insertions=sum(len(texts) for _, _, texts in edits))
    return 0


if __name__ == "__main__":
    sys.exit(main())
