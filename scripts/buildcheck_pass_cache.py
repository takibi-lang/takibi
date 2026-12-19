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
import time
from pathlib import Path

SCHEMA = "takibi-buildcheck-pass-cache v1"
TREES = ("kernel", "scripts")
ENV_INPUTS = ("TAKIBI_KERNEL_COMPILE_FLAGS",)


def file_digest(path: Path) -> str:
    h = hashlib.sha256()
    if path.is_symlink():
        h.update(b"L\0" + os.readlink(path).encode() + b"\0")
    try:
        mode = path.stat().st_mode
        data = path.read_bytes()
    except OSError:
        return "unreadable"
    h.update(b"x" if mode & 0o111 else b"-")
    h.update(data)
    return h.hexdigest()


def tree_inputs(root: Path, top: str, inputs: dict[str, str]) -> int:
    count = 0
    for dirpath, dirnames, filenames in os.walk(root / top, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
        for name in sorted(filenames):
            path = Path(dirpath) / name
            inputs["file:" + path.relative_to(root).as_posix()] = file_digest(path)
            count += 1
    return count


def shared_libraries(binary: Path) -> list[str]:
    try:
        out = subprocess.run(["ldd", str(binary)], capture_output=True, text=True,
                             check=False).stdout
    except OSError:
        return []
    return sorted(set(re.findall(r"(/\S+)\s+\(0x", out)))


def collect_inputs(root: Path, name: str, command: list[str], env=os.environ) -> dict[str, str]:
    """Every input the check can read, as name -> SHA-256 (or literal value)."""
    inputs = {"schema": SCHEMA, "name": name, "python": sys.version,
              "machine": platform.machine(), "argv": json.dumps(command)}
    for var in ENV_INPUTS:
        inputs["env:" + var] = json.dumps(env.get(var))
    for arg in command:
        path = Path(arg) if os.path.isabs(arg) else root / arg
        inside = any(path.resolve().is_relative_to((root / t).resolve()) for t in TREES)
        if path.is_file() and not inside:
            inputs["binary:" + arg] = file_digest(path)
            for lib in shared_libraries(path):
                inputs["library:" + lib] = file_digest(Path(lib))
    for top in TREES:
        if tree_inputs(root, top, inputs) == 0:
            raise SystemExit(f"error: buildcheck-pass-cache: {top}/ has no files under {root}")
    return inputs


def key_of(inputs: dict[str, str]) -> str:
    h = hashlib.sha256()
    for k in sorted(inputs):
        h.update(k.encode() + b"\0" + inputs[k].encode() + b"\0")
    return h.hexdigest()


def explain_miss(store: Path, name: str, inputs: dict[str, str]) -> str | None:
    """Name the inputs that differ from this check's newest receipt."""
    newest = None
    for path in store.glob(f"{name}-*.json"):
        try:
            record = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if record.get("name") == name and (newest is None or record.get("time_ns", 0) > newest.get("time_ns", 0)):
            newest = record
    if newest is None or not isinstance(newest.get("inputs"), dict):
        return None
    old = newest["inputs"]
    differ = sorted(k for k in set(old) | set(inputs)
                    if old.get(k) != (inputs[k][:16] if k in inputs else None))
    shown = ", ".join(differ[:5]) + (f" and {len(differ) - 5} more" if len(differ) > 5 else "")
    return f"{len(differ)} input(s) differ from the newest receipt ({newest.get('root')}): {shown}"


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
    inputs = collect_inputs(root, name, command)
    key = key_of(inputs)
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
    why = explain_miss(store, name, inputs) if store.is_dir() else None
    print(f"note: buildcheck-pass-cache: {name}: no receipt for key {key[:16]}; running"
          + (f"; {why}" if why else ""))
    result = subprocess.run(command, check=False, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, text=True)
    sys.stdout.write(result.stdout)
    if result.returncode != 0:
        return result.returncode
    if key_of(collect_inputs(root, name, command)) != key:
        print(f"note: buildcheck-pass-cache: {name}: inputs changed during the run; no receipt")
        return 0
    store.mkdir(parents=True, exist_ok=True)
    temp = store / f".{receipt.name}.{os.getpid()}"
    temp.write_text(json.dumps({
        "name": name, "key": key, "root": str(root), "output": result.stdout,
        "inputs": {k: v[:16] for k, v in inputs.items()}, "time_ns": time.time_ns(),
        "time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    }), encoding="utf-8")
    os.replace(temp, receipt)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
