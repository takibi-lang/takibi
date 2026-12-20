#!/usr/bin/env python3
"""#1955: the load fixture's benchmark-file identity, on a real ext2.

run_kernel_load.fixture_files hashes BENCHMARK_FILES out of an image with
debugfs; a weekly RPi5 record matches the stored Linux reference by them,
because the whole ext2 changes with every build. Controls: the hashes of a
planted mke2fs image, a files.sha256 listing read back, a fixture without
one file refused, and the identity taken before (not only with) a Linux
comparison. It runs mke2fs and debugfs, so it is a slow-lane member.
"""

import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

from pass_line import report_pass
import run_kernel_load


def check_fixture_files():
    """#1955: benchmark-file identity of a fixture, taken on every run."""
    names = run_kernel_load.BENCHMARK_FILES
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "root"
        for name in names:
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_bytes(name.encode() + b" body")
        image = Path(tmp) / "fixture.img"
        subprocess.run(["mke2fs", "-q", "-t", "ext2", "-d", str(root), str(image), "1M"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        want = {name: hashlib.sha256(name.encode() + b" body").hexdigest() for name in names}
        if run_kernel_load.fixture_files(image.read_bytes()) != want:
            sys.exit("FAIL run-kernel-load-controls: wrong benchmark file hashes (#1955)")
        listing = "".join(f"{want[name]}  {name}\n" for name in names)
        if run_kernel_load.parse_files_sha256(listing) != want:
            sys.exit("FAIL run-kernel-load-controls: files.sha256 read wrongly (#1955)")
        (root / "bin/hackbench").unlink()
        bare = Path(tmp) / "bare.img"
        subprocess.run(["mke2fs", "-q", "-t", "ext2", "-d", str(root), str(bare), "1M"],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            run_kernel_load.fixture_files(bare.read_bytes())
        except ValueError:
            pass
        else:
            sys.exit("FAIL run-kernel-load-controls: a fixture without hackbench has an identity")
    # Weekly records carry no Linux transcript; the identity must not hang
    # on one (it did before #1955).
    source = Path(run_kernel_load.__file__).read_text(encoding="ascii")
    taken = source.find("files = fixture_files(fixture_image)")
    compared = source.find("    if isinstance(reference, dict):\n"
                           "        if args.platform == \"rpi5\" and fixture_digest is None")
    if taken < 0 or compared < 0 or taken > compared:
        sys.exit("FAIL run-kernel-load-controls: the fixture identity waits on a Linux reference")


if __name__ == "__main__":
    check_fixture_files()
    report_pass("fixture-files", "benchmark files identify the load fixture (#1955)",
                files=len(run_kernel_load.BENCHMARK_FILES))
