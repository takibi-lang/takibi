#!/usr/bin/env python3
"""What differs between architectures at the user boundary stays in kernel/arch.

GitHub issue #2707. An architecture translates the saved registers into one
canonical call (kernel/lib/syscall_call.tkb): on x86-64 a call's number and
argument registers are not the canonical ones. Code outside kernel/arch that
reads a register of the frame as an argument, or as the number, skips that
translation and is right on arm64 only, without a message.

Refused, in every .tkb file under kernel/ outside kernel/arch: a use of
frame_general or frame_general_set, of frame_syscall_argument (in any form),
of syscall_number_canonical, and of frame_syscall_number. The allowed way is
syscall_call_from_frame.

Strength: lexical, over the code (comments and strings aside). It knows the
accessors by name; a new accessor that an architecture tree exports under
another name is not seen.

Usage: check_arch_user_abi.py
"""

import pathlib
import re
import sys

from pass_line import report_pass
from source_scan import code_only, kernel_tree

ROOT = pathlib.Path(__file__).resolve().parent.parent
USE_RE = re.compile(r"\b(frame_general(?:_set)?|frame_syscall_argument\w*|"
                    r"frame_syscall_number|syscall_number_canonical)\b")


def neutral_sources(root):
    for path in kernel_tree(root):
        name = path.relative_to(root).as_posix()
        if name.startswith("kernel/arch/"):
            continue
        yield name, path.read_text()


def problems(sources):
    found = []
    for name, text in sources:
        for number, line in enumerate(code_only(text).split("\n"), 1):
            for match in USE_RE.finditer(line):
                found.append(
                    f"{name}:{number}: {match.group(1)} reads or writes a saved "
                    "system call outside kernel/arch; use the translated call "
                    "(syscall_call_from_frame, kernel/lib/syscall_call.tkb)")
    return found


# (planted line, whether it is refused)
CONTROLS = [
    ("    let a: usize = frame_syscall_argument(entry, 4);", True),
    ("    let a: usize = frame_syscall_argument_five(entry);", True),
    ("    let n: usize = frame_syscall_number(frame);", True),
    ("    let n: usize = syscall_number_canonical(raw);", True),
    ("    let a: usize = frame_general(frame, 0);", True),
    ("    frame_general_set(frame, 0, value);", True),
    ("    syscall_call_from_frame(frame, &call);", False),
    ("    let r: usize = frame_syscall_result(frame);", False),
    ("    // frame_general is the arch's.", False),
]


def control_failures():
    return [f"control {line!r}: expected {'a refusal' if refused else 'no finding'}"
            for line, refused in CONTROLS
            if bool(problems([("kernel/kernel/control.tkb", line)])) != refused]


def main():
    sources = list(neutral_sources(ROOT))
    failures = control_failures() + problems(sources)
    for failure in failures:
        print(f"FAIL arch-user-abi: {failure}")
    if failures:
        return 1
    report_pass("arch-user-abi",
                f"no saved system call is read outside kernel/arch in "
                f"{len(sources)} files; {len(CONTROLS)} planted lines answered",
                files=len(sources))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
