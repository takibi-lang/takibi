#!/usr/bin/env python3
"""hardware.lock against the shared takibi-hardware cache (GitHub issue #1549).

(no arguments)
    hardware.lock must hold exactly URL and a full 40-hex COMMIT. When the
    pinned checkout exists under TAKIBI_HARDWARE_HOME/checkouts/<COMMIT>
    (scripts/fetch_hardware.sh's layout), its HEAD must be that commit and
    its tracked files unmodified. A missing checkout is not an error: a
    fresh clone has not fetched yet, and fetch_hardware.sh creates it at the
    pinned commit. No network access.

--controls
    Plant a cache at another commit, a dirty cache, and malformed locks; all
    must be refused, and a matching clean cache accepted.

--tools
    The riscv32 tools #1553 needs are present: qemu-system-riscv32, llc-20
    with the riscv32 target, ld.lld-20, and the hardware toolchain's
    riscv-none-elf-gcc under TAKIBI_HARDWARE_HOME. Not in any aggregate: it
    depends on the container image and the downloaded hardware toolchain.
"""
import glob
import os
import re
import shutil
import subprocess
import sys
import tempfile

from pass_line import CaseCount, report_pass

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
KEYS = ("URL", "COMMIT")


def parse_lock(text):
    """Return ({key: value}, []) or (None, [errors])."""
    fields, errors = {}, []
    for n, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        key, sep, value = line.partition("=")
        if not sep or key not in KEYS:
            errors.append("line %d: unknown entry %r" % (n, line))
        elif key in fields:
            errors.append("line %d: duplicate %s" % (n, key))
        else:
            fields[key] = value
    for key in KEYS:
        if key not in fields:
            errors.append("missing %s" % key)
    if "COMMIT" in fields and not re.fullmatch(r"[0-9a-f]{40}",
                                               fields["COMMIT"]):
        errors.append("COMMIT is not a full lowercase hash")
    return (None, errors) if errors else (fields, [])


def git(cwd, *args):
    return subprocess.run(["git", "-C", cwd] + list(args), check=True,
                          capture_output=True, text=True).stdout.strip()


def cache_errors(home, commit):
    """Errors for the cached checkout of commit; None when not fetched."""
    path = os.path.join(home, "checkouts", commit)
    if not os.path.isdir(os.path.join(path, ".git")):
        return None
    errors = []
    head = git(path, "rev-parse", "HEAD")
    if head != commit:
        errors.append("%s is at %s, hardware.lock says %s"
                      % (path, head, commit))
    if git(path, "status", "--porcelain", "--untracked-files=no"):
        errors.append("%s has local changes" % path)
    return errors


def check():
    lock = os.path.join(ROOT, "hardware.lock")
    with open(lock) as f:
        fields, errors = parse_lock(f.read())
    if errors:
        for e in errors:
            print("ERROR hardware.lock: %s" % e, file=sys.stderr)
        return 1
    home = os.environ.get("TAKIBI_HARDWARE_HOME",
                          os.path.expanduser("~/.takibi-hardware"))
    cache = cache_errors(home, fields["COMMIT"])
    if cache:
        for e in cache:
            print("ERROR hardware-lock: %s" % e, file=sys.stderr)
        return 1
    state = "not fetched" if cache is None else "matches"
    if os.environ.get("TAKIBI_HARDWARE_DIR"):
        state += "; TAKIBI_HARDWARE_DIR overrides it, unchecked"
    report_pass("hardware-lock",
                "hardware.lock well formed, cache %s (%s)"
                % (state, fields["COMMIT"][:12]),
                fields=len(fields))
    return 0


def controls():
    cases = CaseCount()
    good = "URL=https://example.invalid/hw.git\nCOMMIT=%s\n" % ("a" * 40)

    def expect(name, refused, got):
        cases.note()
        if bool(got) != refused:
            print("FAIL hardware-lock control %s: refused=%s, expected %s"
                  % (name, bool(got), refused), file=sys.stderr)
            sys.exit(1)

    expect("good lock", False, parse_lock(good)[1])
    expect("short hash", True, parse_lock(good.replace("a" * 40, "a" * 12))[1])
    expect("missing URL", True, parse_lock(good.split("\n", 1)[1])[1])
    expect("duplicate COMMIT", True,
           parse_lock(good + "COMMIT=%s\n" % ("b" * 40))[1])
    expect("unknown key", True, parse_lock(good + "BRANCH=main\n")[1])

    with tempfile.TemporaryDirectory() as home:
        env = ["-c", "user.name=c", "-c", "user.email=c@c", "-c",
               "commit.gpgsign=false"]
        src = os.path.join(home, "src")
        os.mkdir(src)
        git(src, "init", "-q")
        with open(os.path.join(src, "f"), "w") as f:
            f.write("1\n")
        git(src, "add", "f")
        git(src, *env, "commit", "-qm", "one")
        first = git(src, "rev-parse", "HEAD")
        with open(os.path.join(src, "f"), "w") as f:
            f.write("2\n")
        git(src, *env, "commit", "-qam", "two")
        second = git(src, "rev-parse", "HEAD")
        os.mkdir(os.path.join(home, "checkouts"))

        expect("not fetched", False, cache_errors(home, first))
        cached = os.path.join(home, "checkouts", first)
        shutil.copytree(src, cached)
        git(cached, "checkout", "-q", "--detach", first)
        expect("matching cache", False, cache_errors(home, first))
        git(cached, "checkout", "-q", "--detach", second)
        expect("cache at another commit", True, cache_errors(home, first))
        git(cached, "checkout", "-q", "--detach", first)
        with open(os.path.join(cached, "f"), "w") as f:
            f.write("edited\n")
        expect("dirty cache", True, cache_errors(home, first))
    report_pass("hardware-lock-controls",
                "malformed locks, a cache at another commit and a dirty "
                "cache are refused", cases=cases.ran)
    return 0


def tools():
    home = os.environ.get("TAKIBI_HARDWARE_HOME",
                          os.path.expanduser("~/.takibi-hardware"))
    missing, found = [], []
    for exe in ("qemu-system-riscv32", "llc-20", "ld.lld-20"):
        if shutil.which(exe) is None:
            missing.append(exe)
        else:
            found.append(exe)
    if shutil.which("llc-20"):
        out = subprocess.run(["llc-20", "--version"], capture_output=True,
                             text=True).stdout
        if not re.search(r"^\s*riscv32\s", out, re.M):
            missing.append("llc-20 riscv32 target")
        else:
            found.append("llc-20 riscv32")
    gcc = glob.glob(os.path.join(home, "toolchain", "riscv-gcc-*", "bin",
                                 "riscv-none-elf-gcc"))
    if not gcc:
        missing.append("%s/toolchain/riscv-gcc-*/bin/riscv-none-elf-gcc "
                       "(make hardware-linux-sim installs it)" % home)
    else:
        found.append(gcc[0])
    if missing:
        for m in missing:
            print("ERROR riscv32-tools: missing %s" % m, file=sys.stderr)
        return 1
    report_pass("riscv32-tools", "qemu-system-riscv32, llc-20 riscv32, "
                "ld.lld-20 and %s present" % gcc[0], tools=len(found))
    return 0


def main(argv):
    if argv[1:] == []:
        return check()
    if argv[1:] == ["--controls"]:
        return controls()
    if argv[1:] == ["--tools"]:
        return tools()
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
