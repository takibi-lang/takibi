#!/usr/bin/env python3
"""Build the ext2 image that runs Alpine's CPython on Takibi (GitHub issue #2367).

The image holds unmodified Alpine v3.24 aarch64 packages: python3 with its
compiled files, pip, and every shared library they link against, beside the
BusyBox the other images carry for /bin/sh.

    cpython_canary_image.py --busybox FILE --thread-probe FILE --out IMAGE --stage DIR
    cpython_canary_image.py --fetch-only

The steps:

1. Fetch. Each package is pinned by version and sha256 in
   scripts/cpython_canary_packages.mk and fetched by scripts/fetch_pinned.sh.
   The files are kept in a cache OUTSIDE the build directory, because Alpine
   removes a package version when it publishes the next one (#1355, #1357):
   `make clean` or such a removal must not stop the work. The sha256 is checked
   on every use, not only on download.
2. Stage. The packages are unpacked into DIR, with the checks of
   kernel/tests/cpython/ in /canary. The host reference of
   scripts/run_cpython_canary.py runs from that tree.
3. Image. debugfs writes the staged tree in sorted order, with owner 0:0 and
   the packages' own modes and mtimes.
4. Verify. e2fsck reads the image, and debugfs dumps it again: each file's
   bytes, mode and mtime must equal the staged tree's. Each .pyc must match
   its source, or every start would compile what it imports; see
   pyc_problems for what CPython compares.

WORKAROUND: symbolic links become hard links. The kernel's ext2 path lookup
does not follow a symbolic link, and Alpine names every library through one
(libz.so.1 -> libz.so.1.4). Remove links_of() when the lookup follows them.

The output is reproducible: two runs give the same bytes. e2fsprogs takes its
times from E2FSPROGS_FAKE_TIME, the UUID and the hash seed are fixed, and no
step depends on the host's directory order, user or clock.
"""

import _imp
import argparse
import hashlib
import os
from pathlib import Path, PurePosixPath
import posixpath
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile

from fixture_sources import read_pins

SCRIPTS = Path(__file__).resolve().parent
# X_URL and X_SHA256 lines, the form that scripts/fixture_sources.py reads.
PINS = SCRIPTS / "cpython_canary_packages.mk"
FETCH = SCRIPTS / "fetch_pinned.sh"

CHECKS = SCRIPTS.parent / "kernel/tests/cpython/checks.py"
CHECKS_PATH = "canary/checks.py"
APP = SCRIPTS.parent / "kernel/tests/cpython/app.py"
APP_PATH = "canary/app.py"
THREAD_PROBE_PATH = "canary/thread-probe"

# The kernel starts /bin/busybox.static as PID 1, and init starts /bin/sh.
BUSYBOX = "bin/busybox.static"
APPLETS = ("sh", "busybox", "cat", "dmesg", "echo", "env", "ls", "mkdir", "ps",
           "rm", "sleep", "uname")
INITTAB = "# One shell on the console; the canary runner types into it.\n" \
          "::respawn:/bin/sh -i\n"
# /etc files that are in no package here (they belong to alpine-baselayout).
ETC = {
    "etc/inittab": INITTAB,
    "etc/passwd": "root:x:0:0:root:/:/bin/sh\n",
    "etc/group": "root:x:0:\n",
    "etc/hosts": "127.0.0.1 localhost\n",
}
EMPTY_DIRECTORIES = ("dev", "tmp")

EPOCH = 1700000000
UUID = "00000000-0000-0000-0000-000000002367"
HASH_SEED = "00000000-0000-0000-0000-000000000890"
BLOCK_SIZE = 1024
INODES = 4096
DEFAULT_SIZE_MIB = 96


class ImageError(Exception):
    """One line that says what is wrong with an input or with the image."""


def cache_directories() -> list[Path]:
    """Where the packages are kept: the first is written, each is read.

    The places are those of scripts/fetch_model_tools.sh. The second is read
    too, because the first appears only when a session registry does.
    """
    override = os.environ.get("TAKIBI_CPYTHON_CANARY_CACHE")
    if override:
        return [Path(override)]
    base = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    fallback = base / "takibi" / "cpython-canary"
    sessions = Path.home() / ".takibi-sessions"
    if sessions.is_dir():
        return [sessions / "cache" / "cpython-canary", fallback]
    return [fallback]


def sha256_of(path: Path) -> str:
    with open(path, "rb") as handle:
        return hashlib.file_digest(handle, "sha256").hexdigest()


def fetch(url: str, digest: str, caches: list[Path]) -> Path:
    """The package file: from a cache, or from where the Makefile's come from.

    fetch_pinned.sh tries the cache of CI, this project's release and URL, in
    that order, and leaves a file only when its sha256 is the pinned one.
    """
    name = url.rsplit("/", 1)[1]
    for cache in caches:
        path = cache / name
        if path.is_file():
            if sha256_of(path) == digest:
                return path
            print(f"cpython canary image: {path} does not have its pinned sha256; "
                  "not using it", file=sys.stderr)
    path = caches[0] / name
    path.parent.mkdir(parents=True, exist_ok=True)
    result = subprocess.run([str(FETCH), url, digest, str(path)],
                            stdin=subprocess.DEVNULL, check=False)
    if result.returncode != 0:
        raise ImageError(f"cannot get {name}; a copy with sha256 {digest} "
                         f"can be put in {caches[0]}")
    return path


def member_path(name: str) -> str:
    """A package member's path without a leading slash, or an error."""
    path = PurePosixPath(name)
    if path.is_absolute() or ".." in path.parts or not path.parts:
        raise ImageError(f"package member {name!r} leaves the tree")
    text = str(path)
    if not text.isascii() or not text.isprintable() or any(c in text for c in ' "\\'):
        raise ImageError(f"package member {name!r} needs quoting, which this script lacks")
    return text


class Tree:
    """What the image holds: path to (mode, mtime, bytes or None for a directory).

    links maps a hard link's path to the path of the file it names.
    """

    def __init__(self):
        self.entries = {}
        self.links = {}

    def directory(self, path, mode=0o755, mtime=EPOCH):
        self.entries[path] = (mode, mtime, None)

    def file(self, path, data, mode=0o644, mtime=EPOCH):
        if path in self.entries:
            raise ImageError(f"two packages hold /{path}")
        self.entries[path] = (mode, mtime, data)

    def add_parents(self):
        for path in list(self.entries) + list(self.links):
            for parent in PurePosixPath(path).parents:
                if str(parent) != "." and str(parent) not in self.entries:
                    self.directory(str(parent))


def links_of(symbolic: dict, tree: Tree) -> dict:
    """Each symbolic link as a hard link to the file at the end of its chain.

    A workaround: see the top of this file.
    """
    links = {}
    for path in symbolic:
        target = path
        for _ in range(8):
            if target not in symbolic:
                break
            value = symbolic[target]
            target = posixpath.normpath(
                value.lstrip("/") if value.startswith("/")
                else posixpath.join(posixpath.dirname(target), value))
        if target not in tree.entries or tree.entries[target][2] is None:
            raise ImageError(f"the symbolic link /{path} names no file in the image "
                             f"(it ends at /{target})")
        links[path] = target
    return links


def read_packages(paths, busybox: bytes, thread_probe: bytes) -> Tree:
    tree = Tree()
    symbolic = {}
    for package in paths:
        # An .apk is three gzip members (signature, control, data), each a tar
        # of its own. Members named .PKGINFO, .SIGN.* and the like are not
        # part of the installed tree.
        with tarfile.open(package, "r:gz", ignore_zeros=True) as archive:
            for member in archive:
                if member.name.startswith(".") and "/" not in member.name:
                    continue
                path = member_path(member.name)
                mode = stat.S_IMODE(member.mode)
                if member.isdir():
                    tree.directory(path, mode, int(member.mtime))
                elif member.isreg():
                    tree.file(path, archive.extractfile(member).read(), mode,
                              int(member.mtime))
                elif member.issym():
                    symbolic[path] = member.linkname
                else:
                    raise ImageError(f"{package.name}: /{path} is neither a file, a "
                                     "directory nor a symbolic link")
    tree.links = links_of(symbolic, tree)
    tree.file(BUSYBOX, busybox, 0o755)
    for applet in APPLETS:
        tree.links[f"bin/{applet}"] = BUSYBOX
    tree.file(CHECKS_PATH, CHECKS.read_bytes())
    tree.file(APP_PATH, APP.read_bytes())
    tree.file(THREAD_PROBE_PATH, thread_probe, 0o755)
    for path, text in ETC.items():
        tree.file(path, text.encode("ascii"))
    for path in EMPTY_DIRECTORIES:
        tree.directory(path)
    tree.add_parents()
    return tree


def write_stage(tree: Tree, stage: Path) -> None:
    """Write the tree to an empty directory, which this function creates."""
    if stage.exists():
        shutil.rmtree(stage)
    stage.mkdir(parents=True)
    for path in sorted(tree.entries):
        mode, mtime, data = tree.entries[path]
        target = stage / path
        if data is None:
            target.mkdir()
            continue
        target.write_bytes(data)
        target.chmod(mode)
        os.utime(target, (mtime, mtime))
    for path in sorted(tree.links):
        os.link(stage / tree.links[path], stage / path)
    # Directories last and deepest first: each new entry changes its parent's time.
    for path in sorted(tree.entries, reverse=True):
        mode, mtime, data = tree.entries[path]
        if data is None:
            (stage / path).chmod(mode)
            os.utime(stage / path, (mtime, mtime))


def pyc_problems(tree: Tree) -> tuple[dict, list[str]]:
    """What each .pyc's source is checked by, counted, and the ones that fail it.

    The header (PEP 552) is a magic number, flags, then eight bytes. With
    flags 0 they are the source's mtime and size, which CPython compares with
    stat(2). With bit 0 set they are a hash of the source, and with bit 1
    also set CPython reads the source and hashes it at every import. Alpine
    3.24 ships the last kind, so its .pyc files do not depend on mtimes.
    """
    counts = {"mtime": 0, "source hash": 0}
    found = []
    for path, (_, _, data) in sorted(tree.entries.items()):
        if data is None or not path.endswith(".pyc"):
            continue
        parent, name = posixpath.split(path)
        if posixpath.basename(parent) != "__pycache__":
            continue
        source = posixpath.join(posixpath.dirname(parent), name.split(".")[0] + ".py")
        if source not in tree.entries:
            found.append(f"/{path} has no source")
            continue
        magic, flags = struct.unpack_from("<II", data)
        _, source_mtime, source_data = tree.entries[source]
        if flags == 0:
            kind, recorded = "mtime", data[8:16]
            expected = struct.pack("<II", source_mtime & 0xFFFFFFFF, len(source_data))
        elif flags in (1, 3):
            kind, recorded = "source hash", data[8:16]
            # The hash is SipHash-1-3 since CPython 3.11, on the host too.
            expected = (_imp.source_hash(magic, source_data)
                        if sys.version_info >= (3, 11) else recorded)
        else:
            found.append(f"/{path} has unknown flags {flags:#x}")
            continue
        if recorded == expected:
            counts[kind] += 1
        else:
            found.append(f"/{path} does not match its source by {kind}")
    return counts, found


def debugfs_script(tree: Tree, stage: Path) -> str:
    """The debugfs commands that write the tree into an empty image.

    `write` takes a name in the current directory, `ln` does not grow a full
    directory or raise a link count, and neither sets an owner, so each is
    done here explicitly.
    """
    lines = []
    linked = sorted({posixpath.dirname(path) for path in tree.links})
    counts = {}
    for target in tree.links.values():
        counts[target] = counts.get(target, 1) + 1
    for path in sorted(tree.entries):
        if tree.entries[path][2] is None:
            lines.append(f"mkdir /{path}")
    current = None
    for path in sorted(tree.entries, key=lambda p: (posixpath.dirname(p), p)):
        if tree.entries[path][2] is None:
            continue
        parent, name = posixpath.split(path)
        if parent != current:
            lines.append(f"cd /{parent}")
            current = parent
        lines.append(f"write {stage / path} {name}")
    lines.append("cd /")
    lines += [f"expand_dir /{directory}" for directory in linked]
    lines += [f"ln /{tree.links[path]} /{path}" for path in sorted(tree.links)]
    lines += [f"sif /{path} links_count {count}" for path, count in sorted(counts.items())]
    for path in sorted(tree.entries):
        mode, mtime, data = tree.entries[path]
        kind = stat.S_IFDIR if data is None else stat.S_IFREG
        lines += [f"sif /{path} mode 0{kind | mode:o}", f"sif /{path} uid 0",
                  f"sif /{path} gid 0"]
        lines += [f"sif /{path} {field} @{mtime}" for field in ("atime", "ctime", "mtime")]
    return "\n".join(lines) + "\n"


def run_tool(argv, **options) -> subprocess.CompletedProcess:
    environment = dict(os.environ, E2FSPROGS_FAKE_TIME=str(EPOCH), LC_ALL="C")
    return subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, env=environment,
                          check=False, **options)


def make_image(tree: Tree, stage: Path, image: Path, size_mib: int) -> None:
    with open(image, "wb") as handle:
        handle.truncate(size_mib * 1024 * 1024)
    result = run_tool(["mke2fs", "-q", "-t", "ext2", "-b", str(BLOCK_SIZE), "-I", "128",
                       "-N", str(INODES), "-O", "none", "-m", "0", "-F", "-U", UUID,
                       "-E", f"hash_seed={HASH_SEED},root_owner=0:0", str(image)])
    if result.returncode != 0:
        raise ImageError("mke2fs failed: " + result.stdout.strip())
    with tempfile.TemporaryDirectory(prefix="takibi-cpython-image-") as scratch:
        script = Path(scratch) / "commands"
        script.write_text(debugfs_script(tree, stage), encoding="ascii")
        result = run_tool(["debugfs", "-w", "-f", str(script), str(image)])
    # debugfs exits 0 whatever its commands did, and echoes each one after
    # "debugfs: ". Anything but the version line, the echoes and the inode
    # number `write` prints is a failure.
    bad = [line for line in result.stdout.splitlines()
           if line.strip() and not line.startswith(("debugfs: ", "debugfs 1.", "Allocated inode: "))]
    if result.returncode != 0 or bad:
        raise ImageError(f"debugfs could not write the tree ({len(bad)} message(s)): "
                         + " | ".join(bad[:5]))


def verify_image(tree: Tree, image: Path) -> None:
    result = run_tool(["e2fsck", "-fn", str(image)])
    if result.returncode != 0:
        raise ImageError("e2fsck rejects the image:\n" + result.stdout)
    with tempfile.TemporaryDirectory(prefix="takibi-cpython-verify-") as scratch:
        run_tool(["debugfs", "-R", f"rdump / {scratch}", str(image)])
        root = Path(scratch)
        found = set()
        for directory, names, files in os.walk(root):
            for name in names + files:
                found.add(str((Path(directory) / name).relative_to(root)))
        found.discard("lost+found")
        expected = set(tree.entries) | set(tree.links)
        if found != expected:
            odd = sorted(found ^ expected)
            raise ImageError(f"the image's tree differs from the staged one at {len(odd)} "
                             "path(s): " + " ".join(odd[:5]))
        for path in sorted(expected):
            mode, mtime, data = tree.entries[tree.links.get(path, path)]
            status = (root / path).stat()
            if stat.S_IMODE(status.st_mode) != mode or int(status.st_mtime) != mtime:
                raise ImageError(f"/{path}: mode {status.st_mode:o} mtime {status.st_mtime}, "
                                 f"expected {mode:o} and {mtime}")
            if data is not None and (root / path).read_bytes() != data:
                raise ImageError(f"/{path}: the image holds other bytes than the package")


def fetch_packages() -> list[Path]:
    caches = cache_directories()
    return [fetch(url, digest, caches) for url, digest in sorted(read_pins(PINS.read_text()))]


def build(args) -> None:
    packages = fetch_packages()
    tree = read_packages(packages, args.busybox.read_bytes(), args.thread_probe.read_bytes())
    counts, problems = pyc_problems(tree)
    if problems or not any(counts.values()):
        raise ImageError(f"{sum(counts.values())} .pyc files match their source and "
                         f"{len(problems)} do not: " + " | ".join(problems[:5]))
    stage = args.stage.resolve()
    write_stage(tree, stage)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    temporary = args.out.with_name(f"{args.out.name}.{os.getpid()}.tmp")
    try:
        make_image(tree, stage, temporary, args.size_mib)
        verify_image(tree, temporary)
        digest = sha256_of(temporary)
        os.replace(temporary, args.out)
    finally:
        if temporary.exists():
            temporary.unlink()
    files = sum(1 for entry in tree.entries.values() if entry[2] is not None)
    size = sum(len(entry[2]) for entry in tree.entries.values() if entry[2] is not None)
    print(f"cpython canary image: {len(packages)} packages from "
          f"{' and '.join(sorted({str(path.parent) for path in packages}))}, {files} files "
          f"({size / 1048576:.1f} MiB), {len(tree.links)} hard links, "
          + ", ".join(f"{count} .pyc match their source by {kind}"
                      for kind, count in counts.items() if count))
    print(f"cpython canary image: {args.out} {args.size_mib} MiB sha256:{digest}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--fetch-only", action="store_true",
                        help="only put the packages in the cache")
    parser.add_argument("--busybox", type=Path,
                        help="the pinned static aarch64 BusyBox (make's KERNEL_BUSYBOX_STATIC)")
    parser.add_argument("--thread-probe", type=Path,
                        help="the kernel's thread probe (make's KERNEL_THREAD_LINUX_ELF)")
    parser.add_argument("--out", type=Path, help="the image to write")
    parser.add_argument("--stage", type=Path,
                        help="the unpacked tree; an existing one is replaced")
    parser.add_argument("--size-mib", type=int, default=DEFAULT_SIZE_MIB)
    args = parser.parse_args()
    if not args.fetch_only and None in (args.busybox, args.thread_probe, args.out, args.stage):
        parser.error("--busybox, --thread-probe, --out and --stage are needed")
    try:
        if args.fetch_only:
            print(f"cpython canary image: {len(fetch_packages())} packages are in the cache")
        else:
            build(args)
    except (ImageError, OSError, tarfile.TarError) as error:
        print(f"FAIL cpython canary image: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
