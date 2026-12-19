#!/usr/bin/env python3
"""GitHub issue #1860: no compiler build output is tracked.

A stage 2 commit added 7610 generated files under linux_user/*/*_exe.o.facts/
(the --facts output of every linux_user object). The land rebuilt them, the
tree went dirty, and a queued bisect stopped on checkout. .gitignore now
names `*.o.facts/`; this refuses an index entry (tracked or staged) that is
a compiler output anyway: a path inside a `*.facts/` directory, or a
`*.o`/`*.exe` file. `git add -f` gets past .gitignore, not past this.

  check_no_tracked_build_outputs.py            controls, then the index
  check_no_tracked_build_outputs.py --controls planted paths
"""

import subprocess
import sys
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent


def outputs(paths):
    bad = []
    for p in paths:
        parts = p.split("/")
        if any(seg.endswith(".facts") for seg in parts[:-1]) \
                or p.endswith((".o", ".exe")):
            bad.append(p)
    return bad


def main(argv):
    if argv == ["--controls"]:
        planted = ["linux_user/a/a_exe.o.facts/useclosure.tsv",
                   "kernel/build/x.o", "linux_user/b/b.exe"]
        kept = ["scripts/use_closure_inventory.tsv", "docs/facts.md",
                "kernel/x.tkb"]
        caught = outputs(planted)
        if caught != planted or outputs(kept):
            print("FAIL no-tracked-build-outputs-controls: planted %r kept %r"
                  % (caught, outputs(kept)), file=sys.stderr)
            return 1
        report_pass("no-tracked-build-outputs-controls",
                    "a planted .facts file, object and executable are refused; "
                    "inventories and sources are kept", planted=len(caught))
        return 0
    if main(["--controls"]) != 0:
        return 1
    done = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z"],
                          capture_output=True, check=True)
    paths = [p for p in done.stdout.decode(errors="replace").split("\0") if p]
    bad = outputs(paths)
    for p in bad[:20]:
        print(f"FAIL no-tracked-build-outputs: {p} is a compiler output; "
              f"untrack it (git rm --cached) and keep it under an ignored path",
              file=sys.stderr)
    if bad:
        print(f"FAIL no-tracked-build-outputs: {len(bad)} tracked output(s)",
              file=sys.stderr)
        return 1
    report_pass("no-tracked-build-outputs",
                "no index entry is a .facts file, object or executable",
                paths=len(paths))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
