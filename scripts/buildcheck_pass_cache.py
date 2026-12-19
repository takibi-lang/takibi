#!/usr/bin/env python3
"""Share an overlay buildcheck's PASS across worktrees, keyed on its exact inputs.

GitHub issue #1854, step 2. Every worker `make kernelcheck-qemu-main` (any
lane behind kernelbuild-check) reruns the four real-kernel overlay
buildchecks, ~140-250 s of wall time and ~730 CPU-seconds each round, even
when nothing they read has changed since another worktree, or this one,
passed them.

What a buildcheck reads is closed by construction:

  - the compiler binary and the shared libraries it loads (named on its
    command line; libraries from `ldd`);
  - the kernel tree: the overlay (scripts/overlay_jobs.py) symlinks every
    file under kernel/, generated ones included, and the compiler runs with
    that overlay as its working directory, so it can read nothing else
    through a relative path, and the compiler reads no environment variable
    but OCAMLRUNPARAM;
  - the checking Python code and its data: everything under scripts/;
  - TAKIBI_KERNEL_COMPILE_FLAGS, the command line, the Python version.

The key is a SHA-256 over all of those bytes (every file under kernel/ and
scripts/, path, executable bit and content; __pycache__ excluded, it is
derived from hashed .py files). A receipt is written only for exit status 0
and only when the key computed after the run equals the one computed
before, so a tree that changed while the check ran records nothing. A
receipt is reused only on an exact key match; anything else runs the check.
So a reuse means the check would read byte-identical inputs.

Reuse is opt-in through TAKIBI_PASS_CACHE=1, which the Makefile exports only
for a top-level worker make outside an aggregate (the same rule as the
worker lane recorder). allcheck, cicheck and the land neither reuse nor record:
they run every buildcheck every time.
Receipts live in the clone's common git dir (takibi-pass-cache/), shared by
all worktrees, or in TAKIBI_PASS_CACHE_DIR.

Usage: buildcheck_pass_cache.py NAME -- COMMAND [ARG...]
Control: scripts/slowcheck_buildcheck_pass_cache.sh.
"""

from __future__ import annotations

import datetime
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
from pathlib import Path

SCHEMA = "takibi-buildcheck-pass-cache v1"
TREES = ("kernel", "scripts")
ENV_INPUTS = ("TAKIBI_KERNEL_COMPILE_FLAGS",)


def tree_digest(h, root: Path, top: str) -> int:
    count = 0
    base = root / top
    for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
        for name in sorted(filenames):
            path = Path(dirpath) / name
            rel = path.relative_to(root).as_posix()
            h.update(b"F\0" + rel.encode() + b"\0")
            if path.is_symlink():
                h.update(b"L\0" + os.readlink(path).encode() + b"\0")
            try:
                mode = path.stat().st_mode
                data = path.read_bytes()
            except OSError:
                h.update(b"unreadable\0")
                continue
            h.update(b"x" if mode & 0o111 else b"-")
            h.update(len(data).to_bytes(8, "big"))
            h.update(data)
            count += 1
    return count


def shared_libraries(binary: Path) -> list[str]:
    try:
        out = subprocess.run(["ldd", str(binary)], capture_output=True, text=True,
                             check=False).stdout
    except OSError:
        return []
    return sorted(set(re.findall(r"(/\S+)\s+\(0x", out)))


def compute_key(root: Path, name: str, command: list[str], env=os.environ) -> str:
    h = hashlib.sha256()
    h.update(SCHEMA.encode() + b"\0" + name.encode() + b"\0")
    h.update(sys.version.encode() + b"\0" + platform.machine().encode() + b"\0")
    for var in ENV_INPUTS:
        h.update(f"E\0{var}={env.get(var)}\0".encode())
    for arg in command:
        h.update(b"A\0" + arg.encode() + b"\0")
        path = Path(arg) if os.path.isabs(arg) else root / arg
        inside = any(path.resolve().is_relative_to((root / t).resolve()) for t in TREES)
        if path.is_file() and not inside:
            h.update(b"B\0" + path.read_bytes())
            for lib in shared_libraries(path):
                h.update(b"S\0" + lib.encode() + b"\0")
                try:
                    h.update(Path(lib).read_bytes())
                except OSError:
                    h.update(b"unreadable\0")
    for top in TREES:
        h.update(b"T\0" + top.encode() + b"\0")
        if tree_digest(h, root, top) == 0:
            raise SystemExit(f"error: buildcheck-pass-cache: {top}/ has no files under {root}")
    return h.hexdigest()


def cache_dir(root: Path, env=os.environ) -> Path:
    if env.get("TAKIBI_PASS_CACHE_DIR"):
        return Path(env["TAKIBI_PASS_CACHE_DIR"])
    common = subprocess.run(["git", "rev-parse", "--git-common-dir"], cwd=root,
                            capture_output=True, text=True, check=True).stdout.strip()
    return (root / common).resolve() / "takibi-pass-cache"


def main(argv: list[str]) -> int:
    if len(argv) < 3 or argv[1] != "--":
        print("usage: buildcheck_pass_cache.py NAME -- COMMAND [ARG...]", file=sys.stderr)
        return 2
    name, command = argv[0], argv[2:]
    if not re.fullmatch(r"[A-Za-z0-9_.-]+", name):
        print(f"error: buildcheck-pass-cache: bad name {name!r}", file=sys.stderr)
        return 2
    if os.environ.get("TAKIBI_PASS_CACHE") != "1" or os.environ.get("TAKIBI_LAND_ALLCHECK"):
        return subprocess.run(command, check=False).returncode
    root = Path(__file__).resolve().parent.parent
    key = compute_key(root, name, command)
    store = cache_dir(root)
    receipt = store / f"{name}-{key}.json"
    try:
        record = json.loads(receipt.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        record = None
    if isinstance(record, dict) and record.get("key") == key and record.get("name") == name:
        sys.stdout.write(record.get("output", ""))
        print(f"REUSED {name}: inputs byte-identical to its pass in {record.get('root')} "
              f"at {record.get('time')} (key {key[:16]}, #1854)")
        return 0
    result = subprocess.run(command, check=False, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    sys.stdout.write(result.stdout)
    if result.returncode != 0:
        return result.returncode
    after = compute_key(root, name, command)
    if after != key:
        print(f"note: buildcheck-pass-cache: {name}: inputs changed during the run; no receipt")
        return 0
    store.mkdir(parents=True, exist_ok=True)
    temp = store / f".{receipt.name}.{os.getpid()}"
    temp.write_text(json.dumps({
        "name": name, "key": key, "root": str(root), "output": result.stdout,
        "time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }), encoding="utf-8")
    os.replace(temp, receipt)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
