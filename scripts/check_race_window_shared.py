#!/usr/bin/env python3
"""Every hold in the shared armed race kernel runs only when selected (#1802).

scripts/build_qemu_race_window.py --shared builds one armed overlay for the
windows in SHARED_ARMED. Each window's spin and prepared text is inserted
inside `if (race_window_selected(K))`, K being that window's own bit of the
word (slice 5: the word is a bitmask, so one boot may arm several windows),
so an image with no window selected runs none of them and each selected
window runs only its own. This checks the edits the builder makes, from the
tracked builder alone: every inserted line sits inside its own window's
guard, the bits are distinct single bits clear of REVERTED_CONTROL_NONE,
every window's armed text records its own hold and no other's, and the
insertion is the window's whole armed text. Planted controls: an ungated
insertion, a guard naming another window and a hold left unrecorded are
refused.

--holds UART WINDOWS checks a combined armed boot's UART capture: every
window of the comma list WINDOWS reported "race-window NAME: armed hold ran".
Its control (a capture missing one window's line, and one that says "never
ran") is part of the static run.
"""

from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_qemu_race_window as b  # noqa: E402
from pass_line import report_pass  # noqa: E402


NONE = 0x18020000


def shared_edits(gate=b.gate):
    """(window, bit, inserted texts) of every shared armed edit."""
    out = []
    for name in b.SHARED_ARMED:
        window = b.WINDOWS[name]
        index = b.shared_bit(name)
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
    if len(set(indices)) != len(indices) or any(
            i <= 0 or i & (i - 1) or i & NONE for i in indices):
        errors.append("two shared windows share a bit, or one is not a single "
                      "bit clear of REVERTED_CONTROL_NONE")
    for name, index, texts in edits:
        if not texts:
            errors.append(f"{name}: no armed text to gate")
        records = set(re.findall(r"race_window_held_(\d+), 1\)", "".join(texts)))
        if records != {str(index)}:
            errors.append(f"{name}: its armed text records holds {sorted(records)}, "
                          f"not its own {index} alone")
        for text in texts:
            lines = text.splitlines()
            guard = f"if (race_window_selected({index})) {{"
            if not lines or lines[0].strip() != guard or lines[-1].strip() != "}":
                errors.append(f"{name}: an inserted text is not inside {guard}")
    return errors


def hold_problems(uart: str, windows):
    errors = []
    for name in windows:
        if name not in b.SHARED_ARMED:
            errors.append(f"{name} is not a shared armed window")
        elif not re.search("^" + re.escape(b.HELD_LINE.format(name=name)) + "$",
                           uart, re.M):
            errors.append(f"{name}: no '{b.HELD_LINE.format(name=name)}' line")
    return errors


def holds(uart_path: str, windows: str) -> int:
    uart = Path(uart_path).read_text(encoding="utf-8", errors="replace")
    errors = hold_problems(uart, windows.split(","))
    for error in errors:
        print(f"ERROR race-window-holds: {error}", file=sys.stderr)
    if errors:
        print("FAIL race-window-holds", file=sys.stderr)
        return 1
    report_pass("race-window-holds", "every window armed in this boot held",
                windows=len(windows.split(",")))
    return 0


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--holds":
        return holds(sys.argv[2], sys.argv[3])
    edits = shared_edits()
    errors = problems(edits)
    ungated = shared_edits(gate=lambda text, index: text)
    if not problems(ungated):
        errors.append("control: an ungated insertion was accepted")
    # Each window's guard names the next window's bit instead.
    top = 1 << len(b.SHARED_ARMED)
    wrong = shared_edits(gate=lambda text, index: b.gate(text, (index << 1) % top or 1))
    if not problems(wrong):
        errors.append("control: a guard naming another window was accepted")
    unrecorded = shared_edits(gate=lambda text, index: b.gate(text, index).replace(
        f"race_window_held_{index}, 1)", "race_window_held_0, 1)"))
    if not problems(unrecorded):
        errors.append("control: a hold left unrecorded was accepted")
    combined = ("603", "609", "678")
    full = "".join(b.HELD_LINE.format(name=n) + "\n" for n in combined)
    if hold_problems(full, combined):
        errors.append("control: a capture with every hold was refused")
    missing = full.replace(b.HELD_LINE.format(name="609") + "\n", "")
    if not hold_problems(missing, combined):
        errors.append("control: a capture missing one window's hold was accepted")
    never = missing + b.NEVER_LINE.format(name="609") + "\n"
    if not hold_problems(never, combined):
        errors.append("control: a capture saying a hold never ran was accepted")
    if errors:
        for error in errors:
            print(f"ERROR race-window-shared: {error}", file=sys.stderr)
        print("FAIL race-window-shared", file=sys.stderr)
        return 1
    report_pass("race-window-shared",
                "every hold of the shared armed kernel runs only under its own "
                "window's bit and records that it ran; an ungated insertion, a "
                "wrong guard, an unrecorded hold and a capture missing a hold "
                "are refused",
                windows=len(edits),
                insertions=sum(len(texts) for _, _, texts in edits))
    return 0


if __name__ == "__main__":
    sys.exit(main())
