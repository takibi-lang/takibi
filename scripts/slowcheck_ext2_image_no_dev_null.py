#!/usr/bin/env python3
"""The kernel's ext2 image holds no /dev/null inode.

GitHub issue #1846. The kernel opens /dev/null by path, as it opens
/dev/zero, and never looks it up in ext2. The image used to carry an empty
regular file there, so a shell's `>/dev/null` wrote into ext2: every write
spent blocks and the free counts changed. A regular file at that name would
only hide a regression in the path match, so the image build refuses one.

Usage: slowcheck_ext2_image_no_dev_null.py IMAGE
       slowcheck_ext2_image_no_dev_null.py          (the self-test, which
                                                     slowcheck runs: it spawns mke2fs and debugfs)
Exit code only (0 = pass, 1 = fail).
"""

import os
import subprocess
import sys
import tempfile

from pass_line import report_pass


def entries_of_dev(image):
    """Names in the image's /dev, or None when /dev is absent."""
    result = subprocess.run(["debugfs", "-R", "ls -p /dev", image],
                            capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise RuntimeError(f"debugfs failed on {image}: {result.stderr}")
    names = []
    for line in result.stdout.splitlines():
        # ls -p: /inode/mode/uid/gid/name/size/
        fields = line.split("/")
        if len(fields) >= 7:
            names.append(fields[5])
    if not names:
        return None
    return names


def has_dev_null(image):
    names = entries_of_dev(image)
    return names is not None and "null" in names


def make_image(directory, name, with_null):
    path = os.path.join(directory, name)
    subprocess.run(["mke2fs", "-q", "-F", "-t", "ext2", path, "256"],
                   check=True, capture_output=True)
    commands = ["mkdir /dev"]
    if with_null:
        empty = os.path.join(directory, "empty")
        open(empty, "wb").close()
        commands.append(f"write {empty} /dev/null")
    commands.append("mkdir /dev/other")
    for command in commands:
        subprocess.run(["debugfs", "-w", "-R", command, path],
                       check=True, capture_output=True)
    return path


def self_test():
    # The check must refuse the image #1846 found and accept one without
    # the file, or a passing build says nothing.
    with tempfile.TemporaryDirectory() as directory:
        bad = make_image(directory, "bad.img", True)
        good = make_image(directory, "good.img", False)
        assert has_dev_null(bad), "an image with /dev/null was accepted"
        assert entries_of_dev(good) is not None, "/dev was not listed"
        assert not has_dev_null(good), "an image without /dev/null was refused"
    return 2


def main(argv):
    if len(argv) == 1:
        cases = self_test()
        report_pass("ext2-image-no-dev-null",
                    "self-test: an image with /dev/null refused", cases=cases)
        return 0
    names = entries_of_dev(argv[1])
    if names is None:
        print(f"FAIL ext2-image-no-dev-null: {argv[1]} has no /dev to"
              " examine; update this check", file=sys.stderr)
        return 1
    if "null" in names:
        print(f"FAIL ext2-image-no-dev-null: {argv[1]} has a /dev/null inode."
              " The kernel opens /dev/null by path (GitHub issue #1846); an"
              " inode there hides a broken path match.", file=sys.stderr)
        return 1
    report_pass("ext2-image-no-dev-null",
                f"/dev has {len(names)} entries, none named null",
                entries=len(names))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
