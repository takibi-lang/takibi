#!/usr/bin/env python3
"""GitHub issues #1355 and #1358: every download the build makes is pinned.

Alpine keeps only a branch's latest package revision, so a pinned
revision's URL can 404 one day, or a URL can start serving other bytes.
Nothing noticed until a clean build failed. This check refuses:

  * a `curl` or `wget` recipe line in the Makefile outside `define fetch_pinned`,
    the one fetch that verifies a sha256 before a rule can use the file;
  * a `*_URL` variable with no `*_SHA256` partner of 64 hex digits;
  * a package whose `*_APK`, the file it is kept in, is not named after its
    `*_URL` (#2470): a changed pin would leave the old file in place.

In scripts/*.sh (#1358) it refuses:

  * a `name=https://...` assignment with no `<stem>sha` / `<stem>SHA256`
    partner of 64 hex digits (`toolchain_url` pairs with `toolchain_sha`,
    `TLA_URL` with `TLA_SHA256`, `url` with `sha`);
  * a curl or wget command, whatever its first argument, that names a URL literally, or fetches through
    a variable that is neither a pinned URL nor a function parameter
    (`local url=$1`) of a script that checks sha256sum. A command with
    `--noproxy` talks to the board on the test LAN, not the internet.

In .github/workflows/*.yml (#1359) the scripts/*.sh rules apply to the
`run:` text: CI must not fetch a URL that no sha256 pins.

The recipe of fetch_pinned itself is run on small files, with a stand-in for
curl (#1533): a file from $(TAKIBI_PINNED_CACHE) is used only when its sha256
is the pinned one, a wrong one is fetched again, and wrong bytes from either
source never become the target.

Planted inputs with one of each are refused too, so the check cannot pass
by matching nothing.
"""
import hashlib
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent

URL_RE = re.compile(r"^([A-Z0-9_]+)_URL\s*:?=\s*\S", re.M)
APK_URL_RE = re.compile(r"^([A-Z0-9_]+)_URL\s*:?=\s*\S+\.apk\s*$", re.M)
SHA_RE = re.compile(r"^([A-Z0-9_]+)_SHA256\s*:?=\s*([0-9a-f]{64})\s*$", re.M)


def problems(text: str) -> list[str]:
    found: list[str] = []
    in_macro = False
    for number, line in enumerate(text.splitlines(), 1):
        if line.startswith("define fetch_pinned"):
            in_macro = True
            continue
        if in_macro and line.startswith("endef"):
            in_macro = False
            continue
        if not in_macro and line.startswith("\t") and re.search(r"\b(?:curl|wget)\b", line):
            found.append(f"line {number}: curl/wget outside fetch_pinned")
    pinned = {match.group(1) for match in SHA_RE.finditer(text)}
    for match in URL_RE.finditer(text):
        if match.group(1) not in pinned:
            found.append(f"{match.group(1)}_URL has no {match.group(1)}_SHA256")
    for stem in APK_URL_RE.findall(text):
        if not re.search(rf"^{stem}_APK\s*:?=\s*\S*/\$\(notdir \$\({stem}_URL\)\)\s*$",
                         text, re.M):
            found.append(f"{stem}_APK is not named $(notdir $({stem}_URL))")
    return found


SH_URL_RE = re.compile(r"^\s*(?:local\s+)?([A-Za-z0-9_]*?)(url|URL)=[\"']?https?://", re.M)
SH_SHA_RE = re.compile(r"^\s*(?:local\s+)?([A-Za-z0-9_]*?)(sha|SHA256)=[\"']?([0-9a-f]{64})[\"']?\s*$", re.M)
SH_PARAM_RE = re.compile(r"\blocal\s+([^;\n]*)")
# curl or wget in command position, whatever its first argument (#1795):
# at the line start, after a separator, a `run:` key or a prefix word.
# A bare word in an echo message or a `for tool in ... curl` list is not.
SH_FETCH_RE = re.compile(
    r"(?:^|[;|&($`]|\brun:|\b(?:sudo|then|do|else|exec|time|env)\s)"
    r"\s*(curl|wget)(?=\s|$)")


def sh_commands(text: str):
    """Yield (line number, command) with backslash continuations joined."""
    lines = text.splitlines()
    index = 0
    while index < len(lines):
        start = index
        command = lines[index]
        while command.endswith("\\") and index + 1 < len(lines):
            index += 1
            command = command[:-1] + " " + lines[index]
        index += 1
        yield start + 1, command


def sh_problems(text: str) -> list[str]:
    found: list[str] = []
    pins = {(m.group(1), m.group(2)) for m in SH_SHA_RE.finditer(text)}
    urls: set[str] = set()
    for m in SH_URL_RE.finditer(text):
        stem, kind = m.group(1), m.group(2)
        name = stem + kind
        urls.add(name)
        if (stem, "sha" if kind == "url" else "SHA256") not in pins:
            found.append(f"{name} has no {stem}{'sha' if kind == 'url' else 'SHA256'} of 64 hex digits")
    params: set[str] = set()
    if "sha256sum" in text:
        for m in SH_PARAM_RE.finditer(text):
            for part in m.group(1).split():
                name, _, value = part.partition("=")
                if re.fullmatch(r"\$[1-9]", value):
                    params.add(name)
    for number, command in sh_commands(text):
        stripped = command.lstrip()
        if stripped.startswith("#") or not SH_FETCH_RE.search(command):
            continue
        if "--noproxy" in command:
            continue
        if re.search(r"https?://", command):
            found.append(f"line {number}: curl/wget names a URL literally")
            continue
        names = set(re.findall(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)", command))
        if not names & (urls | params):
            found.append(f"line {number}: curl/wget fetches no pinned URL")
    return found


GOOD, BAD = b"pinned bytes", b"other  bytes"
# name, the cached file, what upstream serves (None: 404), the expected
# (target, curl was called, cached file afterwards).
FETCH_CASES = (
    ("no cache directory, upstream good", "unset", GOOD, (GOOD, True, None)),
    ("no cache directory, upstream wrong", "unset", BAD, (None, True, None)),
    ("empty cache, upstream good", None, GOOD, (GOOD, True, GOOD)),
    ("empty cache, upstream wrong", None, BAD, (None, True, None)),
    ("cached, upstream removed", GOOD, None, (GOOD, False, GOOD)),
    ("wrong cached file, upstream good", BAD, GOOD, (GOOD, True, GOOD)),
    ("wrong cached file, upstream removed", BAD, None, (None, True, BAD)),
    ("wrong cached file, upstream wrong", BAD, BAD, (None, True, BAD)),
)


def fetch_problems(text: str) -> list[str]:
    """Run the Makefile's own fetch_pinned on FETCH_CASES."""
    macro = re.search(r"^define fetch_pinned\n.*?^endef\n", text, re.M | re.S)
    if not macro:
        return ["no define fetch_pinned"]
    found = []
    pin = hashlib.sha256(GOOD).hexdigest()
    for name, cached, upstream, expected in FETCH_CASES:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Makefile").write_text(
                "MAKE_PID := 1\n" + macro.group(0) +
                f"x.apk:\n\t$(call fetch_pinned,https://example.invalid/x.apk,{pin})\n")
            (root / "bin").mkdir()
            curl = root / "bin" / "curl"
            curl.write_text('#!/bin/sh\n: > called\n[ -f upstream ] || exit 22\n'
                            'while [ "$1" != -o ]; do shift; done\ncp upstream "$2"\n')
            curl.chmod(0o755)
            if upstream is not None:
                (root / "upstream").write_bytes(upstream)
            env = {k: v for k, v in os.environ.items()
                   if k not in ("MAKEFLAGS", "MFLAGS", "MAKELEVEL", "TAKIBI_PINNED_CACHE")}
            env["PATH"] = f"{root / 'bin'}:{env['PATH']}"
            kept = root / "cache" / pin
            if cached != "unset":
                env["TAKIBI_PINNED_CACHE"] = str(root / "cache")
            if isinstance(cached, bytes):
                kept.parent.mkdir()
                kept.write_bytes(cached)
            run = subprocess.run(["make", "-s", "x.apk"], cwd=root, env=env,
                                 capture_output=True, text=True, timeout=10)
            target = root / "x.apk"
            got = (target.read_bytes() if target.exists() else None,
                   (root / "called").exists(),
                   kept.read_bytes() if kept.exists() else None)
            if got != expected or (run.returncode == 0) != (expected[0] is not None):
                found.append(f"fetch_pinned, {name}: (target, fetched, cached) is {got} "
                             f"with exit {run.returncode}, expected {expected}")
    return found


def main() -> int:
    text = (ROOT / "Makefile").read_text()
    found = problems(text) + fetch_problems(text)
    if found:
        for item in found:
            print(f"FAIL pinned-downloads: Makefile {item}", file=sys.stderr)
        return 1
    scripts = sorted((ROOT / "scripts").glob("*.sh"))
    sh_found = 0
    sh_urls = 0
    for path in scripts:
        script = path.read_text()
        sh_urls += len(SH_URL_RE.findall(script))
        for item in sh_problems(script):
            sh_found += 1
            print(f"FAIL pinned-downloads: scripts/{path.name} {item}", file=sys.stderr)
    workflows = sorted((ROOT / ".github" / "workflows").glob("*.yml"))
    for path in workflows:
        for item in sh_problems(path.read_text()):
            sh_found += 1
            print(f"FAIL pinned-downloads: .github/workflows/{path.name} {item}", file=sys.stderr)
    if sh_found:
        return 1
    # Each verification taken out in turn: the cases above must notice.
    check = '| sha256sum -c --quiet -'
    trusting = text.replace('| sha256sum -c --status -', '| cat >/dev/null')
    unverified = text.replace(check, '| cat >/dev/null')
    if trusting == text or unverified == text or not fetch_problems(unverified) or \
            not fetch_problems(trusting):
        print("FAIL pinned-downloads: a fetch_pinned without a sha256 check was not refused",
              file=sys.stderr)
        return 1
    planted_yml = ("    steps:\n      - run: |\n"
                   "          wget -qO /tmp/llvm.sh https://apt.llvm.org/llvm.sh\n")
    if len(sh_problems(planted_yml)) != 1:
        print("FAIL pinned-downloads: the planted workflow was not refused", file=sys.stderr)
        return 1
    planted_sh = ("a_url=https://example.invalid/a.tgz\n"
                  "curl -o a.tgz \"$a_url\"\n"
                  "curl -fsSL \\\n  -o b https://example.invalid/b\n"
                  "curl -o c \"$other\"\n"
                  # #1795: a URL or a variable before any option
                  "wget https://example.invalid/tool.sh\n"
                  "curl https://example.invalid/install.sh | sh\n"
                  "curl \"$mirror/tool.tgz\" -o tool.tgz\n")
    if len(sh_problems(planted_sh)) != 6:
        print("FAIL pinned-downloads: the planted script was not refused", file=sys.stderr)
        return 1
    good_sh = ("a_url=https://example.invalid/a.tgz\n"
               "a_sha=" + "0" * 64 + "\n"
               "curl -o a.tgz \"$a_url\"\n"
               "curl --noproxy '*' --output x http://board/\n"
               "echo \"FAIL: httpd curl failed\"\n"
               "for tool in java curl tar; do :; done\n")
    if sh_problems(good_sh):
        print("FAIL pinned-downloads: the planted pinned script was refused", file=sys.stderr)
        return 1
    planted_apk = ("X_URL := https://example.invalid/x-1.apk\nX_SHA256 := " + "0" * 64 +
                   "\nX_APK := build/")
    if problems(planted_apk + "$(notdir $(X_URL))\n") or \
            len(problems(planted_apk + "x.apk\n")) != 1:
        print("FAIL pinned-downloads: a package kept without its revision was not refused",
              file=sys.stderr)
        return 1
    planted = ("X_URL := https://example.invalid/x\n$(X):\n\tcurl -o $@ $(X_URL)\n"
               "y.apk:\n\twget https://example.invalid/y.apk -O $@\n")
    if len(problems(planted)) != 3:
        print("FAIL pinned-downloads: the planted control was not refused", file=sys.stderr)
        return 1
    report_pass("pinned-downloads",
                f"{len(URL_RE.findall(text))} downloaded package(s), each "
                "fetched through fetch_pinned with a sha256 (its recipe refuses "
                f"wrong bytes in {len(FETCH_CASES)} cache and upstream cases), and "
                f"{sh_urls} in {len(scripts)} scripts/*.sh, each with a "
                "sha256 partner, and no unpinned fetch in "
                f"{len(workflows)} workflow(s); planted unpinned ones are refused",
                packages=len(URL_RE.findall(text)),
                script_urls=sh_urls,
                pins=len(SHA_RE.findall(text)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
