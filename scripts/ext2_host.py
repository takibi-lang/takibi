#!/usr/bin/env python3
"""ext2 equivalence, tier C (GitHub issue #1035): the kernel's ext2 driver
as a host process, against host Linux, over thousands of operations.

linux_user/ext2_host/ext2_host.exe is kernel/fs/ext2/ext2.tkb, its
mutation lock, the block layer and the syscalls' ext2 halves
(kernel/fs/ext2/ext2_syscall.tkb) compiled as the kernel compiles them,
over a RAM disk (ram_disk.tkb). This script drives it: an image on fd 3,
an operation script on stdin, one result line per operation (the program's
header comment is the protocol).

The oracle is host Linux, as for tier B (scripts/ext2_eq.py): every
operation is replayed with the same system calls on a scratch directory,
its errno is the expected one, and the tree host Linux leaves is written
with `debugfs -w` onto the pristine image (ext2_eq.replay). The two images
are compared logically (ext2_eq.snapshot: types, modes, sizes, link counts,
i_blocks, contents, names; counters; free+reachable conservation), and the
kernel's is checked with `e2fsck -fn` (tier A).

Where the two sides cannot agree by construction, the comparison says so
rather than skipping: host Linux's scratch directory does not run out of
space, so an ENOSPC from the kernel is accepted only when the kernel's own
free counts, when its failing write(2) or create was refused, were too low
for it (under ENOSPC_SLACK blocks,
or no free inode for a create), and the oracle then replays exactly the
bytes the kernel's successful write(2)s wrote (`written=`).

Modes:
  eq OPS            kernel/tests/ext2_eq/ops.eq, the QEMU lane's rows, with
                    each row's recorded match|differ outcome required
  campaign [--seeds N] [--ops L] [--every K] [--first S]
                    seeded random sequences; every K operations the kernel's
                    image is fsck'd and compared with the oracle's. A failure
                    prints the seed and the prefix length; `replay` reruns it
  replay SEED LEN   one campaign prefix, with its script and both results
  faults [--seeds N] [--ops L]
                    for every operation of a sequence and every write it
                    makes, that write fails (rejected, then torn): the
                    operation must fail and the image must be fsck-clean
                    and equal to the image before it (all or nothing)
  hostile [--images N]
                    seeded corruptions of a populated image, each mounted
                    and walked: every read ends, nothing stops the program
  control           a planted rollback bug (one staged block not freed) must
                    fail the campaign or, failing that, the fault run
  nearfull          a small write into a large file on a nearly full disk
                    succeeds (#1086)
  fullgroup         every block of a full 8192-block group is claimed, refused
                    at zero and given back (#1998)
  groups            a filesystem of four block groups (#536): claims pass from
                    one to the next, and a rejected write in an operation
                    that touches two leaves both right
  grown             a directory that grew past one block, and past the direct
                    ones, is removed once it is empty, also when a write is
                    rejected (#1102)
  links             symlinks with a target in the inode and in a block, and
                    hard links: made, renamed over and removed, also when a
                    write is rejected (#2628, #2629)
  attributes        extended attributes: set, replaced and removed, with files
                    that share a block of them and with each write rejected (#2657)
  holes             writes past end of file leave holes, as on Linux (#1087)
  readcost          a sequential read copies the inode once and each pointer
                    block a bounded number of times (#2521), and a read after
                    a write, a truncate or an unlink sees what they left
  self-test         the parsers and the oracle, without the program

The default sizes are the linuxcheck member's; the long campaign is
`make ext2-host-long`.

Divergences the generator does not produce, each an open issue with its
tier-B row or a note there: #1021 (doubly indirect files; files stay
within 268 KiB), #1089 (a
torn write is outside the recovery model by decision, as on Linux ext2:
`faults --torn` records what a torn write leaves -- bitmap bits and free
counts off after unlink, create and the write rollback, an entry naming a
deleted inode -- and fails nothing), and
link(2), which the kernel does not implement. A rejected write may fence
the mount; the fault run then recovers it (ext2_recover, as the boot
fixture does) and compares the recovered image.
"""

import argparse
import errno
import os
import random
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import ext2_eq  # noqa: E402
from pass_line import report_pass  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXE = os.path.join(REPO, "linux_user/ext2_host/ext2_host.exe")
IMAGE_LEN = 8388608          # KERNEL_EXT2_IMAGE_LEN, memory.tkb
FS_BLOCKS = 512              # small, so a campaign reaches ENOSPC
FS_INODES = 64
FAKE_TIME = ext2_eq.FAKE_TIME
ROOT = "eq"                 # every operation is under /eq (its own fixture image)
WRITE_CHUNK = 1024           # the kernel's write(2) limit (syscall.tkb)
MAX_FILE = (12 + 256) * 1024  # single indirect; #1021 beyond
ENOSPC_SLACK = 4             # blocks one write(2) or create can need
# Operations the fault run does not fail, each an open issue. None since
# #1088 and #1120 made O_TRUNC, unlink, rename and rmdir, create and mkdir
# all or nothing through the undo log.
FAULT_KNOWN = {}
FAULT_DENSE = 12             # every one of an operation's first writes
FAULT_LARGEST = 4000         # bytes per generated write in the fault run
STOP_STATUS = 86             # host_stubs.S's kernel_invariant_stop
TIMEOUT = 60

RESULT_RE = re.compile(
    r"^(\d+) (.*) -> (\S+)(?: written=(\d+))? free=(?:(\d+)/(\d+)|invalid)$")
MOUNT_RE = re.compile(r"^mounted free=(\d+)/(\d+)$")


class HostError(Exception):
    pass


def pattern_byte(offset, seed):
    """ext2_host.tkb's pattern_byte."""
    return (offset * 31 + (offset >> 8) + seed * 101 + 7) & 0xFF


# pattern_byte over one 256-byte row: 31 * 256 is a multiple of 256, so only
# the low byte of the offset is scaled and a row is one of 256.
PATTERN_ROWS = [bytes((low * 31 + shift) & 0xFF for low in range(256))
                for shift in range(256)]


def pattern(offset, length, seed):
    first = offset >> 8
    rows = b"".join(PATTERN_ROWS[pattern_byte(row << 8, seed)]
                    for row in range(first, (offset + length + 255) >> 8))
    return rows[offset - (first << 8):][:length]


# --------------------------------------------------------------- images

def make_image(path, blocks=FS_BLOCKS, inodes=FS_INODES, group_blocks=None):
    """The fixture's mke2fs line (Makefile, KERNEL_EXT2_IMAGE), smaller, in
    a file of the extent the USB device exposes. /eq is made by the first
    operation of every run (run_program), as the tier-B script makes it.
    GROUP_BLOCKS makes the block groups smaller than their 8192 blocks, so
    several fit into the extent (#536)."""
    with open(path, "wb") as handle:
        handle.truncate(IMAGE_LEN)
    env = dict(os.environ, E2FSPROGS_FAKE_TIME=FAKE_TIME)
    subprocess.run(["mke2fs", "-q", "-t", "ext2", "-b", "1024", "-I", "128",
                    "-N", str(inodes), "-O", "none", "-F",
                    *(["-g", str(group_blocks)] if group_blocks else []),
                    "-U", "00000000-0000-0000-0000-000000001035",
                    "-E", "hash_seed=00000000-0000-0000-0000-000000001035",
                    path, str(blocks)],
                   check=True, env=env, capture_output=True)


def run_program(image, lines, exe=EXE):
    """Run the program on IMAGE (modified in place, `sync` appended);
    return (status, mount_free, results, stdout)."""
    script = f"mkdir {ROOT}\n" + "".join(line + "\n" for line in lines) + "sync\n"
    fd = os.open(image, os.O_RDWR)
    # 3 is named too: a caller that holds fd 3 makes fd another number, and
    # what pass_fds does not name is closed after the dup2.
    try:
        done = subprocess.run([exe], input=script.encode(), capture_output=True,
                              pass_fds=(fd, 3), timeout=TIMEOUT,
                              preexec_fn=lambda: os.dup2(fd, 3))
    finally:
        os.close(fd)
    out = done.stdout.decode("latin-1")
    results = []
    mount_free = None
    for line in out.splitlines():
        match = RESULT_RE.match(line)
        if match:
            number, text, err, written, blocks, inodes_free = match.groups()
            results.append({"line": int(number), "op": text, "errno": err,
                            "written": int(written) if written else None,
                            "free": (int(blocks), int(inodes_free)) if blocks else None})
            continue
        match = MOUNT_RE.match(line)
        if match:
            mount_free = (int(match.group(1)), int(match.group(2)))
    if results and results[0]["op"] == f"mkdir {ROOT}" and results[0]["errno"] == "0":
        mount_free = results[0]["free"]
        results = [dict(r, line=r["line"] - 1) for r in results[1:]]
    else:
        results = []
    return done.returncode, mount_free, results, out + done.stderr.decode("latin-1")


def fsck(image):
    done = subprocess.run(["e2fsck", "-fn", image], capture_output=True, text=True)
    return done.returncode, done.stdout


# --------------------------------------------------------------- oracle

def file_blocks(size):
    count = (size + 1023) // 1024
    return count + (1 if count > 12 else 0)


def size_of(path):
    return os.path.getsize(path) if os.path.exists(path) else 0


def symlink_target(length):
    """ext2_host.tkb's symlink_byte, LENGTH of them."""
    return "".join(chr(0x61 + i % 26) for i in range(length))


def write_need(path, offset, length, written):
    """The blocks the kernel claims for the failing write(2) of a pwrite:
    since #1086 only the blocks that write changes (ext2_block_replaced:
    the blocks it covers and the old partial last block when the file
    grows; a skipped block stays a hole, #1087), plus a new indirect block when the
    file needs one. Linux needs the new blocks only, so the difference is
    at most the copied blocks of one 1 KiB write(2) and the indirect."""
    size = os.path.getsize(path) if os.path.exists(path) else 0
    if written:
        size = max(size, offset + written)
    start = offset + written
    end = start + min(WRITE_CHUNK, length - written)
    old_count = (size + 1023) // 1024
    new_size = max(size, end)
    new_count = (new_size + 1023) // 1024
    need = 0
    for index in range(new_count):
        if (index * 1024 < end and start < index * 1024 + 1024) or \
                (index + 1 == old_count and new_size > size and size % 1024):
            need += 1
    return need + (1 if new_count > 12 else 0)


def linux_apply(tree, op, kernel=None, injected=False):
    """Apply one operation to TREE with host Linux's system calls; return
    the errno name.

    KERNEL, when given, is the kernel's result for the same operation. A
    failure there that is accepted -- an ENOSPC the free counts justify, or
    any failure when INJECTED (a write to the disk was failed on purpose)
    -- is replayed rather than compared: each system call is all or
    nothing, so the openat(2) is replayed when the kernel's succeeded
    (`written=` is printed) and so are exactly the bytes of the write(2)s
    that succeeded before the one that failed; nothing of the failing call
    is. The kernel's errno is returned for it."""
    words = op.split()
    name = words[0]
    path = lambda p: os.path.join(tree, p)  # noqa: E731
    failed = kernel is not None and kernel["errno"] != "0" and \
        (injected or kernel["errno"] == "ENOSPC")
    opened = failed and kernel["written"] is not None
    if failed and not injected:
        # the counts after the operation are the ones its failing write(2)
        # met: that write was rolled back, the earlier ones were kept
        blocks, inodes = kernel["free"]
        creates = name in ("mkdir", "symlink", "trunc", "write", "pwrite", "seekwrite", "overwrite") and \
            not os.path.lexists(path(words[1]))
        need = ENOSPC_SLACK
        if name in ("pwrite", "seekwrite") and opened:
            offset, length = (int(w) for w in words[2:4])
            if name == "seekwrite":
                offset = min(offset, size_of(path(words[1])))
            need += write_need(path(words[1]), offset, length, kernel["written"])
        if not (blocks < need or (creates and inodes == 0)):
            return "ENOSPC unjustified: free %d blocks, %d inodes" % (blocks, inodes)
    if failed and not opened:
        return kernel["errno"]
    try:
        if name == "mkdir":
            os.mkdir(path(words[1]), 0o755)
        elif name == "rmdir":
            os.rmdir(path(words[1]))
        elif name == "unlink":
            os.unlink(path(words[1]))
        elif name == "rename":
            os.rename(path(words[1]), path(words[2]))
        elif name == "link":
            os.link(path(words[1]), path(words[2]), follow_symlinks=False)
        elif name == "symlink":
            os.symlink(symlink_target(int(words[2])), path(words[1]))
        elif name == "attr":
            os.setxattr(path(words[1]), "user." + words[2], symlink_target(int(words[3])).encode(),
                        follow_symlinks=False)
        elif name == "unattr":
            os.removexattr(path(words[1]), "user." + words[2], follow_symlinks=False)
        elif name in ("trunc", "write"):
            fd = os.open(path(words[1]), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                if name == "write" and len(words) > 2 and not failed:
                    os.write(fd, words[2].encode())
            finally:
                os.close(fd)
        elif name in ("pwrite", "seekwrite"):
            offset, length, seed = (int(w) for w in words[2:5])
            if name == "seekwrite":
                offset = min(offset, size_of(path(words[1])))
            fd = os.open(path(words[1]), os.O_WRONLY | os.O_CREAT, 0o644)
            try:
                limit = kernel["written"] if failed else length
                done = 0
                while done < limit:
                    piece = min(WRITE_CHUNK, limit - done)
                    os.pwrite(fd, pattern(offset + done, piece, seed), offset + done)
                    done += piece
            finally:
                os.close(fd)
        elif name == "overwrite":
            with open(path(words[2]), "rb") as source:
                data = source.read()
            fd = os.open(path(words[1]), os.O_WRONLY | os.O_CREAT, 0o644)
            try:
                limit = kernel["written"] if failed else len(data)
                os.pwrite(fd, data[:limit], 0)
            finally:
                os.close(fd)
        else:
            raise HostError(f"unknown operation {op!r}")
    except OSError as error:
        return errno.errorcode.get(error.errno, str(error.errno))
    return kernel["errno"] if failed else "0"


def oracle_image(tree, pristine, out):
    ext2_eq.replay(tree, pristine, out, root=ROOT)


# --------------------------------------------------------------- compare

def image_facts(image):
    files, counts, reach, inodes = ext2_eq.snapshot(image)
    return files, counts, (counts["bitmap_blocks"] + reach,
                           counts["bitmap_inodes"] + inodes)


def counters_agree(counts):
    return (counts["sb_blocks"] == counts["gd_blocks"] == counts["bitmap_blocks"] and
            counts["sb_inodes"] == counts["gd_inodes"] == counts["bitmap_inodes"])


def image_differences(kernel_image, other_image, prefix=f"/{ROOT}"):
    """What differs between two images under PREFIX, plus the whole-image
    rows; [] when they agree."""
    kfiles, kcounts, ksum = image_facts(kernel_image)
    ofiles, ocounts, osum = image_facts(other_image)
    diffs = []
    for path in sorted(set(kfiles) | set(ofiles)):
        if not (path == prefix or path.startswith(prefix + "/")):
            continue
        k, o = kfiles.get(path), ofiles.get(path)
        if k != o:
            diffs.append(f"{path}: kernel {ext2_eq.describe(k) if k else 'absent'}; "
                         f"other {ext2_eq.describe(o) if o else 'absent'}")
    if not counters_agree(kcounts):
        diffs.append(f"counters: kernel {kcounts}")
    if ksum != osum:
        diffs.append(f"conservation (free+reachable blocks, inodes): kernel {ksum} other {osum}")
    return diffs


def result_sequence_error(lines, results, fault_index=None):
    """Check the native line number and echoed operation before replay."""
    if len(results) != len(lines):
        return f"{len(results)} results for {len(lines)} operations"
    for index, (operation, result) in enumerate(zip(lines, results)):
        # The injected command occupies an input line but reports no result.
        number = index + 1 + int(fault_index is not None and index >= fault_index)
        if result["line"] != number or result["op"] != operation:
            return (f"result {index + 1}: expected line {number} {operation!r}, "
                    f"got line {result['line']} {result['op']!r}")
    return None


def compare_run(pristine, lines, work, exe=EXE, fault=None):
    """Run LINES on the kernel and on host Linux; return the problems.
    FAULT, as (index, armed line), arms a disk-write fault before
    operation INDEX; that operation's failure is then accepted and
    replayed (linux_apply's INJECTED)."""
    kernel = os.path.join(work, "kernel.img")
    shutil.copyfile(pristine, kernel)
    program = list(lines)
    if fault is not None:
        program.insert(fault[0], fault[1])
    status, mount_free, results, out = run_program(kernel, program, exe)
    injected = re.search(r"^fault injected=1( fenced recover=(\w+))?$", out, re.M) \
        if fault is not None else None
    if fault is not None and not injected:
        return None, results       # the operation made fewer writes
    problems = []
    if injected and injected.group(1) and injected.group(2) != "ok":
        problems.append(f"fenced, and ext2_recover answered {injected.group(2)}")
    if status != 0:
        problems.append(f"program status {status}" +
                        (" (kernel_invariant_stop)" if status == STOP_STATUS else "") +
                        f"; tail: {out[-300:]!r}")
        return problems, results
    mismatch = result_sequence_error(lines, results, fault[0] if fault is not None else None)
    if mismatch is not None:
        problems.append(mismatch)
        return problems, results
    tree = os.path.join(work, "tree")
    shutil.rmtree(tree, ignore_errors=True)
    os.mkdir(tree)
    os.mkdir(os.path.join(tree, ROOT))
    os.chmod(os.path.join(tree, ROOT), 0o755)
    free = mount_free
    old = os.umask(0o022)
    try:
        for index, (line, result) in enumerate(zip(lines, results), 1):
            injected = fault is not None and index - 1 == fault[0]
            expect = linux_apply(tree, line, result, injected)
            if expect != result["errno"]:
                problems.append(f"op {index} `{line}`: kernel {result['errno']} linux {expect}")
            free = result["free"]
    finally:
        os.umask(old)
    code, report = fsck(kernel)
    if code != 0:
        problems.append("e2fsck -fn: " + " | ".join(
            l for l in report.splitlines() if l and not l.startswith(("Pass ", "e2fsck ")))[:600])
    oracle = os.path.join(work, "oracle.img")
    oracle_image(tree, pristine, oracle)
    problems += image_differences(kernel, oracle)
    if any(line.startswith("symlink ") for line in lines):
        ours, linux = symlink_targets(kernel), symlink_targets(oracle)
        if ours != linux:
            problems.append(f"targets {ours}, on Linux {linux}")
    if any(line.startswith("attr ") for line in lines):
        ours, linux = image_attributes(kernel), image_attributes(oracle)
        if ours != linux:
            problems.append(f"attributes {ours}, on Linux {linux}")
    return problems, results


# --------------------------------------------------------------- eq rows

def eq_lines(rows):
    """ops.eq's rows as program operations, each row's span recorded."""
    lines = []
    spans = []
    skipped = []
    for name, _expect, _issue, ops in rows:
        first = len(lines)
        for _lineno, op, args in ops:
            p = [f"{ROOT}/{a}" for a in args]
            if op in ("mkdir", "rmdir", "unlink"):
                lines.append(f"{op} {p[0]}")
            elif op == "rename":
                lines.append(f"rename {p[0]} {p[1]}")
            elif op == "write":
                lines.append(f"write {p[0]} {args[1]}")
            elif op == "fill":
                # dd of=P bs=1024 count=N: O_TRUNC, then N one-KiB writes
                lines.append(f"trunc {p[0]}")
                lines.append(f"pwrite {p[0]} 0 {int(args[1]) * 1024} 1")
            elif op in ("copy", "overwrite"):
                if op == "copy":
                    lines.append(f"trunc {p[0]}")
                lines.append(f"overwrite {p[0]} {p[1]}")
            elif op == "truncate":
                # truncate -s 0: open(O_CREAT) and ftruncate(2) to 0, the
                # same filesystem calls as O_TRUNC's (#1022)
                lines.append(f"trunc {p[0]}")
            elif op == "peer":
                # what the row tests is the descriptor (#1023): a position
                # kept across another open's truncate, which is syscall.tkb's
                # and not run here. The row's file is then absent on both
                # sides, and the row reports so.
                if name not in skipped:
                    skipped.append(name)
            elif op in ("cat", "lstat", "stat", "readlink", "run"):
                # Read-only path lookups (#2627): ext2_eq's guest and host
                # shell oracle covers them; this driver compares mutations.
                if name not in skipped:
                    skipped.append(name)
            elif op == "adopt":
                # mv of the doubly-indirect fixture (#1021): run_eq plants
                # the same sparse file on the pristine image and in the
                # Linux tree, so the row's O_TRUNC releases the same tree
                lines.append(f"rename {ext2_eq.DIND_FIXTURE} {p[0]}")
            elif op == "files":
                for i in range(int(args[1])):
                    lines.append(f"trunc {p[0]}/{ext2_eq.LONG}{i}")
            else:
                raise HostError(f"ops.eq operation {op} has no host form")
        spans.append((first, len(lines)))
    return lines, spans, skipped


def run_mount_driver_controls(image):
    """Existing native tier only: actual API outcomes, no physical timing."""
    fd = os.open(image, os.O_RDWR)
    try:
        done = subprocess.run([EXE], input=b"mount-driver\n", capture_output=True,
                              pass_fds=(fd, 3), timeout=TIMEOUT,
                              preexec_fn=lambda: os.dup2(fd, 3))
    finally:
        os.close(fd)
    # This is the native program's protocol, as in run_program, not a UART
    # wait. Latin-1 is a byte-preserving decode; equality remains exact.
    expected = "mount-driver: verified cold/warm/busy/fallback/invalid\n"
    if done.returncode != 0 or done.stdout.decode("latin-1") != expected or done.stderr:
        raise HostError(f"mount driver controls: status={done.returncode} "
                        f"stdout={done.stdout!r} stderr={done.stderr!r}")
    report_pass("ext2-host mount driver", "cold/warm, first/second Busy, "
                "ordinary geometry, read-ahead fallback and Invalid", programs=1)


def run_eq(ops_path):
    rows = ext2_eq.parse(open(ops_path).read())
    lines, spans, skipped = eq_lines(rows)
    with tempfile.TemporaryDirectory(prefix="ext2_host_eq.") as work:
        pristine = os.path.join(work, "pristine.img")
        # the fixture's size: the rows were written against its free space
        make_image(pristine, blocks=8192, inodes=1024)
        run_mount_driver_controls(pristine)
        if ext2_eq.adopted(rows):
            plant_fixture(pristine, work)
        problems, results = compare_run_rows(pristine, lines, spans, rows, work)
    if problems:
        raise HostError("ops.eq rows: " + "; ".join(problems))
    report_pass("ext2-host eq", f"{len(rows)} ops.eq rows as the QEMU lane records them, "
                f"{len(lines)} operations through the kernel's ext2 on the host"
                + (f" (read-only or descriptor-only operations not run: rows {', '.join(skipped)})"
                   if skipped else ""),
                rows=len(rows), operations=len(lines))


def plant_fixture(image, work):
    """The comparing QEMU runner's /lib/ext2-eq-dind, planted the same way."""
    source = os.path.join(work, "ext2-eq-dind")
    ext2_eq.write_fixture(source)
    directory = os.path.dirname(ext2_eq.DIND_FIXTURE)
    ext2_eq.debugfs(image, [f"mkdir /{directory}",
                            f"write {source} /{ext2_eq.DIND_FIXTURE}"], write=True)


def compare_run_rows(pristine, lines, spans, rows, work):
    kernel = os.path.join(work, "kernel.img")
    shutil.copyfile(pristine, kernel)
    status, free, results, out = run_program(kernel, lines)
    if status != 0:
        return [f"program status {status}: {out[-300:]!r}"], results
    mismatch = result_sequence_error(lines, results)
    if mismatch is not None:
        return [mismatch], results
    tree = os.path.join(work, "tree")
    os.mkdir(tree)
    os.mkdir(os.path.join(tree, ROOT))
    os.chmod(os.path.join(tree, ROOT), 0o755)
    if ext2_eq.adopted(rows):
        os.makedirs(os.path.join(tree, os.path.dirname(ext2_eq.DIND_FIXTURE)))
        ext2_eq.write_fixture(os.path.join(tree, ext2_eq.DIND_FIXTURE))
    klog, hlog = {}, {}
    old = os.umask(0o022)
    try:
        for (name, _e, _i, _ops), (first, last) in zip(rows, spans):
            klog[name], hlog[name] = [], []
            for index in range(first, last):
                expect = linux_apply(tree, lines[index], results[index])
                free = results[index]["free"]
                klog[name].append(f"{lines[index]} -> {results[index]['errno']}")
                hlog[name].append(f"{lines[index]} -> {expect}")
    finally:
        os.umask(old)
    oracle = os.path.join(work, "oracle.img")
    oracle_image(tree, pristine, oracle)
    kfiles, kcounts, ksum = image_facts(kernel)
    hfiles, _hcounts, hsum = image_facts(oracle)
    problems = []
    for name, expect, issue, _ops in rows:
        diffs = ext2_eq.row_differences(name, kfiles, hfiles, klog, hlog)
        outcome = "differ" if diffs else "match"
        verdict = "ok" if outcome == expect else "UNEXPECTED"
        print(f"ext2-host row {name:<18} {issue:<6} expect={expect:<6} got={outcome:<6} {verdict}")
        for diff in diffs[:4]:
            print(f"    {diff[:200]}")
        if outcome != expect:
            problems.append(f"row {name} {outcome}, recorded {expect}")
    if not counters_agree(kcounts):
        problems.append(f"counters {kcounts}")
    # Conservation is not a row here: a differ row leaves the two trees
    # different by design.
    return problems, results


# --------------------------------------------------------------- campaign

def name_for(rng):
    return rng.choice("abcdefgh") + str(rng.randrange(20))


class Model:
    """What the generator believes the tree holds. ENOSPC can only leave a
    file shorter or absent than believed, never longer."""

    def __init__(self):
        self.dirs = {ROOT}
        self.files = {}

    def children(self, d):
        prefix = d + "/"
        return [p for p in list(self.dirs) + list(self.files)
                if p.startswith(prefix) and "/" not in p[len(prefix):]]


def generate(seed, count, largest=80000):
    """COUNT operations from SEED."""
    rng = random.Random(seed)
    model = Model()
    lines = []
    while len(lines) < count:
        dirs = sorted(model.dirs)
        files = sorted(model.files)
        parent = rng.choice(dirs)
        fresh = f"{parent}/{name_for(rng)}"
        kind = rng.choices(
            ["mkdir", "write", "pwrite", "trunc", "unlink", "rmdir", "rename_file",
             "rename_dir", "error"],
            [8, 10, 30, 4, 10, 6, 8, 3, 3])[0]
        if kind == "mkdir":
            if fresh.count("/") > 5 or fresh in model.files:
                continue
            lines.append(f"mkdir {fresh}")
            model.dirs.add(fresh)
        elif kind == "write":
            target = rng.choice(files + [fresh]) if files else fresh
            if target in model.dirs:
                continue
            text = "".join(rng.choice("xyz0123456789") for _ in range(rng.randrange(1, 40)))
            lines.append(f"write {target} {text}")
            model.files[target] = len(text)
        elif kind == "pwrite":
            target = rng.choice(files + [fresh]) if files and rng.random() < 0.7 else fresh
            if target in model.dirs:
                continue
            size = model.files.get(target, 0)
            # a bias toward filling the image: one write in four is large
            length = rng.choice([rng.randrange(1, 64), rng.randrange(1, 3000),
                                 rng.randrange(1, 20000), rng.randrange(20000, 80000)])
            length = min(length, largest)
            # one write in five lands past EOF and leaves a hole (#1087);
            # the others are seekwrites, which never pass EOF
            if rng.random() < 0.2:
                offset = size + rng.choice([rng.randrange(1, 1024),
                                            rng.randrange(1024, 40000)])
                if offset + length > MAX_FILE:
                    continue
                lines.append(f"pwrite {target} {offset} {length} {rng.randrange(256)}")
                model.files[target] = max(size, offset + length)
                continue
            offset = rng.choice([0, size, rng.randrange(0, size + 1)])
            if offset + length > MAX_FILE:
                continue
            lines.append(f"seekwrite {target} {offset} {length} {rng.randrange(256)}")
            model.files[target] = max(size, offset + length)
        elif kind == "trunc":
            if not files:
                continue
            target = rng.choice(files)
            lines.append(f"trunc {target}")
            model.files[target] = 0
        elif kind == "unlink":
            if not files:
                continue
            target = rng.choice(files)
            lines.append(f"unlink {target}")
            del model.files[target]
        elif kind == "rmdir":
            candidates = [d for d in dirs if d != ROOT]
            if not candidates:
                continue
            target = rng.choice(candidates)
            lines.append(f"rmdir {target}")
            if not model.children(target):
                model.dirs.discard(target)
        elif kind == "rename_file":
            if not files:
                continue
            source = rng.choice(files)
            target = rng.choice(files + [fresh])
            if target in model.dirs or target == source:
                continue
            lines.append(f"rename {source} {target}")
            model.files[target] = model.files.pop(source)
        elif kind == "rename_dir":
            candidates = [d for d in dirs if d != ROOT and not model.children(d)]
            if not candidates:
                continue
            source = rng.choice(candidates)
            # within its own parent: the kernel does not move a directory
            target = source.rsplit("/", 1)[0] + "/" + name_for(rng)
            if target in model.dirs or target in model.files:
                continue
            lines.append(f"rename {source} {target}")
            model.dirs.discard(source)
            model.dirs.add(target)
        elif kind == "error":
            # the errnos at the leaf: EEXIST, ENOENT, EISDIR, ENOTDIR, ENOTEMPTY
            choice = rng.randrange(5)
            if choice == 0 and len(dirs) > 1:
                lines.append(f"mkdir {rng.choice(dirs[1:])}")
            elif choice == 1:
                lines.append(f"unlink {parent}/zz{rng.randrange(9)}")
            elif choice == 2 and len(dirs) > 1:
                lines.append(f"unlink {rng.choice(dirs[1:])}")
            elif choice == 3 and files:
                lines.append(f"rmdir {rng.choice(files)}")
            elif choice == 4:
                lines.append(f"rmdir {parent}/zz{rng.randrange(9)}")
    return lines


def campaign(seeds, ops, every, first=0, exe=EXE, quiet=False, image=None):
    """Return the first failure as (seed, prefix, problems), or None. IMAGE
    is make_image's arguments, for another geometry than its default."""
    checks = 0
    with tempfile.TemporaryDirectory(prefix="ext2_host_campaign.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine, **(image or {}))
        for seed in range(first, first + seeds):
            lines = generate(seed, ops)
            for prefix in list(range(every, ops, every)) + [ops]:
                problems, _results = compare_run(pristine, lines[:prefix], work, exe)
                checks += 1
                if problems:
                    return (seed, prefix, problems), checks
            if not quiet:
                print(f"ext2-host campaign seed {seed}: {ops} operations, "
                      f"{len(range(every, ops, every)) + 1} checkpoints agree")
    return None, checks


def report_failure(failure):
    seed, prefix, problems = failure
    print(f"FAIL ext2-host campaign: seed {seed}, prefix {prefix} "
          f"(rerun: scripts/ext2_host.py replay {seed} {prefix})", file=sys.stderr)
    for problem in problems[:12]:
        print(f"    {problem}", file=sys.stderr)


# --------------------------------------------------------------- faults

def run_faults(seeds, ops, first=0, exe=EXE, modes=("reject",), image=None):
    """For every operation of each sequence and every disk write it makes
    (all of the first FAULT_DENSE, then at doubling distances), that write
    fails (rejected; torn too with --torn). Each system call must be all or nothing:
    the image must be fsck-clean and equal to host Linux's after the calls
    that succeeded (compare_run with a fault)."""
    checked = 0
    failures = []
    with tempfile.TemporaryDirectory(prefix="ext2_host_faults.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine, **(image or {}))
        for seed in range(first, first + seeds):
            # small files: a fault run fails every write an operation makes,
            # so a large one makes thousands of disk writes to fail
            lines = generate(seed, ops, largest=FAULT_LARGEST)
            for index in range(len(lines)):
                if lines[index].split()[0] in FAULT_KNOWN:
                    continue
                for mode in modes:
                    found, wrong = fail_each_write(pristine, lines[:index + 1], work, exe, mode)
                    checked += found
                    failures += [f"seed {seed} {text}" for text in wrong]
                    if len(failures) >= 10:
                        return checked, failures[:10]
    return checked, failures


def fail_each_write(pristine, lines, work, exe=EXE, mode="reject"):
    """Fail the disk writes of the last of LINES one at a time, each in a run
    of its own; return (how many were failed, what went wrong)."""
    checked = 0
    failures = []
    index = len(lines) - 1
    k = 0
    while True:
        fault = (index, f"fault {k} {mode}")
        problems, _results = compare_run(pristine, lines, work, exe, fault)
        if problems is None:
            return checked, failures
        checked += 1
        if problems:
            failures.append(f"op {index + 1} `{lines[index]}` {fault[1]}: " +
                            "; ".join(problems[:3]))
            if len(failures) >= 10:
                return checked, failures
        k = k + 1 if k < FAULT_DENSE else k * 2


# --------------------------------------------------------------- hostile

HOSTILE_POPULATE = ["mkdir eq/d", "mkdir eq/d/e", "write eq/a hello",
                    "pwrite eq/b 0 20000 3", "pwrite eq/d/c 0 3000 4",
                    "write eq/d/e/f deep", "mkdir eq/g"]


def run_hostile(images, first=0):
    """Corrupt a populated image's metadata at seeded places and walk it."""
    walked = 0
    refused = 0
    failures = []
    with tempfile.TemporaryDirectory(prefix="ext2_host_hostile.") as work:
        base = os.path.join(work, "base.img")
        make_image(base)
        status, _f, results, out = run_program(base, HOSTILE_POPULATE)
        if status != 0 or any(r["errno"] != "0" for r in results):
            raise HostError(f"populating the hostile base failed: {out[-300:]!r}")
        data = bytearray(open(base, "rb").read())
        # the metadata a reader trusts: superblock, group descriptor, the
        # bitmaps, the inode table, and the first directory and indirect
        # blocks (the ones the base's files use)
        regions = [(1024, 1024), (2048, 1024), (3 * 1024, 2 * 1024),
                   (5 * 1024, 24 * 1024), (29 * 1024, 64 * 1024)]
        hostile = os.path.join(work, "hostile.img")
        for index in range(first, first + images):
            rng = random.Random(index)
            mutated = bytearray(data)
            for _ in range(rng.choice([1, 2, 4, 16])):
                start, length = rng.choice(regions)
                at = start + rng.randrange(length)
                mutated[at] = rng.choice([0, 0xFF, rng.randrange(256),
                                          mutated[at] ^ (1 << rng.randrange(8))])
            with open(hostile, "wb") as handle:
                handle.write(mutated)
            status, mount_free, _results, out = run_program(hostile, ["walk"])
            tag = f"image {index}"
            if status == 3 and "mount invalid" in out:
                refused += 1
                continue
            if status != 0:
                failures.append(f"{tag}: status {status}" +
                                (" (kernel_invariant_stop)" if status == STOP_STATUS else "") +
                                f" {out[-200:]!r}")
                continue
            if not re.search(r"^walk dirs=\d+ ", out, re.M):
                failures.append(f"{tag}: the walk did not finish: {out[-200:]!r}")
                continue
            walked += 1
    return walked, refused, failures


# --------------------------------------------------------------- control

PLANT_FROM = """    for index: usize in 0..<EXT2_MAX_WRITE_ALLOCATIONS {
        if (index < allocations.count) {
            let block: usize = ext2_write_allocations_block(slot, allocations,
                    index);
            if (block == 0 || block >= mount.filesystem_blocks) {
                settled = false;"""
PLANT_TO = PLANT_FROM.replace("if (index < allocations.count) {",
                              "if (index + 1 < allocations.count) {", 1)
ROLLBACK_PLANT = ("kernel/fs/ext2/ext2.tkb", PLANT_FROM, PLANT_TO)

# Mutation control: what ext2's file map keeps outlives a write (#2521).
STALE_FROM = """           block_cache_epoch_holds(device.backend, stamp.block, stamp.epoch);"""
STALE_PLANT = ("kernel/drivers/block/memory.tkb", STALE_FROM, "           true;")


def build_mutant(work, plant=ROLLBACK_PLANT):
    """ext2_host.exe with PLANT's change, built from a copy of the tree's .tkb
    sources. The default makes ext2_write_allocations_rollback forget the last
    staged block."""
    planted, plant_from, plant_to = plant
    root = os.path.join(work, "tree")
    for top in ("kernel", "linux_user"):
        for dirpath, _dirs, files in os.walk(os.path.join(REPO, top)):
            for name in files:
                if name.endswith((".tkb", ".S")):
                    source = os.path.join(dirpath, name)
                    target = os.path.join(root, os.path.relpath(source, REPO))
                    os.makedirs(os.path.dirname(target), exist_ok=True)
                    shutil.copyfile(source, target)
    path = os.path.join(root, planted)
    text = open(path).read()
    if text.count(plant_from) != 1:
        raise HostError(f"a planted bug no longer applies to {planted}: update "
                        f"the plant that begins {plant_from.strip()[:60]!r}")
    open(path, "w").write(text.replace(plant_from, plant_to))
    obj = os.path.join(work, "mutant.o")
    exe = os.path.join(work, "mutant.exe")
    takibi = os.path.join(REPO, "_build/default/bin/main.exe")
    subprocess.run([takibi, "linux_user/common_linux/uart.tkb",
                    "linux_user/common_linux/print.tkb",
                    "kernel/lib/execution_model.tkb",
                    "linux_user/ext2_host/host_support.tkb",
                    "linux_user/ext2_host/ram_disk.tkb",
                    "linux_user/ext2_host/ext2_host.tkb",
                    "--arch-dir", "kernel/arch/arm64",
                    "--regions", "--internal-allow-unused", "-o", obj],
                   cwd=root, check=True, capture_output=True)
    stubs = os.path.join(work, "stubs.o")
    subprocess.run(["llvm-mc-20", "--triple=x86_64-pc-linux-gnu", "--filetype=obj",
                    os.path.join(REPO, "linux_user/ext2_host/host_stubs.S"), "-o", stubs],
                   check=True)
    build = os.path.join(REPO, "linux_user/build")
    subprocess.run(["ld.lld-20", "-static", "-nostdlib", "-e", "_start", obj,
                    os.path.join(build, "startup.o"), os.path.join(build, "syscall.o"),
                    stubs, "-o", exe], check=True)
    return exe


def run_control(seeds, ops, every):
    """The planted rollback bug must fail the campaign or the fault run.
    Since #1036 a write(2) claims its blocks one at a time, so ENOSPC alone
    seldom reaches the rollback; a rejected disk write does."""
    with tempfile.TemporaryDirectory(prefix="ext2_host_control.") as work:
        exe = build_mutant(work)
        failure, checks = campaign(seeds, ops, every, exe=exe, quiet=True)
        if failure is None:
            faulted, failures = run_faults(1, 40, exe=exe)
            checks += faulted
            if failures:
                failure = (0, "fault run", failures)
    if failure is None:
        raise HostError(f"the planted rollback bug passed {checks} checks: "
                        "neither the campaign nor the fault run reaches the "
                        "rollback, or sees a leaked block")
    with tempfile.TemporaryDirectory(prefix="ext2_host_control.") as work:
        stale, _costs = read_cost_problems(work, build_mutant(work, STALE_PLANT))
    if not any("read as" in problem for problem in stale):
        raise HostError("a file map that outlives a write passed readcost: no "
                        f"read there meets a stale map ({stale})")
    seed, prefix, problems = failure
    report_pass("ext2-host control",
                f"a rollback that forgets one block fails seed {seed} at {prefix}: "
                f"{problems[0][:120]}", checks=checks)


# --------------------------------------------------------------- self-test

def run_nearfull():
    """GitHub issue #1086: on a nearly full disk, a small write(2) into a
    large file and an append to it succeed, as on Linux. Before the fix
    every write(2) copied the whole file to new blocks first, so both
    answered ENOSPC with far more blocks free than Linux needs."""
    with tempfile.TemporaryDirectory(prefix="ext2_host_nearfull.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine)
        probe = os.path.join(work, "probe.img")
        shutil.copyfile(pristine, probe)
        _, free, _, out = run_program(probe, [])
        if free is None:
            raise HostError("no mount line: " + out[-300:])
        # fillers, then a 200-block file (and its indirect block) that
        # leaves 8 blocks free: less than the file, more than a write needs
        size = 200 * 1024
        spare = free[0] - 8 - 201
        lines = filler_lines(spare)
        fillers = len(lines)
        lines += [f"pwrite {ROOT}/big 0 {size} 1",
                 f"pwrite {ROOT}/big 5000 10 2",
                 f"pwrite {ROOT}/big {size - 3000} 2000 3",
                 f"pwrite {ROOT}/big {size} 1500 4"]
        problems, results = compare_run(pristine, lines, work)
        for line, result in list(zip(lines, results))[fillers:]:
            if result["errno"] != "0":
                problems.append(f"`{line}` answered {result['errno']} with "
                                f"free={result['free']}")
        if problems:
            raise HostError("nearfull (#1086): " + "; ".join(problems))
    report_pass("ext2-host nearfull", f"a {size}-byte file with 8 blocks free takes "
                "an overwrite, a straddling write and an append (#1086)", cases=len(lines) - fillers)


def filler_lines(spare):
    """pwrites of new files that claim exactly SPARE blocks."""
    lines = []
    while spare > 0:
        # An append through an indirect block claims a second block for its
        # copy, so the last blocks go to files with direct blocks only.
        blocks = min(spare, 12) if spare <= 24 else min(spare - 13, 256)
        spare -= blocks + (1 if blocks > 12 else 0)
        lines.append(f"pwrite {ROOT}/fill{len(lines)} 0 {blocks * 1024} 9")
    return lines


def run_fullgroup():
    """GitHub issue #1998: the fixture image is one full block group (8192
    blocks), so its bitmap's last bit is block 8191, in the last byte of the
    bitmap block. Every block can be claimed, the next claim is ENOSPC, and
    every block comes back; Linux and e2fsck agree at both ends."""
    with tempfile.TemporaryDirectory(prefix="ext2_host_fullgroup.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine, blocks=8192, inodes=1024)
        probe = os.path.join(work, "probe.img")
        shutil.copyfile(pristine, probe)
        _, free, _, out = run_program(probe, [])
        if free is None:
            raise HostError("no mount line: " + out[-300:])
        # the superblock's blocks count, blocks per group and block size
        with open(pristine, "rb") as image:
            image.seek(1024)
            words = struct.unpack("<9I", image.read(36))
        problems = []
        if (words[1], words[8], words[6]) != (8192, 8192, 0):
            problems.append(f"the image is not one full group: {words}")
        fill = filler_lines(free[0])
        full, results = compare_run(pristine, fill, work)
        problems += full
        if any(r["errno"] != "0" for r in results) or results[-1]["free"][0] != 0:
            problems.append(f"filling {free[0]} blocks ended with {results[-1]}")
        lines = fill + [f"pwrite {ROOT}/more 0 1 1"] + \
            [f"unlink {ROOT}/fill{index}" for index in range(len(fill))]
        emptied, results = compare_run(pristine, lines, work)
        problems += emptied
        if results[len(fill)]["errno"] != "ENOSPC":
            problems.append(f"a write with no block free answered {results[len(fill)]}")
        if results[-1]["free"][0] != free[0]:
            problems.append(f"{results[-1]['free'][0]} blocks free after the unlinks, "
                            f"{free[0]} before the fill")
        if problems:
            raise HostError("fullgroup (#1998): " + "; ".join(problems))
    report_pass("ext2-host fullgroup", f"all {free[0]} free blocks of a full 8192-block "
                "group are claimed, refused at zero and given back (#1998)",
                cases=len(lines))


# GitHub issue #536: four groups of 256 blocks and 32 inodes. A file of 264
# blocks and its indirect block lies in three of them when the first is
# nearly full.
GROUPS_IMAGE = {"blocks": 1024, "inodes": 128, "group_blocks": 256}


def group_free(image):
    """[(free blocks, free inodes)] of each group, from its descriptor."""
    done = subprocess.run(["dumpe2fs", image], capture_output=True, text=True, check=True)
    return [(int(b), int(i)) for b, i in
            re.findall(r"^\s+(\d+) free blocks, (\d+) free inodes", done.stdout, re.M)]


def run_groups(seeds, ops, fault_ops):
    """GitHub issue #536: a filesystem of several block groups. Inodes and
    blocks are found in the group that owns them, a claim goes on into the
    next group when one is full, and the counts of every group stay right
    (e2fsck checks each), also when a write is rejected in an operation that
    touches the bitmaps of two groups."""
    checks = 0
    spare = GROUPS_IMAGE["inodes"] - 12          # 10 reserved, lost+found, /eq
    with tempfile.TemporaryDirectory(prefix="ext2_host_groups.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine, **GROUPS_IMAGE)
        kernel = os.path.join(work, "kernel.img")
        whole = group_free(pristine)
        if len(whole) != 4:
            raise HostError(f"groups (#536): the image has {len(whole)} groups, not 4")
        # One block of group 0 went to /eq; the lead leaves it ten.
        lead = filler_lines(whole[0][0] - 1 - 10)
        big = f"pwrite {ROOT}/big 0 {264 * 1024} 1"
        # Every inode taken, one of them in the last group, then given back.
        create = [f"mkdir {ROOT}/d{i}" if i % 8 == 0 else f"write {ROOT}/f{i} text{i}"
                  for i in range(spare)]
        remove = [f"rmdir {ROOT}/d{i}" if i % 8 == 0 else f"unlink {ROOT}/f{i}"
                  for i in range(spare)]
        # (name, operations, the free inodes and blocks left in each group)
        rows = [
            ("a file across three groups", lead + [big], lambda now: now[0][0] == 0 and
             now[1][0] == 0 and 0 < now[2][0] < whole[2][0]),
            ("the file unlinked", lead + [big, f"unlink {ROOT}/big"],
             lambda now: now[0][0] == 10 and now[1:] == whole[1:]),
            ("every inode", create, lambda now: [i for _b, i in now] == [0, 0, 0, 0]),
            ("no inode left", create + [f"write {ROOT}/more x"],
             lambda now: [i for _b, i in now] == [0, 0, 0, 0]),
            ("every inode given back", create + remove, lambda now: now[1:] == whole[1:]),
            ("every block", filler_lines(sum(b for b, _i in whole) - 1),
             lambda now: [b for b, _i in now] == [0, 0, 0, 0]),
        ]
        for name, lines, wanted in rows:
            problems, results = compare_run(pristine, lines, work)
            checks += 1
            last = results[-1]["errno"] if results else "no result"
            if last != ("ENOSPC" if name == "no inode left" else "0"):
                problems.append(f"the last operation answered {last}")
            if not wanted(group_free(kernel)):
                problems.append(f"free blocks and inodes by group: {group_free(kernel)}, "
                                f"{whole} before")
            if problems:
                raise HostError(f"groups (#536), {name}: " + "; ".join(problems[:4]))
        # Group 0 left with one free block: a new directory's block and the
        # block its parent grows into then lie in two groups. The names are
        # long, so that the parent is full.
        names = [f"{ROOT}/{'n' * 240}{i}" for i in range(4)]
        fill = [f"write {name} x" for name in names[:3]]
        full = filler_lines(whole[0][0] - 1 - len(fill) - 1)
        for name, lines in (
                ("unlink", lead + [big, f"unlink {ROOT}/big"]),
                ("truncate", lead + [big, f"trunc {ROOT}/big"]),
                ("rename over", lead + [big, f"write {ROOT}/new x",
                                        f"rename {ROOT}/new {ROOT}/big"]),
                ("mkdir", fill + full + [f"mkdir {names[3]}"])):
            if name == "mkdir":
                compare_run(pristine, lines[:-1], work)
                before = group_free(kernel)
                compare_run(pristine, lines, work)
                after = group_free(kernel)
                if not (before[0][0] == 1 and after[0][0] == 0 and
                        after[1][0] < before[1][0]):
                    raise HostError("groups (#536): the mkdir row no longer claims "
                                    f"blocks in two groups: {before} then {after}")
            checked, failures = fail_each_write(pristine, lines, work)
            checks += checked
            if failures or checked == 0:
                raise HostError(f"groups (#536), a rejected write in {name}: " +
                                " | ".join(failures[:3] or ["no write was rejected"]))
    failure, found = campaign(seeds, ops, 50, quiet=True, image=GROUPS_IMAGE)
    checks += found
    if failure:
        raise HostError(f"groups (#536): seed {failure[0]}, prefix {failure[1]}: " +
                        "; ".join(failure[2][:4]))
    checked, failures = run_faults(1, fault_ops, image=GROUPS_IMAGE)
    checks += checked
    if failures:
        raise HostError("groups (#536), rejected writes: " + " | ".join(failures[:3]))
    report_pass("ext2-host groups", "four block groups: inodes and blocks of each are "
                "claimed, refused at zero and given back, and a rejected write leaves "
                "every group's counts right (#536)", checks=checks)


def run_holes():
    """GitHub issue #1087: a write past end of file leaves the skipped
    blocks as holes, as on Linux -- same bytes and the same i_blocks --
    in the direct blocks and under the indirect block, and a later write
    into a hole fills just that block."""
    lines = [f"pwrite {ROOT}/s 5000 10 1",
             f"pwrite {ROOT}/s 40000 100 2",
             f"pwrite {ROOT}/s 1 3 3",
             f"pwrite {ROOT}/s 20000 1500 4",
             f"pwrite {ROOT}/t 200000 10 5",
             f"seekwrite {ROOT}/t 0 10 6"]
    with tempfile.TemporaryDirectory(prefix="ext2_host_holes.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine)
        problems, results = compare_run(pristine, lines, work)
        for line, result in zip(lines, results):
            if result["errno"] != "0":
                problems.append(f"`{line}` answered {result['errno']}")
        if problems:
            raise HostError("holes (#1087): " + "; ".join(problems))
    report_pass("ext2-host holes", "writes past end of file leave holes with "
                "Linux's bytes and i_blocks (#1087)", cases=len(lines))


def run_grown():
    """GitHub issue #1102: a directory keeps the blocks that its entries needed
    once, and rmdir gives back every one of them, or none when a write of it
    is rejected. Four names of 200 bytes fill a block."""
    checked = 0
    with tempfile.TemporaryDirectory(prefix="ext2_host_grown.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine, blocks=1024, inodes=128)
        for names in (5, 9, 72):        # two, three, and eighteen blocks with a pointer block
            files = [f"{ROOT}/d/{'n' * 196}{i:04}" for i in range(names)]
            lines = [f"mkdir {ROOT}/d"] + [f"trunc {name}" for name in files]
            full = lines + [f"rmdir {ROOT}/d"]
            empty = lines + [f"unlink {name}" for name in files]
            problems, results = compare_run(pristine, full, work)
            if results[-1]["errno"] != "ENOTEMPTY":
                problems.append(f"a full directory answered {results[-1]['errno']}")
            again, results = compare_run(pristine, empty + [
                f"rmdir {ROOT}/d", f"mkdir {ROOT}/d", f"rmdir {ROOT}/d"], work)
            problems += again
            before, kept, gone = results[0], results[len(empty) - 1], results[len(empty)]
            grown = before["free"][0] - kept["free"][0]
            if grown != (names - 1) // 4 + (1 if names > 48 else 0):
                problems.append(f"{names} names left {grown} more blocks in the directory")
            if gone["errno"] != "0" or gone["free"] != (before["free"][0] + 1,
                                                        before["free"][1] + 1):
                problems.append(f"rmdir answered {gone['errno']} with {gone['free']} free, "
                                f"{before['free']} after the mkdir")
            found, wrong = fail_each_write(pristine, empty + [f"rmdir {ROOT}/d"], work)
            checked += found
            problems += wrong
            if problems:
                raise HostError(f"grown (#1102), {names} names: " + "; ".join(problems[:4]))
    report_pass("ext2-host grown", "rmdir gives back every block of an empty directory that "
                f"grew, and none when one of its {checked} writes is rejected (#1102)",
                faults=checked)


LINKS_SETUP = [f"write {ROOT}/a hello", f"pwrite {ROOT}/big 0 20000 3", f"mkdir {ROOT}/d",
               f"symlink {ROOT}/short 59", f"symlink {ROOT}/long 60", f"link {ROOT}/a {ROOT}/d/a"]
LINKS_OPS = (
    f"symlink {ROOT}/s 1", f"symlink {ROOT}/d/s 59", f"symlink {ROOT}/s 60",
    f"symlink {ROOT}/d/s 1023", f"link {ROOT}/a {ROOT}/b", f"link {ROOT}/big {ROOT}/d/b",
    f"link {ROOT}/short {ROOT}/d/b", f"link {ROOT}/long {ROOT}/b", f"unlink {ROOT}/short",
    f"unlink {ROOT}/long", f"unlink {ROOT}/a", f"rename {ROOT}/short {ROOT}/d/t",
    f"rename {ROOT}/long {ROOT}/big", f"rename {ROOT}/big {ROOT}/long",
    f"rename {ROOT}/a {ROOT}/short", f"rename {ROOT}/a {ROOT}/d/a")
LINKS_REFUSED = (
    (f"symlink {ROOT}/a 3", "EEXIST"), (f"symlink {ROOT}/d 3", "EEXIST"),
    (f"symlink {ROOT}/no/s 3", "ENOENT"), (f"link {ROOT}/no {ROOT}/b", "ENOENT"),
    (f"link {ROOT}/a {ROOT}/short", "EEXIST"), (f"link {ROOT}/d {ROOT}/b", "EPERM"),
    (f"link {ROOT}/a {ROOT}/big/b", "ENOTDIR"), (f"rename {ROOT}/long {ROOT}/d", "EISDIR"))


def symlink_targets(image):
    """{path: target} of every symlink under ROOT, as debugfs reads them."""
    found = {}
    for directory, entries in ext2_eq.walk(image, "/" + ROOT).items():
        for name, (_inode, mode, size) in entries.items():
            if stat.S_ISLNK(mode):
                path = f"{directory}/{name}"
                out, _err = ext2_eq.debugfs(image, [f"stat {path}"])
                fast = re.search(r'^Fast link dest: "(.*)"$', out, re.M)
                if fast:
                    found[path] = fast.group(1)
                else:
                    with tempfile.NamedTemporaryFile() as block:
                        ext2_eq.debugfs(image, [f"dump {path} {block.name}"])
                        found[path] = block.read().decode("ascii", "replace")[:size]
    return found


def run_links():
    """GitHub issues #2628 and #2629. compare_run has e2fsck and the tree of
    host Linux, link counts, sectors and targets included. Each operation that succeeds runs again with every write rejected."""
    checked = 0
    with tempfile.TemporaryDirectory(prefix="ext2_host_links.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine)
        for op in LINKS_OPS:
            problems, results = compare_run(pristine, LINKS_SETUP + [op], work)
            if results[-1]["errno"] != "0":
                problems.append(f"answered {results[-1]['errno']}")
            found, wrong = fail_each_write(pristine, LINKS_SETUP + [op], work)
            checked += found
            problems += wrong
            if problems:
                raise HostError(f"links (#2628), `{op}`: " + "; ".join(problems[:4]))
        lines = LINKS_SETUP + [op for op, _errno in LINKS_REFUSED]
        problems, results = compare_run(pristine, lines, work)
        for (op, wanted), result in zip(LINKS_REFUSED, results[len(LINKS_SETUP):]):
            if result["errno"] != wanted:
                problems.append(f"`{op}` answered {result['errno']}, not {wanted}")
        # A block of extended attributes is in i_blocks too, and the target is
        # in the inode all the same.
        named = os.path.join(work, "named.img")
        shutil.copyfile(pristine, named)
        ext2_eq.debugfs(named, ["feature ext_attr", "symlink /named .", "ea_set /named user.a b"], write=True)
        _more, results = compare_run(named, ["mkdir named/made", "rmdir made"], work)
        if [result["errno"] for result in results] != ["0", "0"]:
            problems.append(f"a symlink with attributes answered {results}")
        full = os.path.join(work, "full.img")
        shutil.copyfile(pristine, full)
        with tempfile.NamedTemporaryFile() as text:
            ext2_eq.debugfs(full, [f"write {text.name} /many", "sif /many links_count 32000"], write=True)
        _more, results = compare_run(full, ["link many more"], work)
        if [result["errno"] for result in results] != ["EMLINK"]:
            problems.append(f"a 32001st link answered {results}")
        # Everything given back: what is left is what the setup's files had.
        again = LINKS_SETUP + [f"unlink {ROOT}/{name}" for name in
                               ("short", "long", "d/a", "a", "big")] + [f"rmdir {ROOT}/d"]
        more, results = compare_run(pristine, [f"mkdir {ROOT}/e"] + again, work)
        problems += more
        if results[-1]["free"] != results[0]["free"]:
            problems.append(f"{results[-1]['free']} free at the end, {results[0]['free']} before")
        if problems:
            raise HostError("links (#2628): " + "; ".join(problems[:4]))
    report_pass("ext2-host links", f"{len(LINKS_OPS)} operations on symlinks and hard links leave "
                f"host Linux's tree, and the old one when one of {checked} writes is rejected "
                "(#2628)", faults=checked)


WALL_CLOCK_EPOCH = 1700000000   # kernel/lib/wall_clock.tkb fallback epoch
TIMES_SPACING = 0.012           # past the tick host Linux stamps files with
TIMES_OPS = (
    f"mkdir {ROOT}/d", f"trunc {ROOT}/f", f"pwrite {ROOT}/f 0 1000 1",
    f"mkdir {ROOT}/e", f"mkdir {ROOT}/e/s", f"trunc {ROOT}/e/g",
    f"write {ROOT}/h text", f"trunc {ROOT}/h", f"trunc {ROOT}/h",
    f"rename {ROOT}/e/g {ROOT}/d/g", f"write {ROOT}/old gone",
    f"rename {ROOT}/f {ROOT}/old", f"unlink {ROOT}/h", f"rmdir {ROOT}/e/s",
    f"pwrite {ROOT}/d/g 5000 10 2", f"rename {ROOT}/d/g {ROOT}/d/k")


COST_RE = re.compile(r"^readcost (\S+) bytes=(\d+) sum=(\d+) reads=(\d+) errors=(\d+)$", re.M)


ATTR_SETUP = [f"write {ROOT}/a hello", f"attr {ROOT}/a k 9", f"mkdir {ROOT}/d", f"attr {ROOT}/d k 500",
              f"attr {ROOT}/d other 1", f"pwrite {ROOT}/big 0 20000 3", f"attr {ROOT}/big k 0"]
ATTR_OPS = (
    f"attr {ROOT}/a k 9", f"attr {ROOT}/a k 40", f"attr {ROOT}/a k 0", f"attr {ROOT}/a longer-name 300",
    f"attr {ROOT}/a b 4", f"attr {ROOT}/d k 1", f"unattr {ROOT}/a k", f"unattr {ROOT}/d k",
    f"write {ROOT}/a again", f"trunc {ROOT}/big", f"pwrite {ROOT}/a 0 20000 4", f"unlink {ROOT}/a",
    f"unlink {ROOT}/big", f"rmdir {ROOT}/d", f"rename {ROOT}/a {ROOT}/big", f"rename {ROOT}/a {ROOT}/b",
    f"link {ROOT}/a {ROOT}/d/a", f"mkdir {ROOT}/d/in")
# Linux says ENOSPC here as well on an ext2 of this block size (ext2_xattr_set).
ATTR_REFUSED = ((f"unattr {ROOT}/a none", "ENODATA"), (f"unattr {ROOT}/no k", "ENOENT"),
                (f"attr {ROOT}/a big 980", "ENOSPC"), (f"attr {ROOT}/d other 480", "ENOSPC"))
# One block of attributes for two files, as Linux leaves them: each operation,
# and the attributes of /one and /two after it.
ATTR_SHARED = (
    ("attr one a 3", ["abc"], ["shared"]), ("attr two b 1", ["shared"], ["shared", "a"]),
    ("unattr one a", [], ["shared"]), ("unlink one", [], ["shared"]), ("attr one a 0", [""], ["shared"]),
    ("trunc one", ["shared"], ["shared"]))


def image_attributes(image, top="/" + ROOT):
    """{path: {name: value}} of what has any under TOP, as debugfs reads them."""
    paths = []
    for directory, entries in ext2_eq.walk(image, top).items():
        paths += [directory] + [f"{directory}/{name}".replace("//", "/") for name in entries]
    out, _err = ext2_eq.debugfs(image, [f"ea_list {path}" for path in paths])
    names = []
    for path, section in zip(paths, re.split(r"^debugfs: ea_list .*$", out, flags=re.M)[1:]):
        names += [(path, name) for name in re.findall(r"^  (\S+) \(\d+\)", section, re.M)]
    out, _err = ext2_eq.debugfs(image, [f"ea_get {path} {name}" for path, name in names])
    found = {}
    for (path, name), section in zip(names, re.split(r"^debugfs: ea_get .*$", out, flags=re.M)[1:]):
        found.setdefault(path, {})[name] = (re.findall(r'= "(.*)"$', section.strip()) + [""])[0]
    return found


def shared_attributes(pristine, work):
    """ATTR_SHARED, then the same with each write rejected, torn ones left to
    the block layer's own tests: the old attributes or the new, and e2fsck's
    count of who uses the block. Answers as fail_each_write does."""
    shared = os.path.join(work, "shared.img")
    shutil.copyfile(pristine, shared)
    ext2_eq.debugfs(shared, ["feature ext_attr", "write /dev/null one", "write /dev/null two", 'ea_set /one user.a "shared"',
                             "set_inode_field /two blocks 2"], write=True)
    out, _err = ext2_eq.debugfs(shared, ["stat /one"])
    block = int(re.search(r"^File ACL: (\d+)", out, re.M).group(1))
    ext2_eq.debugfs(shared, [f"set_inode_field /two file_acl {block}"], write=True)
    with open(shared, "r+b") as image:
        image.seek(block * 1024 + 4)
        image.write((2).to_bytes(4, "little"))
    if fsck(shared)[0] != 0:
        raise HostError("attributes (#2657): the shared block's image is not clean")
    kernel = os.path.join(work, "kernel.img")
    checked = 0
    wrong = []
    for op, one, two in ATTR_SHARED:
        fault = None
        while True:
            shutil.copyfile(shared, kernel)
            lines = [op] if fault is None else [f"fault {fault} reject", op]
            status, _free, results, out = run_program(kernel, lines)
            if fault is not None and not re.search(r"^fault injected=1", out, re.M):
                break
            read = image_attributes(kernel, "/")
            found = [list(read.get(path, {}).values()) for path in ("/one", "/two")]
            wanted = [one, two] if results[-1]["errno"] == "0" else [["shared"], ["shared"]]
            clean, report = fsck(kernel)
            if status != 0 or clean != 0 or found != wanted or (fault is None and results[-1]["errno"] != "0"):
                wrong.append(f"`{op}` with write {fault} rejected: {results[-1]['errno']}, {found}, not "
                             f"{wanted}; e2fsck {clean}: {report[-200:]!r}")
            checked += fault is not None
            fault = 0 if fault is None else fault + 1
    return checked, wrong


def hostile_attributes(pristine, work, images=400):
    """Bytes of a block of attributes changed at seeded places: an operation
    answers an error or does it, and no invariant of the kernel stops it."""
    image = os.path.join(work, "attributes.img")
    shutil.copyfile(pristine, image)
    run_program(image, ["write a b", "attr a k 30", "attr a longer 7", "attr a z 90"])
    out, _err = ext2_eq.debugfs(image, ["stat /a"])
    start = int(re.search(r"^File ACL: (\d+)", out, re.M).group(1)) * 1024
    with open(image, "rb") as handle:
        data = handle.read()
    wrong = []
    for index in range(images):
        rng = random.Random(index)
        mutated = bytearray(data)
        for _ in range(rng.choice([1, 2, 4])):
            # the header and the three entries, all a walk of them trusts
            mutated[start + rng.randrange(32 + 3 * 24)] = rng.choice([0, 0xFF, rng.randrange(256)])
        with open(image, "wb") as handle:
            handle.write(mutated)
        op = ("attr a k 31", "unattr a longer", "attr a new 200", "trunc a", "unlink a")[index % 5]
        status, _free, _results, out = run_program(image, [op])
        if status != 0:
            wrong.append(f"hostile attributes {index} `{op}`: status {status} {out[-200:]!r}")
    return wrong


def run_attributes():
    """GitHub issue #2657, as run_links: debugfs and e2fsck read what the
    kernel wrote, and every write of each operation is rejected in turn."""
    checked = 0
    problems = []
    with tempfile.TemporaryDirectory(prefix="ext2_host_attributes.") as work:
        pristine = os.path.join(work, "pristine.img")
        make_image(pristine)
        for op in ATTR_OPS:
            problems, results = compare_run(pristine, ATTR_SETUP + [op], work)
            if results[-1]["errno"] != "0":
                problems.append(f"answered {results[-1]['errno']}")
            found, wrong = fail_each_write(pristine, ATTR_SETUP + [op], work)
            checked += found
            problems += wrong
            if problems:
                raise HostError(f"attributes (#2657), `{op}`: " + "; ".join(problems[:4]))
        kernel = os.path.join(work, "refused.img")
        for op, wanted in ATTR_REFUSED:
            shutil.copyfile(pristine, kernel)
            _status, _free, results, _out = run_program(kernel, ATTR_SETUP + [op])
            if results[-1]["errno"] != wanted:
                problems.append(f"`{op}` answered {results[-1]['errno']}, not {wanted}")
            if results[-1]["free"] != results[-2]["free"] or fsck(kernel)[0] != 0:
                problems.append(f"`{op}` was refused and left a change")
        found, wrong = shared_attributes(pristine, work)
        checked += found
        problems += wrong + hostile_attributes(pristine, work)
        if problems:
            raise HostError("attributes (#2657): " + "; ".join(problems[:4]))
    report_pass("ext2-host attributes", f"{len(ATTR_OPS) + len(ATTR_SHARED)} operations with extended "
                f"attributes leave what host Linux has, and the old ones when one of {checked} writes "
                "is rejected (#2657)", faults=checked)


def walk_sum(data):
    """ext2_host.tkb's walk_sum of a file's bytes."""
    total = 0
    for byte in data:
        total = (total * 33 + byte) & 0xFFFFFFFF
    return total


def read_cost_limit(size):
    """The most blocks a sequential read of a dense file may copy (#2521): its
    data, the group descriptor and the inode's table block once, the singly
    indirect block once, and for each pointer block under the doubly indirect
    one, that block and the entry that names it."""
    data = (size + 1023) // 1024
    second = max(0, data - (12 + 256) + 255) // 256
    return data + 2 + (1 if data > 12 else 0) + 2 * second


def read_cost_problems(work, exe=EXE):
    """What is wrong with READ_COST's reads, and (path, blocks, copies) each.
    The second half is what a kept inode or pointer block must not survive: a
    replaced block, a longer file, a truncate, a freed inode and freed blocks
    that another file takes, and another file read in between."""
    pristine = os.path.join(work, "readcost.img")
    make_image(pristine, blocks=8192)
    held = {"/dind": pattern(0, 700 * 1024 + 5, 1), "/tiny": pattern(0, 900, 2)}
    for path, data in held.items():
        planted = os.path.join(work, "planted")
        with open(planted, "wb") as handle:
            handle.write(data)
        subprocess.run(["debugfs", "-w", "-R", f"write {planted} {path}", pristine],
                       check=True, capture_output=True)
    lines, want = [], []

    def read(path):
        lines.append(f"readcost {path[1:]}")
        want.append((path, held[path]))

    def write(path, offset, length, seed):
        lines.append(f"pwrite {path[1:]} {offset} {length} {seed}")
        old = held.get(path, b"")
        held[path] = old[:offset] + pattern(offset, length, seed) + old[offset + length:]

    one, two = f"/{ROOT}/one", f"/{ROOT}/two"
    read("/dind")
    read("/tiny")
    read("/dind")
    write(one, 0, 200 * 1024, 3)
    read(one)
    write(one, 100 * 1024, 1024, 4)
    read(one)
    write(one, 3 * 1024, 1024, 5)
    read(one)
    write(one, 200 * 1024, 30 * 1024, 6)
    read(one)
    lines.append(f"trunc {one[1:]}")
    held[one] = b""
    read(one)
    write(one, 0, 50 * 1024, 7)
    read(one)
    lines.append(f"unlink {one[1:]}")
    write(two, 0, 60 * 1024, 8)
    read(two)
    lines.append("unlink dind")
    write(one, 0, 260 * 1024, 9)
    read(one)
    read(two)
    status, _free, results, out = run_program(pristine, lines, exe)
    problems = [f"`{r['op']}` answered {r['errno']}" for r in results if r["errno"] != "0"]
    if status != 0:
        problems.append(f"the program ended with {status}: {out[-300:]}")
    seen = COST_RE.findall(out)
    if len(seen) != len(want):
        problems.append(f"{len(seen)} of {len(want)} reads answered: {out[-300:]}")
    costs = []
    for (path, data), (name, size, total, reads, errors) in zip(want, seen):
        limit = read_cost_limit(len(data))
        if (name, int(size), int(total), int(errors)) != (path[1:], len(data), walk_sum(data), 0):
            problems.append(f"{path}, {len(data)} bytes with sum {walk_sum(data)}, was "
                            f"read as {size} bytes with sum {total}, {errors} errors")
        elif int(reads) > limit:
            problems.append(f"reading {path} copied {reads} blocks; {limit} is the "
                            f"most for {len(data)} bytes (#2521)")
        costs.append((path, (len(data) + 1023) // 1024, int(reads)))
    return problems, costs


def run_read_cost():
    with tempfile.TemporaryDirectory(prefix="ext2_host_readcost.") as work:
        problems, costs = read_cost_problems(work)
    if problems:
        raise HostError("readcost (#2521): " + "; ".join(problems))
    path, blocks, reads = costs[0]
    report_pass("ext2-host readcost", f"a sequential read of {path}'s {blocks} blocks copies "
                f"{reads}; {len(costs)} reads between writes, truncates and unlinks each "
                "within their limit and right to the byte (#2521)", reads=len(costs))


def tree_times(tree):
    """{path: (change, modification)} of ROOT in a host directory, in ns."""
    top = os.path.join(tree, ROOT)
    paths = [top] + [os.path.join(where, name) for where, dirs, files in os.walk(top)
                     for name in dirs + files]
    return {os.path.relpath(path, tree): (os.stat(path).st_ctime_ns, os.stat(path).st_mtime_ns)
            for path in paths}


def image_times(image, paths):
    """{path: (access, change, modification)} of PATHS, seconds of uptime."""
    out, _err = ext2_eq.debugfs(image, [f'stat "/{path}"' for path in paths])
    found = [int(value, 16) - WALL_CLOCK_EPOCH
             for value in re.findall(r"^ *[acm]time: 0x([0-9a-f]+)", out, re.M)]
    order = re.findall(r"^ *([acm])time: ", out, re.M)
    if order != ["c", "a", "m"] * len(paths):
        raise HostError(f"debugfs stat printed the times {order} for {len(paths)} paths")
    return {path: (found[3 * i + 1], found[3 * i], found[3 * i + 2])
            for i, path in enumerate(paths)}


def run_times():
    """GitHub issue #2165: each operation stamps the inodes host Linux
    stamps, with the time it ran at, and an operation whose write is
    rejected leaves every time as it was. Operation I runs at I * 100 s; on
    host Linux an inode is stamped when its times moved."""
    problems = []
    undone = 0
    with tempfile.TemporaryDirectory(prefix="ext2_host_times.") as work:
        image = os.path.join(work, "kernel.img")
        trial = os.path.join(work, "trial.img")
        tree = os.path.join(work, "tree")
        make_image(image)
        os.makedirs(os.path.join(tree, ROOT))
        run_program(image, [])
        # What the operations so far leave: the setup ran at uptime 0.
        expected = {ROOT: (0, 0, 0)}
        for index, op in enumerate(TIMES_OPS):
            now = (index + 1) * 100
            # Every write of the operation rejected in turn, on a copy.
            skip = 0
            while True:
                shutil.copyfile(image, trial)
                out = run_program(trial, [f"clock {now}", f"fault {skip} reject", op])[3]
                if "fault injected=" not in out:
                    break
                skip += 1
                # Past the commit the operation happened; and `write` is two
                # system calls, of which the open(2) may have.
                if f"{op} -> 0" in out or (op.startswith("write ") and "written=" in out):
                    continue
                undone += 1
                left = image_times(trial, sorted(expected))
                if left != expected:
                    problems.append(f"`{op}`, write {skip - 1} rejected: times {left}, "
                                    f"before {expected}")
            time.sleep(TIMES_SPACING)
            before = tree_times(tree)
            answer = linux_apply(tree, op)
            after = tree_times(tree)
            if answer != "0":
                raise HostError(f"times: host Linux answered {answer} to `{op}`")
            if op.startswith("rename"):
                _name, old, new = op.split()
                before[new] = before.pop(old)
                expected[new] = expected.pop(old)
            for path in after:
                if path not in before:
                    expected[path] = (now, now, now)
                else:
                    moved = [a != b for a, b in zip(after[path], before[path])]
                    access, change, content = expected[path]
                    expected[path] = (access, now if moved[0] else change,
                                      now if moved[1] else content)
            expected = {path: times for path, times in expected.items() if path in after}
            out = run_program(image, [f"clock {now}", op])[3]
            if f"{op} -> 0" not in out:
                raise HostError(f"times: `{op}` failed:\n{out}")
            found = image_times(image, sorted(expected))
            for path, times in sorted(expected.items()):
                if found[path] != times:
                    problems.append(f"after `{op}` at {now}: {path} has (access, change, "
                                    f"modification) {found[path]}, host Linux {times}")
            expected = found
        status, text = fsck(image)
        if status != 0:
            problems.append(f"fsck: {text.strip()[-300:]}")
    if problems:
        raise HostError("times (#2165): " + "; ".join(problems[:8]))
    report_pass("ext2-host times", f"{len(TIMES_OPS)} operations stamp the inodes host Linux "
                f"stamps, and {undone} rejected writes leave every time alone (#2165)",
                cases=len(TIMES_OPS), failed_writes=undone)


def self_test():
    match = RESULT_RE.match("3 pwrite eq/a 0 10 1 -> ENOSPC written=4 free=2/9")
    assert match and match.group(3) == "ENOSPC" and match.group(4) == "4", match
    assert RESULT_RE.match("1 mkdir eq/a -> 0 free=700/90")
    operations = ["mkdir eq/a", "mkdir eq/b"]
    first = {"line": 1, "op": operations[0]}
    second = {"line": 2, "op": operations[1]}
    assert result_sequence_error(operations, [first, second]) is None
    assert result_sequence_error(operations, [second, first]).startswith("result 1:")
    assert result_sequence_error(operations, [first, {**second, "line": 1}]).startswith("result 2:")
    assert result_sequence_error(operations, [first, {**second, "op": operations[0]}]).startswith("result 2:")
    assert result_sequence_error(operations, [first, {**second, "line": 3}], 1) is None
    assert result_sequence_error(operations, [first, second], 1).startswith("result 2:")
    assert pattern(0, 2, 0) == bytes([7, 38]), pattern(0, 2, 0)
    a, b = generate(5, 60), generate(5, 60)
    assert a == b and len(a) == 60, "the generator is not a function of its seed"
    for line in a:
        words = line.split()
        if words[0] == "seekwrite":
            assert int(words[2]) + int(words[3]) <= MAX_FILE, line
    with tempfile.TemporaryDirectory(prefix="ext2_host_selftest.") as tree:
        os.mkdir(os.path.join(tree, ROOT))
        assert linux_apply(tree, f"mkdir {ROOT}/d") == "0"
        assert linux_apply(tree, f"mkdir {ROOT}/d") == "EEXIST"
        assert linux_apply(tree, f"pwrite {ROOT}/d/f 5 3 1") == "0"
        assert open(os.path.join(tree, ROOT, "d/f"), "rb").read() == \
            b"\0" * 5 + pattern(5, 3, 1)
        assert linux_apply(tree, f"rmdir {ROOT}/d") == "ENOTEMPTY"
        kernel = {"errno": "ENOSPC", "written": 1024, "free": (900, 50)}
        assert linux_apply(tree, f"pwrite {ROOT}/h 0 4000 2",
                           {"errno": "ENOSPC", "written": None, "free": (0, 0)}) == "ENOSPC"
        assert not os.path.exists(os.path.join(tree, ROOT, "h"))
        assert linux_apply(tree, f"pwrite {ROOT}/g 0 4000 2", kernel) \
            .startswith("ENOSPC unjustified")
        kernel["free"] = (1, 50)
        assert linux_apply(tree, f"pwrite {ROOT}/g 0 4000 2", kernel) == "ENOSPC"
        assert os.path.getsize(os.path.join(tree, ROOT, "g")) == 1024
    rows = ext2_eq.parse("row r match -\nmkdir r\nfill r/f 2\nfiles r 2\n")
    lines, spans, skipped = eq_lines(rows)
    assert lines == [f"mkdir {ROOT}/r", f"trunc {ROOT}/r/f", f"pwrite {ROOT}/r/f 0 2048 1",
                     f"trunc {ROOT}/r/{ext2_eq.LONG}0", f"trunc {ROOT}/r/{ext2_eq.LONG}1"], lines
    assert spans == [(0, 5)]
    copy = ext2_eq.parse("row r match -\ncopy r/dst r/src\n")
    assert eq_lines(copy) == ([f"trunc {ROOT}/r/dst",
                               f"overwrite {ROOT}/r/dst {ROOT}/r/src"], [(0, 2)], [])
    lookup = ext2_eq.parse("row r match -\nwrite r/f x\ncat r/f\nreadlink r/f\n")
    assert eq_lines(lookup) == ([f"write {ROOT}/r/f x"], [(0, 1)], ["r"])
    report_pass("ext2-host self-test", "result parser, pattern, generator, Linux oracle, "
                "ENOSPC justification and ops.eq translation", cases=8)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="mode", required=True)
    p = sub.add_parser("eq")
    p.add_argument("ops")
    for name in ("campaign", "faults", "control"):
        p = sub.add_parser(name)
        p.add_argument("--seeds", type=int, default=6 if name != "faults" else 1)
        p.add_argument("--ops", type=int, default=150 if name != "faults" else 40)
        p.add_argument("--every", type=int, default=50)
        p.add_argument("--first", type=int, default=0)
        if name == "faults":
            p.add_argument("--torn", action="store_true",
                           help="also record what torn writes leave (#1089: outside "
                                "the recovery model; reported, never failed)")
    p = sub.add_parser("replay")
    p.add_argument("seed", type=int)
    p.add_argument("length", type=int)
    p = sub.add_parser("hostile")
    p.add_argument("--images", type=int, default=200)
    p.add_argument("--first", type=int, default=0)
    sub.add_parser("self-test")
    sub.add_parser("nearfull")
    sub.add_parser("fullgroup")
    sub.add_parser("grown")
    sub.add_parser("links")
    sub.add_parser("attributes")
    sub.add_parser("holes")
    sub.add_parser("readcost")
    p = sub.add_parser("groups")
    p.add_argument("--seeds", type=int, default=2)
    p.add_argument("--ops", type=int, default=100)
    p.add_argument("--fault-ops", type=int, default=8)
    sub.add_parser("times")
    args = parser.parse_args(argv[1:])
    try:
        if args.mode == "self-test":
            self_test()
        elif args.mode == "nearfull":
            run_nearfull()
        elif args.mode == "fullgroup":
            run_fullgroup()
        elif args.mode == "grown":
            run_grown()
        elif args.mode == "links":
            run_links()
        elif args.mode == "attributes":
            run_attributes()
        elif args.mode == "holes":
            run_holes()
        elif args.mode == "readcost":
            run_read_cost()
        elif args.mode == "groups":
            run_groups(args.seeds, args.ops, args.fault_ops)
        elif args.mode == "times":
            run_times()
        elif args.mode == "eq":
            run_eq(args.ops)
        elif args.mode == "campaign":
            failure, checks = campaign(args.seeds, args.ops, args.every, args.first)
            if failure:
                report_failure(failure)
                return 1
            report_pass("ext2-host campaign",
                        f"{args.seeds} seeds x {args.ops} operations, {checks} checkpoints "
                        "fsck-clean and equal to host Linux", checkpoints=checks)
        elif args.mode == "replay":
            lines = generate(args.seed, args.length)
            with tempfile.TemporaryDirectory(prefix="ext2_host_replay.") as work:
                pristine = os.path.join(work, "pristine.img")
                make_image(pristine)
                problems, results = compare_run(pristine, lines, work)
            for line, result in zip(lines, results):
                print(f"{line} -> {result['errno']} free={result['free']}")
            for problem in problems:
                print(f"PROBLEM {problem}")
            return 1 if problems else 0
        elif args.mode == "faults":
            checked, failures = run_faults(args.seeds, args.ops, args.first,
                                           modes=("reject",))
            if failures:
                print("FAIL ext2-host faults:", file=sys.stderr)
                for failure in failures[:20]:
                    print(f"    {failure}", file=sys.stderr)
                return 1
            if args.torn:
                # GitHub issue #1089 (A): a torn write is outside the
                # recovery model, as on Linux ext2, so its findings are a
                # record, not a verdict.
                torn_checked, torn = run_faults(args.seeds, args.ops, args.first,
                                                modes=("torn",))
                print(f"RECORDED ext2-host torn writes: {torn_checked} torn writes, "
                      f"{len(torn)} left the image unlike its all-or-nothing "
                      "result (outside the recovery model, #1089)")
                for finding in torn[:20]:
                    print(f"    {finding}")
            report_pass("ext2-host faults",
                        f"{checked} failed writes "
                        f"(rejected) across "
                        f"{args.seeds} x {args.ops} operations: each failed its "
                        "operation and left the image fsck-clean and as before "
                        "(after ext2_recover where it fenced)",
                        failed_writes=checked)
        elif args.mode == "hostile":
            walked, refused, failures = run_hostile(args.images, args.first)
            if failures:
                print("FAIL ext2-host hostile:", file=sys.stderr)
                for failure in failures[:20]:
                    print(f"    {failure}", file=sys.stderr)
                return 1
            report_pass("ext2-host hostile",
                        f"{args.images} corrupted images: {walked} walked to the end, "
                        f"{refused} refused at mount, none stopped",
                        walked=walked)
        elif args.mode == "control":
            run_control(args.seeds, args.ops, args.every)
    except (HostError, ext2_eq.EqError) as error:
        print(f"FAIL ext2-host: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
