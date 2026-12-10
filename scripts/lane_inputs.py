#!/usr/bin/env python3
"""Declared inputs of each allcheck lane, and the check that they are complete.

GitHub issue #1555, stage 1. A lane verdict may be reused only when every
input the lane reads is unchanged. This file reads the machine-readable
inventory scripts/lane_inputs.json and offers three commands:

  trace LANE OUT     run the lane's own recipe (its kernel prerequisites
                     assumed already built) under strace, and write the files
                     it read and the programs it executed to OUT (JSON).
  check LANE TRACE   compare a trace against the inventory. Every file the
                     lane read must be declared: a repository file by an
                     input pattern of the lane (or of "shared"), a system
                     file by a tool's path prefix, anything else by an
                     "ignore" prefix with its reason. An undeclared read is a
                     FAIL that names the file. A declared input that the
                     trace never touched is reported as a NOTE (over-declaring
                     costs cache hits, never soundness).
  key LANE           print the lane's cache key: sha256 over the declared
                     input files' paths and contents, the tool fingerprints,
                     and the declared environment variables.

The trace is a witness for ONE run, so it shows that the inventory covers the
paths that run took; a branch the green run did not take may read more. That
limit is why the inventory declares whole directories (kernel/tests/, the
lane's scripts) rather than the exact files one run opened, and why the cache
(stage 2) reuses green verdicts only.
"""

import fnmatch
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
INVENTORY = REPO / "scripts" / "lane_inputs.json"

# pid  syscall(args) = result
LINE = re.compile(r"^(\d+)\s+(?:<\.\.\. )?(\w+)\((.*)\)\s+=\s+(-?\d+|\?)")
STRING = re.compile(r'"((?:[^"\\]|\\.)*)"')


def load(path=None):
    # TAKIBI_LANE_INPUTS points the controls at a scratch inventory.
    path = path or os.environ.get("TAKIBI_LANE_INPUTS") or INVENTORY
    return json.loads(Path(path).read_text(encoding="utf-8"))


def _unescape(text):
    return text.encode("latin-1").decode("unicode_escape")


def parse_trace(lines, start_cwd):
    """Return (read, written, executed) absolute path sets from strace -f output.

    Tracks each process's cwd across clone/fork and chdir so relative opens
    resolve as the kernel resolved them. Unfinished/resumed pairs are joined
    by strace's -qq output being line-complete under --seccomp-bpf only for
    the result, so the parser keys on the first line of each call.
    """
    cwd = {}
    pending = {}
    read, written, executed = set(), set(), set()
    root_cwd = str(start_cwd)

    def resolve(pid, path):
        if path.startswith("/"):
            return os.path.normpath(path)
        return os.path.normpath(os.path.join(cwd.get(pid, root_cwd), path))

    for raw in lines:
        raw = raw.rstrip("\n")
        m_unfinished = re.match(r"^(\d+)\s+(\w+)\((.*) <unfinished \.\.\.>$", raw)
        if m_unfinished:
            pending[m_unfinished.group(1)] = (m_unfinished.group(2), m_unfinished.group(3))
            continue
        m_resumed = re.match(r"^(\d+)\s+<\.\.\. (\w+) resumed>(.*)\)\s+=\s+(-?\d+|\?)", raw)
        if m_resumed:
            pid = m_resumed.group(1)
            call, args = pending.pop(pid, (m_resumed.group(2), ""))
            args = args + m_resumed.group(3)
            result = m_resumed.group(4)
        else:
            m = LINE.match(raw)
            if not m:
                continue
            pid, call, args, result = m.groups()
        if call in ("clone", "clone3", "fork", "vfork"):
            if result not in ("?",) and int(result) > 0:
                cwd[result] = cwd.get(pid, root_cwd)
            continue
        if result == "?" or int(result) < 0:
            continue
        strings = [_unescape(s) for s in STRING.findall(args)]
        if call == "chdir" and strings:
            cwd[pid] = resolve(pid, strings[0])
        elif call == "execve" and strings:
            executed.add(resolve(pid, strings[0]))
        elif call in ("open", "openat") and strings:
            path = resolve(pid, strings[0])
            if re.search(r"O_WRONLY|O_RDWR|O_CREAT|O_TRUNC", args):
                written.add(path)
            elif "O_DIRECTORY" not in args:
                read.add(path)
    return read, written, executed


def trace(lane, out):
    inv = load()
    entry = inv["lanes"][lane]
    assume = []
    for prereq in entry.get("prereqs", []):
        assume += ["--assume-old", prereq]
    raw = Path(str(out) + ".strace")
    command = ["strace", "-f", "-qq", "--seccomp-bpf", "-e",
               "trace=open,openat,execve,chdir,clone,clone3,fork,vfork",
               "-o", str(raw), "make", "--no-print-directory", *assume, lane]
    print("lane_inputs: " + " ".join(shlex.quote(c) for c in command), flush=True)
    status = subprocess.run(command, cwd=REPO).returncode
    read, written, executed = parse_trace(raw.read_text(errors="replace").splitlines(), REPO)
    Path(out).write_text(json.dumps({
        "lane": lane, "status": status, "repo": str(REPO),
        "read": sorted(read - written), "written": sorted(written),
        "executed": sorted(executed),
    }, indent=1) + "\n", encoding="utf-8")
    return status


def entry_of(inv, lane):
    """The lane's own narrow inventory, else the coarse "qemu_default" one.

    The coarse entry is conservative: every tracked file under scripts/ and
    the kernel's test fixtures, Makefile and *.mk, and every file the QEMU
    and user builds wrote (artifacts). It over-invalidates rather than
    under-invalidates, and needs no trace (#1555 D4 point 2: strace perturbs
    guest timing, so no lane is traced in a land).
    """
    if lane in inv.get("lanes", {}):
        return inv["lanes"][lane]
    return inv["qemu_default"]


def inventory_name(inv, lane):
    return lane if lane in inv.get("lanes", {}) else "qemu_default"


def _patterns(inv, lane):
    entry = entry_of(inv, lane)
    # "scripts": the scripts/ files the lane executes (#1555 D41), derived by
    # scripts/lane_scripts.py and checked complete by check_lane_scripts.py.
    return inv.get("shared", []) + entry.get("inputs", []) + entry.get("scripts", [])


def _matches(rel, patterns):
    for pattern in patterns:
        if pattern.endswith("/"):
            if rel.startswith(pattern):
                return True
        elif fnmatch.fnmatchcase(rel, pattern):
            return True
    return False


def _tool_prefixes(inv, lane):
    names = inv.get("shared_tools", []) + entry_of(inv, lane).get("tools", [])
    prefixes = []
    for name in names:
        prefixes += inv["tools"][name]["paths"]
    return prefixes


def classify(inv, lane, trace_data):
    """Return (undeclared, unused) for one lane's trace."""
    repo = trace_data["repo"].rstrip("/") + "/"
    patterns = _patterns(inv, lane)
    outputs = inv.get("outputs", [])
    prefixes = _tool_prefixes(inv, lane)
    ignore = [item["prefix"] for item in inv.get("ignore", [])]
    undeclared = []
    seen_repo = set()
    for path in trace_data["read"] + trace_data["executed"]:
        if path.startswith(repo):
            rel = path[len(repo):]
            if _matches(rel, outputs) and not _matches(rel, patterns):
                continue  # this run's own scratch, not an input
            if _matches(rel, patterns):
                seen_repo.add(rel)
                continue
            undeclared.append("repo " + rel)
            continue
        if any(path.startswith(p) for p in prefixes):
            continue
        if any(path.startswith(p) for p in ignore):
            continue
        undeclared.append("system " + path)
    unused = [p for p in entry_of(inv, lane).get("inputs", [])
              if not any(_matches(rel, [p]) for rel in seen_repo)]
    return sorted(set(undeclared)), unused


def check(lane, trace_path):
    inv = load()
    data = json.loads(Path(trace_path).read_text(encoding="utf-8"))
    if data.get("lane") != lane:
        print(f"FAIL lane-inputs: trace is of {data.get('lane')}, not {lane}", file=sys.stderr)
        return 1
    if data.get("status") != 0:
        print(f"FAIL lane-inputs: traced run of {lane} exited {data.get('status')};"
              " only a green run is a witness", file=sys.stderr)
        return 1
    undeclared, unused = classify(inv, lane, data)
    for item in unused:
        print(f"NOTE lane-inputs: {lane} declares {item}, which this run did not read")
    if undeclared:
        for item in undeclared:
            print(f"FAIL lane-inputs: {lane} read undeclared {item}", file=sys.stderr)
        return 1
    print(f"PASS lane-inputs: {lane} read {len(data['read'])} files, all declared")
    return 0


def declared_files(inv, lane, repo=REPO):
    patterns = _patterns(inv, lane)
    tracked = subprocess.run(["git", "ls-files", "-z"], cwd=repo, check=True,
                             capture_output=True).stdout.decode().split("\0")
    files = {f for f in tracked if f and _matches(f, patterns)}
    # Build outputs are untracked: declared by exact path or glob.
    for pattern in patterns:
        if any(ch in pattern for ch in "*?[") or not pattern.endswith("/"):
            for path in repo.glob(pattern):
                if path.is_file():
                    files.add(str(path.relative_to(repo)))
    # Build output directories: every file on disk, tracked or not.
    # Measurements the build writes beside its outputs that vary between
    # rebuilds of identical sources and that no lane reads (#1555): keying
    # them would make every land miss.
    ignored = [item["glob"] for item in entry_of(inv, lane).get("artifact_ignore", [])]
    for directory in entry_of(inv, lane).get("artifacts", []):
        root = repo / directory
        for dirpath, _dirs, names in os.walk(root):
            for name in names:
                rel = str((Path(dirpath) / name).relative_to(repo))
                if not any(fnmatch.fnmatchcase(rel, glob) for glob in ignored):
                    files.add(rel)
    return sorted(files)


def tool_fingerprint(inv, name):
    tool = inv["tools"][name]
    out = subprocess.run(tool["version"], capture_output=True, text=True)
    return f"{name}:{out.returncode}:{out.stdout}{out.stderr}"


def component(inv, lane, rel):
    """The key component a declared file belongs to, for the miss diagnostic."""
    for directory in entry_of(inv, lane).get("artifacts", []):
        if rel.startswith(directory):
            return "artifacts"
    if rel.startswith("scripts/"):
        return "scripts"
    if rel == "Makefile" or rel.endswith(".mk"):
        return "make"
    if rel.startswith("kernel/tests/"):
        return "tests"
    return "other"


def key_parts(lane, repo=REPO, inv=None):
    """Return {component: sha256 hex} for LANE's inventory (#1555 D41).

    The components (scripts, make, tests, artifacts, other, tools, env) only
    name what changed when a verdict misses; reuse still needs the whole
    key (combine()) to match exactly.
    """
    if inv is None:
        inv = load(None if repo == REPO else repo / "scripts" / "lane_inputs.json")
    digests = {}

    def part(name):
        return digests.setdefault(name, hashlib.sha256())
    for rel in declared_files(inv, lane, repo):
        digest = part(component(inv, lane, rel))
        digest.update(f"file {rel}\n".encode())
        try:
            digest.update(hashlib.sha256((repo / rel).read_bytes()).digest())
        except FileNotFoundError:  # removed while listed: no stable key
            digest.update(b"missing")
    for name in sorted(set(inv.get("shared_tools", []) + entry_of(inv, lane).get("tools", []))):
        part("tools").update(("tool " + tool_fingerprint(inv, name) + "\n").encode())
    for var in sorted(inv.get("shared_env", []) + entry_of(inv, lane).get("env", [])):
        part("env").update(f"env {var}={os.environ.get(var, '')}\n".encode())
    parts = {"inventory": hashlib.sha256(inventory_name(inv, lane).encode()).hexdigest()}
    parts.update({name: d.hexdigest() for name, d in sorted(digests.items())})
    return parts


def combine(parts):
    """The lane key: one hash over every component."""
    digest = hashlib.sha256()
    for name in sorted(parts):
        digest.update(f"{name}={parts[name]}\n".encode())
    return digest.hexdigest()


def changed(old_parts, new_parts):
    """The component names whose hash differs, for the miss line."""
    if not isinstance(old_parts, dict):
        return ["unknown (the verdict records no components)"]
    return sorted(n for n in set(old_parts) | set(new_parts)
                  if old_parts.get(n) != new_parts.get(n))


def key(lane, repo=REPO, inv=None):
    # Keyed by inventory, not lane: lanes sharing qemu_default share a key,
    # so one land hashes it once (scripts/lane_cache.py memoizes it).
    return combine(key_parts(lane, repo, inv))


def main(argv):
    if len(argv) >= 3 and argv[0] == "trace":
        return trace(argv[1], argv[2])
    if len(argv) == 3 and argv[0] == "check":
        return check(argv[1], argv[2])
    if len(argv) == 2 and argv[0] == "key":
        print(key(argv[1]))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
