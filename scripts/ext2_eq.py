#!/usr/bin/env python3
"""ext2 equivalence, tier B (GitHub issue #1034): one operation script,
replayed by the kernel and by host Linux, compared logically on disk.

The operation script (kernel/tests/ext2_eq/ops.eq) is a list of rows. Each
row names the issue it stands for and whether the kernel's result is
expected to MATCH the oracle or to DIFFER from it (a known, open
divergence). The verdict is per row, and an unexpected outcome in either
direction fails: a fix flips its row in the same commit, and a regression
of a matching row is caught.

Two oracles, never a hand:

- syscall semantics: host Linux. The generated shell script runs under the
  pinned aarch64 BusyBox through qemu-aarch64 (user mode, so every syscall
  is the host Linux kernel's) on a scratch directory. Its log -- each
  operation's exit status and the type of the path afterwards -- is the
  expected log. `host` regenerates it and `check-expected` refuses a
  committed kernel/tests/ext2_eq/host.expected that differs (linuxcheck).
- on-disk result: libext2fs. The tree host Linux left (types, modes,
  sizes, contents, hard links) is written with `debugfs -w` onto a copy of
  the pristine fixture image, under the image build's fixed
  E2FSPROGS_FAKE_TIME. The kernel's image is the lane's disk after the
  guest ran the same script.

`compare` judges each row on: its log lines against the host log; and,
for every path under the row's directory in both images, type, mode, size,
link count, i_blocks (regular files) and content bytes, plus the set of
names in each directory. Byte-identical images are not required: block
numbers and directory sizes are the allocator's choice. Times are not
compared. Two whole-image rows close the comparison: the superblock and
group-descriptor free counts equal the bitmaps' (`counters`), and every
allocated block and inode is reachable from the tree (`conservation`:
free blocks in the bitmap plus the 1 KiB blocks of every reachable inode
is the same number in both images, and likewise for inodes), which is
where a block leaked by an unlink or truncate shows.

Usage:
  ext2_eq.py gen-sh OPS OUT                 the guest/host shell script
  ext2_eq.py host OPS BUSYBOX               run it on host Linux; prints log
  ext2_eq.py check-expected OPS BUSYBOX EXPECTED
  ext2_eq.py replay OPS BUSYBOX PRISTINE OUT
  ext2_eq.py compare OPS EXPECTED KERNEL_IMAGE HOST_IMAGE
  ext2_eq.py fixture OUT                    the sparse doubly-indirect fixture
  ext2_eq.py fixture-links IMAGE            plant the symlink row's links
  ext2_eq.py self-test
"""

import os
import re
import resource
import shutil
import stat
import subprocess
import sys
import tempfile

from pass_line import report_pass

ROOT = "lib/eq"      # the subtree every row lives under, on both sides
LOG = "eq-log"       # the guest's log, beside ROOT in the image root
FAKE_TIME = "1700000000"
NAME_RE = re.compile(r"^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$")
TEXT_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
FILL_MAX = 1024     # KiB; the source, the BusyBox binary, is over 1 MiB
LONG = "n" * 200     # a long entry name: four to a 1 KiB directory block
# GitHub issue #1021: the doubly-indirect fixture `adopt` moves into a row.
# The kernel writes no file past the singly-indirect range, and the image
# has fewer free blocks than a dense doubly-indirect file, so the comparing
# lane's runner (scripts/run_kernel_qemutest.sh) plants this sparse file on
# its own disk copy with debugfs, written by `ext2_eq.py fixture`; the host
# side seeds the same file. (offset KiB, byte) for each 1 KiB data block:
# a direct block, one under the singly-indirect block, and two under the
# doubly-indirect block's first second-level block -- 7 blocks in all.
DIND_FIXTURE = "lib/ext2-eq-dind"
DIND_BLOCKS = ((0, 0x41), (12, 0x42), (268, 0x43), (269, 0x44))
# 12 direct blocks and one singly-indirect block of 256 pointers (1 KiB
# blocks): a block at or past this offset hangs under the doubly-indirect
SINGLE_LIMIT_KIB = 12 + 256


class EqError(Exception):
    pass


# ---------------------------------------------------------------- parsing

OPS = {
    # op: (argument kinds, shell template)
    "mkdir": (("path",), 'mkdir "$R/{0}"'),
    "rmdir": (("path",), 'rmdir "$R/{0}"'),
    "write": (("path", "text"), '$B echo -n {1} >"$R/{0}"'),
    "fill": (("path", "count"), None),
    "copy": (("path", "path"), '$B cat "$R/{1}" >"$R/{0}"'),
    "overwrite": (("path", "path"), '$B dd if="$R/{1}" of="$R/{0}" conv=notrunc 2>/dev/null'),
    # ftruncate(fd, 0) after open(O_WRONLY|O_CREAT|O_NONBLOCK) (#1022)
    "truncate": (("path",), '$B truncate -s 0 "$R/{0}"'),
    "unlink": (("path",), 'rm "$R/{0}"'),
    "rename": (("path", "path"), 'mv "$R/{0}" "$R/{1}"'),
    "files": (("path", "count"), None),
    "peer": (("path",), None),
    # mv the planted doubly-indirect fixture to P (#1021)
    "adopt": (("path",), 'mv "$F/' + DIND_FIXTURE + '" "$R/{0}"'),
    # GitHub issue #2627: symbolic link reads and lookups.
    "readlink": (("path",), '$B readlink "$R/{0}"'),
    "lstat": (("path",), '$B stat -c "%F %s" "$R/{0}"'),
    "stat": (("path",), '$B stat -L -c "%F %s" "$R/{0}"'),
    "cat": (("path",), '$B cat "$R/{0}" 2>&1'),
    "run": (("path", "text"), '$X "$R/{0}" echo {1}'),
}

# GitHub issue #2627: the symlinks the symlink row needs. They are debugfs's,
# not symlinkat's (#2628; `ext2_host.py links` has those): the runner plants
# them on its disk copy and the host oracle creates the same tree in its scratch root.
LINKS_DIR = ROOT + "/links"
PLANTED_LINKS = {
    "lf": "target",
    "ldir": "subdir",
    "dang": "missing",
    "loop1": "loop2",
    "loop2": "loop1",
    "bin": "../../../bin",
}
# Linux's 40-link limit: c40/l0 follows 40 links to ../target; c41/l0
# follows 41 and must answer ELOOP.
CHAIN_LINKS = {}
for _depth, _dir in ((40, "c40"), (41, "c41")):
    for _i in range(_depth):
        CHAIN_LINKS[f"{_dir}/l{_i}"] = (
            f"l{_i + 1}" if _i + 1 < _depth else "../target")


def adopted(rows):
    return any(op == "adopt" for _n, _e, _i, ops in rows for _l, op, _a in ops)


def write_fixture(path):
    """The sparse doubly-indirect fixture, mode 0644."""
    with open(path, "wb") as handle:
        for kib, byte in DIND_BLOCKS:
            handle.seek(kib * 1024)
            handle.write(bytes([byte]) * 1024)
    os.chmod(path, 0o644)


def observed_path(op, path):
    # The mkdir operation uses the original spelling. Observe the result
    # through the canonical path because stat uses the legacy lookup.
    return re.sub(r"/+", "/", path) if op == "mkdir" else path


def parse(text):
    """Rows as (name, expect, issue, [(lineno, op, args)])."""
    rows = []
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        words = line.split()
        if words[0] == "row":
            if len(words) != 4 or words[2] not in ("match", "differ") or \
                    not re.fullmatch(r"#[0-9]+|-", words[3]) or \
                    not TEXT_RE.match(words[1]):
                raise EqError(f"line {lineno}: want 'row NAME match|differ #ISSUE|-'")
            if any(r[0] == words[1] for r in rows):
                raise EqError(f"line {lineno}: row {words[1]} named twice")
            rows.append((words[1], words[2], words[3], []))
            continue
        if not rows:
            raise EqError(f"line {lineno}: an operation before the first row")
        op, args = words[0], words[1:]
        if op not in OPS:
            raise EqError(f"line {lineno}: unknown operation {op!r}")
        kinds = OPS[op][0]
        if len(args) != len(kinds):
            raise EqError(f"line {lineno}: {op} takes {len(kinds)} arguments")
        row = rows[-1][0]
        for kind, arg in zip(kinds, args):
            if kind == "path":
                path = observed_path(op, arg)
                if not (NAME_RE.match(path) and
                        (path == row or path.startswith(row + "/"))):
                    raise EqError(f"line {lineno}: path {arg!r} is not under row {row}/")
            if kind == "text" and not TEXT_RE.match(arg):
                raise EqError(f"line {lineno}: text {arg!r} is not [A-Za-z0-9_.-]+")
            if kind == "count" and not re.fullmatch(r"[0-9]{1,4}", arg):
                raise EqError(f"line {lineno}: count {arg!r}")
        if op == "copy" and args[0] == args[1]:
            raise EqError(f"line {lineno}: copy needs distinct destination and source")
        # `fill` copies the first N KiB of the BusyBox binary; past its end
        # dd would write a short file and the row would differ for that
        if op == "fill" and int(args[1]) > FILL_MAX:
            raise EqError(f"line {lineno}: fill takes at most {FILL_MAX} KiB")
        # the fixture is one file: a second adopt would find it gone
        if op == "adopt" and adopted(rows):
            raise EqError(f"line {lineno}: adopt used twice; the fixture is one file")
        rows[-1][3].append((lineno, op, args))
    if not rows:
        raise EqError("no rows")
    return rows


# ------------------------------------------------------------ shell script

def gen_sh(rows):
    """One POSIX shell script for both sides. The fixture avoids pipelines,
    command substitution and explicit seeks, and uses external BusyBox
    applets for guest file writes. The log records the row, operation,
    status and resulting path type."""
    out = [
        "# Generated by scripts/ext2_eq.py gen-sh from kernel/tests/ext2_eq/ops.eq",
        "# (GitHub issue #1034). Do not edit; edit ops.eq.",
        'R="' + ROOT + '"',
        # applets /bin does not link are run through the multicall binary; the
        # host runs it under qemu-user (B), and X is what runs `run`'s program
        'B="${2-/bin/busybox}"',
        'X="${4-}"',
        # the bytes `fill` writes: the BusyBox binary, the same file on both
        # sides. dd limits the copy to the requested number of blocks.
        'S="${3-/bin/busybox}"',
        # the image root, where `adopt` finds the planted fixture: / on the
        # guest, the scratch root (seeded with the same file) on the host
        'F="$1"',
        'PROGRESS=no',
        'if [ -e "$F/lib/ext2-eq.enable" ]; then PROGRESS=yes; fi',
        'progress() { if [ "$PROGRESS" = yes ]; then echo "$*" >&4; fi; }',
        'mkdir -p "$R"',
        "t() { if [ -L \"$1\" ]; then echo \"  $2 link\"; "
        "elif [ -d \"$1\" ]; then echo \"  $2 dir\"; elif [ -f \"$1\" ]; "
        "then $B stat -c \"  $2 file size=%s\" \"$1\"; else echo \"  $2 absent\"; fi; }",
    ]
    for name, _expect, _issue, ops in rows:
        out.append(f"progress 'ext2-eq progress: row {name} begin'")
        out.append(f"echo 'row {name}'")
        for step, (_lineno, op, args) in enumerate(ops, 1):
            label = f"{step} {op} {' '.join(args)}"
            if op == "fill":
                cmd = f'$B dd if="$S" of="$R/{args[0]}" bs=1024 count={args[1]}'
            elif op == "peer":
                # GitHub issue #1023: fd 3 holds P open at offset 6 while
                # another open truncates P to 2 bytes. Reads through fd 3
                # then return 0 (the log shows `[]`), and a write through
                # it lands at offset 6, so P reads ab, four zero bytes, Z.
                # The external dd and echo reach fd 3 through dup3.
                p = f'"$R/{args[0]}"'
                out.append(f'$B echo -n 0123456789 >{p}; exec 3<>{p}')
                out.append('echo -n "  held ["; $B dd bs=1 count=6 <&3 2>/dev/null; echo "]"')
                out.append(f'$B echo -n ab >{p}')
                out.append('echo -n "  past ["; $B dd bs=1 count=4 <&3 2>/dev/null; echo "]"')
                out.append('$B echo -n Z >&3; s=$?; exec 3>&-; [ $s -eq 0 ]')
                out.append(f'echo "{label} -> $?"')
                out.append(f't {p} {args[0]}')
                continue
            elif op == "files":
                cmd = (f'i=0; ok=0; while [ $i -lt {args[1]} ]; do '
                       f'if $B true >"$R/{args[0]}/{LONG}$i" 2>/dev/null; then '
                       'ok=$((ok+1)); '
                       f'if [ $((ok % 8)) -eq 0 ]; then progress "ext2-eq progress: '
                       f'row {name} files completed=$ok/{args[1]}"; fi; fi; '
                       f'i=$((i+1)); done; [ $ok -eq {args[1]} ]')
                out.append(cmd)
                out.append(f'echo "{label} -> $? created=$ok"')
                out.append(f't "$R/{args[0]}" {args[0]}')
                continue
            else:
                cmd = OPS[op][1].format(*args)
            if op == "cat":
                out.append(cmd)
            else:
                out.append(f"{cmd} 2>/dev/null")
            out.append(f'echo "{label} -> $?"')
            for arg, kind in zip(args, OPS[op][0]):
                if kind == "path":
                    out.append(f't "$R/{observed_path(op, arg)}" {arg}')
        # The row finished evaluating. Its result remains in the operation log.
        out.append(f"progress 'ext2-eq progress: row {name} end'")
    out.append("echo 'eq done'")
    return "\n".join(out) + "\n"


# ----------------------------------------------------------- host oracle

def qemu_user():
    for name in ("qemu-aarch64", "qemu-aarch64-static"):
        found = shutil.which(name)
        if found:
            return found
    raise EqError("qemu-aarch64 (qemu-user) is required for the host oracle")


def host_child_setup():
    """The guest's umask, and no core file in the cwd (#1386)."""
    os.umask(0o022)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


def plant_links(root, busybox=None):
    """Create the planted symlink tree under ROOT; BUSYBOX also seeds root/bin."""
    links_dir = os.path.join(root, LINKS_DIR)
    os.makedirs(links_dir, exist_ok=True)
    if busybox is not None:
        bin_dir = os.path.join(root, "bin")
        os.makedirs(bin_dir, exist_ok=True)
        target = os.path.join(bin_dir, "busybox")
        if not os.path.exists(target):
            shutil.copyfile(busybox, target)
            os.chmod(target, 0o755)
    for name, target in PLANTED_LINKS.items():
        path = os.path.join(links_dir, name)
        if os.path.lexists(path):
            os.unlink(path)
        os.symlink(target, path)
    for directory in ("c40", "c41"):
        os.makedirs(os.path.join(links_dir, directory), exist_ok=True)
    for name, target in CHAIN_LINKS.items():
        path = os.path.join(links_dir, name)
        if os.path.lexists(path):
            os.unlink(path)
        os.symlink(target, path)


def write_links(image):
    """Plant the symlink tree on a guest disk copy with debugfs."""
    commands = ["mkdir /lib", "mkdir /lib/eq", "mkdir /" + LINKS_DIR]
    for name, target in PLANTED_LINKS.items():
        commands.append(f"symlink /{LINKS_DIR}/{name} {target}")
    for directory in ("c40", "c41"):
        commands.append(f"mkdir /{LINKS_DIR}/{directory}")
    for name, target in CHAIN_LINKS.items():
        commands.append(f"symlink /{LINKS_DIR}/{name} {target}")
    debugfs(image, commands, write=True)


def run_host(rows, busybox, workdir):
    """Run the script on host Linux in WORKDIR; return the log."""
    busybox_path = os.path.abspath(busybox)
    script = os.path.join(workdir, "ext2-eq.sh")
    with open(script, "w") as handle:
        handle.write(gen_sh(rows))
    tree = os.path.join(workdir, "root")
    os.mkdir(tree)
    plant_links(tree, busybox_path)
    if adopted(rows):
        os.makedirs(os.path.join(tree, os.path.dirname(DIND_FIXTURE)), exist_ok=True)
        write_fixture(os.path.join(tree, DIND_FIXTURE))
    # A CI host has no binfmt_misc entry for aarch64: a child that execs the
    # guest binary directly fails there, so every exec names qemu-user.
    qemu = qemu_user()
    done = subprocess.run([qemu, busybox_path, "ash", script, tree,
                           f"{qemu} {busybox_path}", busybox_path, qemu],
                          cwd=tree, preexec_fn=host_child_setup,
                          capture_output=True, text=True, timeout=120)
    if done.returncode != 0 or not done.stdout.endswith("eq done\n"):
        raise EqError(f"host run failed (status {done.returncode}): {done.stderr}")
    split_log(done.stdout, [row[0] for row in rows], "host run")
    return done.stdout, tree


# --------------------------------------------------------- libext2fs side

def debugfs(image, commands, write=False):
    """Run debugfs commands in one process; return stdout."""
    with tempfile.NamedTemporaryFile("w", suffix=".cmds", delete=False) as handle:
        handle.write("\n".join(commands) + "\n")
        name = handle.name
    try:
        env = dict(os.environ, E2FSPROGS_FAKE_TIME=FAKE_TIME)
        argv = ["debugfs"] + (["-w"] if write else []) + ["-f", name, image]
        done = subprocess.run(argv, capture_output=True, env=env)
    finally:
        os.unlink(name)
    if done.returncode != 0:
        raise EqError(f"debugfs failed on {image}: {done.stderr.decode(errors='replace')}")
    return done.stdout.decode("latin-1"), done.stderr.decode("latin-1")


def replay(host_tree, pristine, out, root=None):
    """Write the tree host Linux left onto a copy of the pristine image."""
    root = ROOT if root is None else root
    shutil.copyfile(pristine, out)
    commands = []
    existing = walk(pristine, "/")
    parts = root.split("/")
    for depth in range(1, len(parts)):
        ancestor = "/".join(parts[:depth])
        if "/" + ancestor not in existing:
            commands.append(f"mkdir /{ancestor}")
            commands.append(f"set_inode_field /{ancestor} mode 040755")
    seen = {}
    links = {}
    base = os.path.join(host_tree, root)

    def attributes(path, target):
        """Its extended attributes (GitHub issue #2657), letters all of them."""
        for name in sorted(os.listxattr(path, follow_symlinks=False)):
            if name.startswith("user."):
                if "feature ext_attr" not in commands:
                    commands.insert(0, "feature ext_attr")
                value = os.getxattr(path, name, follow_symlinks=False).decode("ascii")
                commands.append(f'ea_set {target} {name} "{value}"')

    def visit(rel):
        directory = os.path.join(host_tree, rel)
        info = os.lstat(directory)
        commands.append(f"mkdir /{rel}")
        mode = stat.S_IMODE(info.st_mode)
        commands.append(f"set_inode_field /{rel} mode 040{mode:03o}")
        attributes(directory, f"/{rel}")
        for entry in sorted(os.scandir(directory), key=lambda item: item.name):
            path = entry.path
            target = f"/{rel}/{entry.name}"
            if entry.is_symlink():
                info = os.lstat(path)
                if info.st_ino in seen:
                    commands.append(f"link {seen[info.st_ino]} {target}")
                    links[seen[info.st_ino]] = info.st_nlink
                    continue
                seen[info.st_ino] = target
                commands.append(f"symlink {target} {os.readlink(path)}")
            elif entry.is_dir(follow_symlinks=False):
                visit(f"{rel}/{entry.name}")
            else:
                info = os.lstat(path)
                if not stat.S_ISREG(info.st_mode):
                    raise EqError(f"host tree holds a non-regular file {path}")
                if info.st_ino in seen:
                    commands.append(f"link {seen[info.st_ino]} {target}")
                    links[seen[info.st_ino]] = info.st_nlink
                    continue
                seen[info.st_ino] = target
                commands.append(f"write {path} {target}")
                commands.append(
                    f"set_inode_field {target} mode 0100{stat.S_IMODE(info.st_mode):03o}")
                attributes(path, target)

    visit(root)
    for target, count in links.items():
        commands.append(f"set_inode_field {target} links_count {count}")
    _out, err = debugfs(out, commands, write=True)
    bad = [line for line in err.splitlines()
           if line.strip() and not line.startswith("debugfs ")]
    if bad:
        raise EqError("debugfs replay reported: " + "; ".join(bad))


# ------------------------------------------------------- logical snapshot

LS_RE = re.compile(r"^/(\d+)/(\d+)/\d+/\d+/(.*)/(\d*)/$")


def listing(image, directories):
    """{dir: {name: (inode, mode, size)}} for each directory, one process."""
    out, _err = debugfs(image, [f'ls -p "{d}"' for d in directories])
    result = {}
    sections = re.split(r"^debugfs: ls -p .*$", out, flags=re.M)[1:]
    for directory, section in zip(directories, sections):
        entries = {}
        for line in section.splitlines():
            match = LS_RE.match(line.strip())
            if match:
                inode, mode, name, size = match.groups()
                if name not in (".", "..") and int(inode) != 0:
                    entries[name] = (int(inode), int(mode, 8), int(size or 0))
        result[directory] = entries
    return result


def walk(image, top):
    """Every directory under TOP (inclusive) with its entries."""
    tree = {}
    pending = [top]
    while pending:
        found = listing(image, pending)
        tree.update(found)
        pending = []
        for directory, entries in found.items():
            for name, (_inode, mode, _size) in entries.items():
                if stat.S_ISDIR(mode):
                    pending.append(directory.rstrip("/") + "/" + name)
    return tree


STAT_RE = re.compile(r"^Inode: (\d+) .*?Links: (\d+) .*?Blockcount: (\d+)$", re.S | re.M)


def inode_facts(image, inodes):
    """{inode: (links, i_blocks)} through one debugfs process."""
    inodes = sorted(set(inodes))
    out, _err = debugfs(image, [f"stat <{i}>" for i in inodes])
    facts = {}
    for section in re.split(r"^debugfs: stat ", out, flags=re.M)[1:]:
        number = re.search(r"^Inode: (\d+)", section, re.M)
        links = re.search(r"Links: (\d+)", section)
        blocks = re.search(r"Blockcount: (\d+)", section)
        if number and links and blocks:
            facts[int(number.group(1))] = (int(links.group(1)), int(blocks.group(1)))
    missing = set(inodes) - set(facts)
    if missing:
        raise EqError(f"{image}: no stat for inodes {sorted(missing)}")
    return facts


def contents(image, paths):
    with tempfile.TemporaryDirectory() as scratch:
        commands = []
        for index, path in enumerate(paths):
            commands.append(f'dump "{path}" {scratch}/{index}')
        debugfs(image, commands)
        result = {}
        for index, path in enumerate(paths):
            with open(f"{scratch}/{index}", "rb") as handle:
                result[path] = handle.read()
    return result


def snapshot(image):
    """{path: facts} under /ROOT, plus the whole-image counts."""
    full = walk(image, "/")
    eq = {d: e for d, e in full.items() if d == "/" + ROOT or d.startswith(f"/{ROOT}/")}
    inodes = {2}
    for entries in full.values():
        inodes.update(inode for inode, _mode, _size in entries.values())
    facts = inode_facts(image, inodes)
    files = {}
    regular = []
    for directory, entries in eq.items():
        files[directory] = ("dir", None, None, None, None, tuple(sorted(entries)))
        for name, (inode, mode, size) in entries.items():
            path = directory + "/" + name
            links, blocks = facts[inode]
            if stat.S_ISDIR(mode):
                continue
            files[path] = ("reg" if stat.S_ISREG(mode) else f"mode{mode:o}",
                           stat.S_IMODE(mode), size, links, blocks, None)
            if stat.S_ISREG(mode):
                regular.append(path)
    for directory in eq:
        if directory == "/" + ROOT:
            continue
        parent, name = directory.rsplit("/", 1)
        inode, mode, _size = full[parent][name]
        links, _blocks = facts[inode]
        kind = files[directory]
        files[directory] = (kind[0], stat.S_IMODE(mode), None, links, None, kind[5])
    data = contents(image, regular)
    files = {p: f + (data.get(p),) for p, f in files.items()}
    reachable_blocks = sum((blocks + 1) // 2 for _l, blocks in facts.values())
    return files, counts(image), reachable_blocks, len(facts)


def counts(image):
    done = subprocess.run(["dumpe2fs", image], capture_output=True, text=True)
    if done.returncode != 0:
        raise EqError(f"dumpe2fs failed on {image}")
    text = done.stdout
    sb_blocks = int(re.search(r"^Free blocks:\s+(\d+)$", text, re.M).group(1))
    sb_inodes = int(re.search(r"^Free inodes:\s+(\d+)$", text, re.M).group(1))
    gd_blocks = sum(int(m) for m in re.findall(r"^\s+(\d+) free blocks, ", text, re.M))
    gd_inodes = sum(int(m) for m in re.findall(r" free blocks, (\d+) free inodes", text, re.M))

    def ranges(label):
        total = 0
        for line in re.findall(rf"^\s+{label}: (.*)$", text, re.M):
            for part in filter(None, (p.strip() for p in line.split(","))):
                low, _, high = part.partition("-")
                total += int(high or low) - int(low) + 1
        return total
    return {"sb_blocks": sb_blocks, "sb_inodes": sb_inodes,
            "gd_blocks": gd_blocks, "gd_inodes": gd_inodes,
            "bitmap_blocks": ranges("Free blocks"),
            "bitmap_inodes": ranges("Free inodes")}


# -------------------------------------------------------------- verdicts

def check_completion(log, source):
    lines = log.splitlines()
    if not lines or lines[-1] != "eq done" or lines.count("eq done") != 1:
        raise EqError(f"{source} must end with one 'eq done' record "
                      f"({log[-200:]!r})")


def split_log(log, expected_rows, source):
    """Read row contents after validating the log envelope."""
    check_completion(log, source)
    rows = {}
    seen = []
    current = None
    for line in log.splitlines():
        if line.startswith("row "):
            current = line[4:]
            seen.append(current)
            rows[current] = []
        elif line == "eq done":
            current = None
        elif current is not None:
            rows[current].append(line)
    if seen != expected_rows:
        raise EqError(f"{source} row sequence: expected {expected_rows!r}, got {seen!r}")
    return rows


def describe(fact):
    kind, mode, size, links, blocks, names, data = fact
    if kind == "dir":
        return f"dir mode={mode and oct(mode)} links={links} entries={len(names)}"
    shown = data[:24] if data is not None else None
    return (f"{kind} mode={oct(mode)} size={size} links={links} "
            f"i_blocks={blocks} data={shown!r}{'...' if data and len(data) > 24 else ''}")


def row_differences(name, kernel_files, host_files, kernel_log, host_log):
    prefix = f"/{ROOT}/{name}"
    diffs = []
    if kernel_log.get(name) != host_log.get(name):
        diffs.append(f"log: kernel {kernel_log.get(name)} host {host_log.get(name)}")
    paths = sorted(p for p in set(kernel_files) | set(host_files)
                   if p == prefix or p.startswith(prefix + "/"))
    for path in paths:
        k, h = kernel_files.get(path), host_files.get(path)
        if k != h:
            detail = (f"{path}: kernel {describe(k) if k else 'absent'}; "
                      f"host {describe(h) if h else 'absent'}")
            if k and h and k[0] == h[0] == "dir" and k[5] != h[5]:
                kernel_names, host_names = set(k[5]), set(h[5])
                kernel_only = sorted(kernel_names - host_names)
                host_only = sorted(host_names - kernel_names)
                detail += (f"; kernel-only names {kernel_only[:6]!r} ({len(kernel_only)} total)"
                           f"; host-only names {host_only[:6]!r} ({len(host_only)} total)")
            diffs.append(detail)
    return diffs


def compare(rows, expected_log, kernel_image, host_image):
    kernel_files, kernel_counts, kernel_reach, kernel_inodes = snapshot(kernel_image)
    host_files, host_counts, host_reach, host_inodes = snapshot(host_image)
    log_bytes, _err = debugfs(kernel_image, [f"cat /{LOG}"])
    expected_rows = [row[0] for row in rows]
    kernel_log = split_log(log_bytes, expected_rows, "kernel log")
    host_log = split_log(expected_log, expected_rows, "host log")
    failures = []
    table = []
    for name, expect, issue, _ops in rows:
        diffs = row_differences(name, kernel_files, host_files, kernel_log, host_log)
        outcome = "differ" if diffs else "match"
        table.append((name, issue, expect, outcome, diffs))
        if outcome != expect:
            failures.append(name)
    # whole-image rows
    for image, c in (("kernel", kernel_counts), ("host", host_counts)):
        if not (c["sb_blocks"] == c["gd_blocks"] == c["bitmap_blocks"] and
                c["sb_inodes"] == c["gd_inodes"] == c["bitmap_inodes"]):
            failures.append(f"counters({image})")
            table.append((f"counters({image})", "-", "match", "differ", [str(c)]))
    table.append(("counters", "-", "match", "match" if not any(
        f.startswith("counters") for f in failures) else "differ", []))
    kernel_sum = (kernel_counts["bitmap_blocks"] + kernel_reach,
                  kernel_counts["bitmap_inodes"] + kernel_inodes)
    host_sum = (host_counts["bitmap_blocks"] + host_reach,
                host_counts["bitmap_inodes"] + host_inodes)
    if kernel_sum != host_sum:
        failures.append("conservation")
        table.append(("conservation", "-", "match", "differ",
                      [f"free+reachable (blocks, inodes): kernel {kernel_sum} host {host_sum}"]))
    else:
        table.append(("conservation", "-", "match", "match", []))
    for name, issue, expect, outcome, diffs in table:
        verdict = "ok" if expect == outcome else "UNEXPECTED"
        print(f"ext2-eq row {name:<18} {issue:<6} expect={expect:<6} got={outcome:<6} {verdict}")
        for diff in diffs[:6]:
            print(f"    {diff}")
    if failures:
        raise EqError("rows with an unexpected outcome: " + ", ".join(failures) +
                      " (a fixed divergence flips its row in ops.eq to 'match')")
    report_pass("ext2-eq",
                f"{len(rows)} rows and 2 whole-image rows as recorded, "
                f"{len(kernel_files)} kernel paths compared",
                rows=len(rows), paths=len(kernel_files))


# ------------------------------------------------------------- self-test

def progress_controls():
    """Run a tiny generated shell with a fake writer, without ext2 or QEMU."""
    progress_row = parse("row a match -\nmkdir a\nfiles a 18\n")
    with tempfile.TemporaryDirectory() as temp:
        script = os.path.join(temp, "eq.sh")
        with open(script, "w") as handle:
            handle.write(gen_sh(progress_row))
        writer = os.path.join(temp, "writer")
        with open(writer, "w") as handle:
            handle.write('#!/bin/sh\n[ "$1" = true ] && [ "$FAIL_WRITES" = no ]\n')
        os.chmod(writer, 0o700)
        outputs = {}
        for mode, failed in [("", "no"), ("progress", "no"), ("progress", "yes")]:
            tree = os.path.join(temp, mode + failed)
            os.mkdir(tree)
            if mode == "progress":
                lib = os.path.join(tree, "lib")
                os.mkdir(lib)
                with open(os.path.join(lib, "ext2-eq.enable"), "w"):
                    pass
            log = os.path.join(tree, "log")
            result = subprocess.run(
                ["sh", "-c", 'exec sh "$1" "$2" "$3" "$3" 4>&1 >"$4" 2>&1',
                 "progress-control", script, tree, writer, log],
                cwd=tree, text=True, capture_output=True, check=True,
                env=dict(os.environ, FAIL_WRITES=failed),
            )
            with open(log) as handle:
                outputs[mode, failed] = (handle.read(), result.stdout.splitlines())
        quiet, quiet_marks = outputs["", "no"]
        progress, progress_marks = outputs["progress", "no"]
        failed, failed_marks = outputs["progress", "yes"]
        begin = "ext2-eq progress: row a begin"
        end = "ext2-eq progress: row a end"
        assert quiet == progress and quiet_marks == []
        assert progress_marks == [
            begin, "ext2-eq progress: row a files completed=8/18",
            "ext2-eq progress: row a files completed=16/18", end,
        ], progress_marks
        assert failed_marks == [begin, end] and "2 files a 18 -> 1 created=0" in failed
        assert "2 files a 18 -> 0 created=18" in progress


def self_test():
    progress_controls()
    good = "row a match -\nmkdir a\nwrite a/f x\nrow b differ #1\nmkdir b\n"
    rows = parse(good)
    assert [r[0] for r in rows] == ["a", "b"], rows
    script = gen_sh(rows)
    assert "$B echo -n x >\"$R/a/f\"" in script, script
    repeated = parse("row a match -\nmkdir a//parent//child\n")
    repeated_script = gen_sh(repeated)
    assert 'mkdir "$R/a//parent//child" 2>/dev/null' in repeated_script
    assert 't "$R/a/parent/child" a//parent//child' in repeated_script
    for bad in ("row a match -\nmkdir a2//child\n",
                "row a match -\nwrite a//child x\n", "mkdir a\n", "row a maybe -\n", "row a match -\nmkdir b\n",
                "row a match -\nwrite a/f 'x y'\n", "row a match -\nrow a match -\n",
                "row a match -\nfrob a\n", "row a match -\nfill a/f 1025\n",
                "row a match -\ncopy a/f a/f\n"):
        try:
            parse(bad)
        except EqError:
            continue
        raise AssertionError(f"accepted {bad!r}")
    # Every file write uses an external BusyBox applet. Keep printf out
    # of this fixture so the external writer path stays covered. The
    # dedicated copy operation must exercise cat with redirected stdout.
    every = parse("row a match -\nmkdir a\nwrite a/f x\nfill a/g 13\n"
                  "overwrite a/f a/g\ncopy a/copy a/f\ntruncate a/g\nfiles a 2\npeer a/p\n")
    generated = gen_sh(every)
    assert re.findall(r'^\$B cat .*$', generated, re.M) == [
        '$B cat "$R/a/f" >"$R/a/copy" 2>/dev/null'
    ], generated
    for line in generated.splitlines():
        for part in re.split(r";|&&|\bdo\b", line):
            # `exec 3<>` only opens the file the external writers then use
            if re.search(r'>"\$R/', part) and not part.strip().startswith(("$B ", "exec 3<>", "if $B ")):
                raise AssertionError(f"a file written by a non-external command: {line!r}")
            if re.search(r'\bprintf\b', part):
                raise AssertionError(f"printf is outside the external-writer fixture policy: {line!r}")
    # `adopt` moves the planted fixture, once (#1021); the fixture reaches
    # past the singly-indirect range, or the row tests no doubly-indirect
    # release
    try:
        parse("row a match -\nmkdir a\nadopt a/f\nadopt a/g\n")
        raise AssertionError("accepted a second adopt")
    except EqError:
        pass
    adopting = parse("row a match -\nmkdir a\nadopt a/f\n")
    assert adopted(adopting) and not adopted(rows)
    assert f'mv "$F/{DIND_FIXTURE}" "$R/a/f"' in gen_sh(adopting)
    assert max(k for k, _b in DIND_BLOCKS) >= SINGLE_LIMIT_KIB
    log = "preamble\nrow a\n1 mkdir a -> 0\n  a dir\nrow b\neq done\n"
    expected_rows = ["a", "b"]
    assert split_log(log, expected_rows, "test log") == {
        "a": ["1 mkdir a -> 0", "  a dir"], "b": []
    }
    for invalid_rows in (["a"], ["a", "a", "b"], ["b", "a"], ["a", "b", "c"]):
        invalid_log = "".join(f"row {name}\n" for name in invalid_rows) + "eq done\n"
        try:
            split_log(invalid_log, expected_rows, "test log")
        except EqError as error:
            assert str(error).startswith("test log row sequence:"), error
        else:
            raise AssertionError(f"accepted invalid row sequence: {invalid_rows!r}")
    for incomplete in ("", "row a\n", "eq done\nrow a\n",
                       log + "unexpected trailer\n", log + "eq done\n"):
        try:
            check_completion(incomplete, "test log")
        except EqError:
            continue
        raise AssertionError(f"accepted invalid completion record: {incomplete!r}")
    files = {f"/{ROOT}/a": ("dir", 0o755, None, 2, None, ("f",), None),
             f"/{ROOT}/a/f": ("reg", 0o644, 1, 1, 2, None, b"x")}
    other = dict(files)
    other[f"/{ROOT}/a/f"] = ("reg", 0o644, 2, 1, 2, None, b"xy")
    assert row_differences("a", files, files, {}, {}) == []
    assert len(row_differences("a", files, other, {}, {})) == 1
    assert row_differences("b", files, other, {}, {}) == []
    # A copy must match its exit status and bytes independently. Equal sizes
    # and a successful log cannot hide incorrect destination contents.
    source = f"/{ROOT}/cat_copy/src"
    destination = f"/{ROOT}/cat_copy/dst"
    contents = ("reg", 0o644, 13, 1, 2, None, b"correct-bytes")
    expected = {source: contents, destination: contents}
    wrong = {**expected, destination: contents[:-1] + (b"changed-bytes",)}
    success = {"cat_copy": ["4 copy cat_copy/dst cat_copy/src -> 0"]}
    failure = {"cat_copy": ["4 copy cat_copy/dst cat_copy/src -> 1"]}
    assert row_differences("cat_copy", expected, expected, success, success) == []
    errors = row_differences("cat_copy", wrong, expected, success, success)
    assert len(errors) == 1 and errors[0].startswith(destination + ":"), errors
    errors = row_differences("cat_copy", expected, expected, failure, success)
    assert len(errors) == 1 and errors[0].startswith("log:"), errors
    # Exercise the actual listing parser and snapshot normalization. Only
    # the directory listing order or membership differs across these inputs.
    from unittest.mock import patch

    def directory_snapshot(names):
        entries = {
            "/": "/12/040755/0/0/lib//",
            "/lib": "/13/040755/0/0/eq//",
            "/lib/eq": "/14/040755/0/0/order//",
            "/lib/eq/order": "\n".join(
                f"/{inode}/100644/0/0/{name}/1/"
                for inode, name in names),
        }

        def listing_output(_image, commands):
            sections = []
            for cmd in commands:
                directory = cmd.removeprefix('ls -p "').removesuffix('"')
                sections.append(f"debugfs: {cmd}\n{entries[directory]}")
            return "\n".join(sections), ""

        with patch.multiple(
                sys.modules[__name__], debugfs=listing_output,
                inode_facts=lambda _image, inodes: {i: (1, 2) for i in inodes},
                contents=lambda _image, paths: {path: b"x" for path in paths},
                counts=lambda _image: None):
            return snapshot("unused")[0]

    ordered = directory_snapshot([(14, "a"), (15, "b")])
    reordered = directory_snapshot([(15, "b"), (14, "a")])
    assert row_differences("order", ordered, reordered, {}, {}) == []
    missing = directory_snapshot([(14, "a")])
    errors = row_differences("order", ordered, missing, {}, {})
    assert [error.split(": ", 1)[0] for error in errors] == [
        f"/{ROOT}/order", f"/{ROOT}/order/b"], errors

    renamed = directory_snapshot([(14, "a"), (15, "c")])
    errors = row_differences("order", ordered, renamed, {}, {})
    assert errors[0].startswith(f"/{ROOT}/order: "), errors
    assert "kernel-only names ['b'] (1 total); host-only names ['c'] (1 total)" in errors[0], errors

    report_pass("ext2-eq self-test",
                "parser, generator, log, row diff, directory replay and isolated progress",
                cases=22)


def main(argv):
    try:
        if argv[1:] == ["self-test"]:
            self_test()
            return 0
        if len(argv) == 3 and argv[1] == "fixture":
            write_fixture(argv[2])
            return 0
        if len(argv) == 3 and argv[1] == "fixture-links":
            write_links(argv[2])
            return 0
        command, args = argv[1], argv[2:]
        rows = parse(open(args[0]).read())
        if command == "gen-sh" and len(args) == 2:
            with open(args[1], "w") as handle:
                handle.write(gen_sh(rows))
        elif command == "host" and len(args) == 2:
            with tempfile.TemporaryDirectory() as work:
                log, _tree = run_host(rows, args[1], work)
            sys.stdout.write(log)
        elif command == "check-expected" and len(args) == 3:
            with tempfile.TemporaryDirectory() as work:
                log, _tree = run_host(rows, args[1], work)
            if open(args[2]).read() != log:
                raise EqError(f"{args[2]} is not what host Linux prints for {args[0]}; "
                              "regenerate it with 'ext2_eq.py host', never by hand")
            report_pass("ext2-eq host log", f"{args[2]} regenerated from host Linux",
                        lines=len(log.splitlines()))
        elif command == "replay" and len(args) == 4:
            with tempfile.TemporaryDirectory() as work:
                _log, tree = run_host(rows, args[1], work)
                replay(tree, args[2], args[3])
        elif command == "compare" and len(args) == 4:
            compare(rows, open(args[1]).read(), args[2], args[3])
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except EqError as error:
        print(f"FAIL ext2-eq: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
