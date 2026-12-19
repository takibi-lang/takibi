#!/usr/bin/env python3
"""Controls for space_delta.py argument handling and symbol attribution."""

from __future__ import annotations

import contextlib
import io
import re
import sys
import tempfile
from pathlib import Path

from pass_line import report_pass
from space_delta import (BUILD_TARGETS, ROOT, build, image_verdict, parse_args,
                         symbol_deltas, symbol_sizes)


def locked_wrapper(makefile: str, target: str) -> bool:
    """target is `<target>: build` running `_<target>` under the kernel lock."""
    return re.search(rf"^{re.escape(target)}: build\n"
                     rf"\t@\$\(KERNEL_BUILD_LOCK_RUN\) \$\(MAKE\) _{re.escape(target)}$",
                     makefile, re.M) is not None


def build_target_claims():
    # GitHub issue #1872: a file target beside the locked wrappers was built
    # by the top-level make outside the lock, racing the locked sub-make.
    makefile = (ROOT / "Makefile").read_text()
    claims = [(locked_wrapper(makefile, t),
               f"build target {t} is not a kernel-build-locked wrapper")
              for t in BUILD_TARGETS]
    claims.append((not locked_wrapper(
        "kernel/build/qemu/kernel-production.elf: x\n", "kernel/build/qemu/kernel-production.elf"),
        "the locked-wrapper test accepts a plain file target"))
    return claims


def exit_code(argv: list[str]) -> int | None:
    with contextlib.redirect_stdout(io.StringIO()), \
            contextlib.redirect_stderr(io.StringIO()):
        try:
            parse_args(argv)
        except SystemExit as stop:
            return stop.code
    return None


def symbol_claims():
    writable_before, readonly_before, ambiguous_before = symbol_sizes(
        "0010 0004 D writable\n"
        "0020 0008 R container\n"
        "0020 0008 r container_alias\n"
        "0030 0001 r duplicate\n0031 0002 r duplicate\n"
        "0040 0003 R removed\n0050 0005 T code\n")
    writable_after, readonly_after, ambiguous_after = symbol_sizes(
        "0010 0006 D writable\n"
        "0020 0010 R container\n"
        "0020 0010 r container_alias\n"
        "0030 0003 r duplicate\n"
        "0040 0004 R added\n0050 0006 T code\n"
        "0060 0000 r marker\n")
    readonly = symbol_deltas("rpi5", readonly_before, readonly_after,
                             ambiguous=ambiguous_before | ambiguous_after)
    return [
        (symbol_deltas("rpi5", writable_before, writable_after) ==
         ["rpi5: writable 4 -> 6"], "existing writable delta changed"),
        (readonly == [
            "rpi5: added None -> 4",
            "rpi5: container 8 -> 16",
            "rpi5: container_alias 8 -> 16",
            "rpi5: removed 3 -> None",
        ], "read-only symbol size changes were omitted or misattributed"),
    ]


def build_log_claims():
    """A failing build keeps its output and names the log (#1874)."""
    with tempfile.TemporaryDirectory() as tmp:
        log = Path(tmp) / "sub" / "base.log"
        try:
            build(tmp, log, argv=[sys.executable, "-c",
                                  "print('compile error here'); raise SystemExit(3)"])
            message = ""
        except SystemExit as stop:
            message = str(stop.code)
        kept = log.exists() and "compile error here" in log.read_text()
        ok_log = Path(tmp) / "ok.log"
        build(tmp, ok_log, argv=[sys.executable, "-c", "print('fine')"])
        return [
            (kept, "a failing build's output was not kept in its log"),
            (str(log) in message and "exit 3" in message,
             "a failing build's error did not name its log and exit status"),
            (ok_log.read_text().strip() == "fine",
             "a passing build's output was not written to its log"),
        ]


def main() -> int:
    claims = [
        (parse_args([]).base == "origin/main", "no argument is not origin/main"),
        (parse_args(["abc123"]).base == "abc123", "a ref is not taken as the base"),
        (exit_code(["--help"]) == 0, "--help did not exit 0 before any build"),
        (exit_code(["--bogus"]) == 2, "an unknown option was not refused"),
    ]
    claims.extend(symbol_claims())
    claims.extend(build_target_claims())
    claims.extend(build_log_claims())
    claims.extend([
        (image_verdict(b"abcd", b"abcd") == "identical",
         "equal production images were not called identical"),
        (image_verdict(b"abcd", b"abXd") ==
         "differ (4 -> 4 bytes, 1 changed in the common span, first at offset 0x2)",
         "a same-size production image change was not located"),
        (image_verdict(b"abcd", b"abc") ==
         "differ (4 -> 3 bytes, 0 changed in the common span, first at offset 0x3)",
         "a truncated production image was called identical or misplaced"),
    ])
    bad = [why for held, why in claims if not held]
    for row in bad:
        print(f"ERROR space-delta controls: {row}", file=sys.stderr)
    if bad:
        return 1
    report_pass("space-delta controls",
                "default and named bases are taken; --help and an unknown "
                "option stop before any build, symbol deltas separate read-only data, "
                "production image bytes are compared, and every build target "
                "is a kernel-build-locked wrapper whose failure names its kept log",
                cases=len(claims))
    return 0


if __name__ == "__main__":
    sys.exit(main())
