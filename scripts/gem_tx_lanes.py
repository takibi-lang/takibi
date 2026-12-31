#!/usr/bin/env python3
"""Does a change need the two GEM TX board lanes? (GitHub issue #2938)

kernelcheck-gem-tx-rpi5 and kernelcheck-gem-tx-irq-rpi5 run weekly
(make fullcheck). allcheck, and so a land, also runs them, through
`make gemtxcheck`, when origin/main...HEAD changes a path of PATHS: what the
two lanes exercise. A break through a shared part (the interrupt or DMA
types) is not listed and is found by the weekly run.

(default) --base REV --head REV
    Read `git diff --no-renames --name-only BASE...HEAD` (defaults
    origin/main and HEAD). Without the base revision nothing is selected.
--paths PATH...
    Judge the given repository paths instead of a git diff.

Prints one line, `gem-tx: run (PATH)` or `gem-tx: skip (REASON)`.
"""
import argparse
import subprocess
import sys

# An entry ending in / is a directory; any other names one file.
PATHS = (
    "kernel/drivers/net/",
    "kernel/net/",
    "kernel/tests/rpi5/gem_tx/",
    "scripts/run_kernel_gem_tx_rpi5.sh",
    "scripts/run_kernel_gem_tx_rpi5.py",
    "scripts/rpi5_jtag_reset.sh",
)


def selected(paths):
    """The first changed path the lanes exercise, or None."""
    for path in paths:
        for entry in PATHS:
            if path == entry or (entry.endswith("/") and path.startswith(entry)):
                return path
    return None


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base", default="origin/main")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--paths", nargs="*")
    args = ap.parse_args()
    paths = args.paths
    if paths is None:
        if subprocess.run(["git", "rev-parse", "-q", "--verify", args.base],
                          capture_output=True).returncode != 0:
            print("gem-tx: skip (no %s)" % args.base)
            return 0
        paths = subprocess.run(
            ["git", "diff", "--no-renames", "--name-only",
             "%s...%s" % (args.base, args.head)],
            check=True, capture_output=True, text=True).stdout.splitlines()
    path = selected(paths)
    if path is None:
        print("gem-tx: skip (no changed path the GEM TX lanes exercise)")
    else:
        print("gem-tx: run (%s)" % path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
