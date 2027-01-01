#!/usr/bin/env python3
"""GitHub issues #1355 and #1358: every download the build makes is pinned.

Alpine keeps only a branch's latest package revision, so a pinned
revision's URL can 404 one day, or a URL can start serving other bytes.
Nothing noticed until a clean build failed. This check refuses:

  * a `curl` or `wget` recipe line in the Makefile, and a recipe line with a
    `*_URL` that is not `scripts/fetch_pinned.sh $(X_URL) $(X_SHA256) $@`,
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

The project keeps the pinned packages in a release of its own, whose
manifest is committed as scripts/<release>.json (#1533). A pinned package, of
the Makefile or of the CPython canary (scripts/cpython_canary_packages.mk),
without a row of the same name and sha256, or without its source there, is
refused, so a pin and the release change together.

scripts/fetch_pinned.sh itself is run on small files, with a stand-in for
curl: each place it asks gives the right bytes, wrong ones or none.

Planted inputs with one of each are refused too, so the check cannot pass
by matching nothing.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from control_patch import replace_once
from fixture_sources import (LINKED, PIN_FILES, Problem, package_file, read_pins,
                             unlisted_pins, unnamed_sources)
from pass_line import CaseCount, report_pass

CASES = CaseCount()
ROOT = Path(__file__).resolve().parent.parent
FETCH = "scripts/fetch_pinned.sh"

URL_RE = re.compile(r"^([A-Z0-9_]+)_URL\s*:?=\s*\S", re.M)
APK_URL_RE = re.compile(r"^([A-Z0-9_]+)_URL\s*:?=\s*\S+\.apk\s*$", re.M)
SHA_RE = re.compile(r"^([A-Z0-9_]+)_SHA256\s*:?=\s*([0-9a-f]{64})\s*$", re.M)

FETCH_LINE_RE = re.compile(
    rf"\t{re.escape(FETCH)} \$\((\w+)_URL\) \$\(\1_SHA256\) \$@\s*")


def problems(text: str) -> list[str]:
    found: list[str] = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.startswith("\t"):
            continue
        if re.search(r"\b(?:curl|wget)\b", line):
            found.append(f"line {number}: curl/wget instead of {FETCH}")
        elif re.search(r"_URL\)|fetch_pinned", line) and not FETCH_LINE_RE.fullmatch(line):
            found.append(f"line {number}: not {FETCH} $(X_URL) $(X_SHA256) $@")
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


RELEASE_RE = re.compile(r"^release=(\S+)$", re.M)
NEW_RELEASE = (
    "A pinned package changes together with a release that holds it and its source: "
    "run `python3 scripts/fixture_sources.py collect DIR`, ask the maintainer to approve "
    "a new release fixtures-<date> of DIR, then commit its manifest.json as "
    f"scripts/fixtures-<date>.json in place of the old one and name it in `release=` of {FETCH} "
    '(docs/BUILD_CHECKS.md, "Changing a pinned package")')


def release_problems(texts: list[str], manifest: dict) -> list[str]:
    """The packages pinned in `texts` that the committed manifest does not hold."""
    try:
        return ([item for text in texts for item in unlisted_pins(manifest, read_pins(text))]
                + unnamed_sources(manifest, LINKED))
    except Problem as error:
        return [str(error)]


GOOD, BAD = b"pinned bytes", b"other  bytes"
CACHE, RELEASE, ORIGIN = "cache", "release", "origin"
# An x86_64 URL, and the x86_64- asset of the release that it asks for.
RELEASE64, ORIGIN64 = "release-x86_64", "origin-x86_64"
NO_CACHE = "no cache directory"
# name, the cached file, whether the manifest has a row, what the release and
# the origin serve (None: 404), and what must follow: the target, the places
# that curl asked, the cached file, the places with a WARN.
FETCH_CASES = (
    ("cache hit", GOOD, True, GOOD, GOOD, (GOOD, [], GOOD, [])),
    ("cache hit, all else gone", GOOD, True, None, None, (GOOD, [], GOOD, [])),
    ("no cache, release serves", NO_CACHE, True, GOOD, None, (GOOD, [RELEASE], None, [])),
    ("empty cache, release serves", None, True, GOOD, None, (GOOD, [RELEASE], GOOD, [])),
    ("wrong cached file, release serves", BAD, True, GOOD, None,
     (GOOD, [RELEASE], GOOD, [CACHE])),
    ("wrong cached file, origin serves", BAD, True, None, GOOD,
     (GOOD, [RELEASE, ORIGIN], GOOD, [CACHE, RELEASE])),
    ("release 404, origin serves", None, True, None, GOOD,
     (GOOD, [RELEASE, ORIGIN], GOOD, [RELEASE])),
    ("release wrong, origin serves", None, True, BAD, GOOD,
     (GOOD, [RELEASE, ORIGIN], GOOD, [RELEASE])),
    ("release 404, origin wrong", None, True, None, BAD,
     (None, [RELEASE, ORIGIN], None, [RELEASE, ORIGIN])),
    ("both wrong", None, True, BAD, BAD,
     (None, [RELEASE, ORIGIN], None, [RELEASE, ORIGIN])),
    ("all fail", BAD, True, None, None,
     (None, [RELEASE, ORIGIN], BAD, [CACHE, RELEASE, ORIGIN])),
    ("no row, origin serves", None, False, GOOD, GOOD, (GOOD, [ORIGIN], GOOD, [])),
    ("no row, origin 404", NO_CACHE, False, GOOD, None, (None, [ORIGIN], None, [ORIGIN])),
    ("x86_64, release serves", None, True, GOOD, None, (GOOD, [RELEASE64], GOOD, [])),
    ("x86_64, origin serves", None, True, None, GOOD,
     (GOOD, [RELEASE64, ORIGIN64], GOOD, [RELEASE])),
)
# Half of the bytes arrive before a failure, as when a connection breaks.
CURL = """#!/bin/sh
for arg; do case $arg in https://*) url=$arg;; esac; done
while [ "$1" != -o ]; do shift; done
case $url in
https://github.com/takibi-lang/takibi/releases/download/fixtures-1/x.apk) place=release;;
https://example.invalid/x.apk) place=origin;;
https://github.com/takibi-lang/takibi/releases/download/fixtures-1/x86_64-x.apk) place=release-x86_64;;
https://example.invalid/x86_64/x.apk) place=origin-x86_64;;
*) place=$url;;
esac
echo "$place" >> asked
[ -f "$place" ] && exec cp "$place" "$2"
printf pinned > "$2"
exit 22
"""


def fetch_problems(script: str) -> list[str]:
    """Run the text of fetch_pinned.sh on FETCH_CASES."""
    found = []
    pin = hashlib.sha256(GOOD).hexdigest()
    script = RELEASE_RE.sub("release=fixtures-1", script)
    for name, cached, row, release, origin, expected in FETCH_CASES:
        CASES.note()
        wide = name.startswith("x86_64")
        url = f"https://example.invalid/{'x86_64/' if wide else ''}x.apk"
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for directory in ("scripts", "bin", "out"):
                (root / directory).mkdir()
            (root / FETCH).write_text(script)
            (root / "scripts/fixtures-1.json").write_text(json.dumps(
                {"packages": [{"file": "x.apk", "sha256": pin if row else "0" * 64}]}, indent=1))
            curl = root / "bin/curl"
            curl.write_text(CURL)
            curl.chmod(0o755)
            for place, data in ((RELEASE64 if wide else RELEASE, release),
                                (ORIGIN64 if wide else ORIGIN, origin)):
                if data is not None:
                    (root / place).write_bytes(data)
            env = {k: v for k, v in os.environ.items() if k != "TAKIBI_PINNED_CACHE"}
            env["PATH"] = f"{root / 'bin'}:{env['PATH']}"
            kept = root / "kept" / pin
            if cached != NO_CACHE:
                env["TAKIBI_PINNED_CACHE"] = "kept"
            if isinstance(cached, bytes):
                kept.parent.mkdir()
                kept.write_bytes(cached)
            run = subprocess.run(["bash", FETCH, url, pin,
                                  "out/x.apk"], cwd=root, env=env,
                                 capture_output=True, text=True, timeout=10)
            named = {CACHE: "the cache kept", RELEASE: "the release fixtures-1",
                     ORIGIN: url}

            def places(kind: str) -> list[str]:
                lines = [line for line in run.stderr.splitlines() if line.startswith(kind)]
                return [place for place, text in named.items()
                        if any(text in line for line in lines)]

            target, asked = root / "out/x.apk", root / "asked"
            got = (target.read_bytes() if target.exists() else None,
                   asked.read_text().split() if asked.exists() else [],
                   kept.read_bytes() if kept.exists() else None, places("WARN "))
            failed = expected[0] is None
            left = [path.name for path in (root / "out").iterdir() if path != target]
            if got != expected or (run.returncode != 0) != failed or left or \
                    places("FAIL ") != (expected[3] if failed else []):
                found.append(f"{name}: (target, asked, cached, warned) is {got} with exit "
                             f"{run.returncode}, expected {expected}; left {left}; {run.stderr}")
    return found


def main() -> int:
    text = (ROOT / "Makefile").read_text()
    fetcher = (ROOT / FETCH).read_text()
    release = RELEASE_RE.findall(fetcher)
    path = ROOT / "scripts" / f"{release[0] if release else ''}.json"
    if len(release) != 1 or not path.is_file():
        print(f"FAIL pinned-downloads: {FETCH} does not name one release whose manifest is "
              f"committed as scripts/<release>.json: {release}. {NEW_RELEASE}", file=sys.stderr)
        return 1
    manifest = json.loads(path.read_text())
    found = [f"Makefile {item}" for item in problems(text)]
    found += [f"{FETCH}, {item}" for item in fetch_problems(fetcher)]
    pinning = [(ROOT / name).read_text() for name in PIN_FILES]
    held = release_problems(pinning, manifest)
    found += [f"scripts/{path.name}: {item}" for item in held]
    if held:
        found.append(NEW_RELEASE)
    if found:
        for item in found:
            print(f"FAIL pinned-downloads: {item}", file=sys.stderr)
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
    if not fetch_problems(replace_once(
            fetcher, "| sha256sum -c --status -; then", "| cat >/dev/null; then")):
        print(f"FAIL pinned-downloads: a {FETCH} without a sha256 check was not refused",
              file=sys.stderr)
        return 1
    pin_cases = [("no source", pinning, {**manifest, "sources": manifest["sources"][1:]},
                  "source main/")]
    for index, pins in enumerate(pinning):
        url, sha = read_pins(pins)[0]
        name = package_file(url)[1]
        for case, old, new, part in (
                ("another hash", sha, "0" * 64, f"{name} ({'0' * 64}) is not in"),
                ("another revision", url, url.replace(".apk", "1.apk"),
                 f"{name.replace('.apk', '1.apk')} ({sha}) is not in")):
            texts = list(pinning)
            texts[index] = replace_once(pins, old, new)
            pin_cases.append((f"{case} in {PIN_FILES[index]}", texts, manifest, part))
    for case, texts, changed, part in pin_cases:
        CASES.note()
        if not any(part in item for item in release_problems(texts, changed)):
            print(f"FAIL pinned-downloads: a pin with {case} was not refused", file=sys.stderr)
            return 1
    if not any(item.startswith("x86_64, release serves") for item in fetch_problems(
            replace_once(fetcher, "file=x86_64-$file", "file=$file"))):
        print(f"FAIL pinned-downloads: a {FETCH} that asks the release for an x86_64 package "
              "under the aarch64 name was not refused", file=sys.stderr)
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
    fetch = f"X_URL := https://example.invalid/x\nX_SHA256 := {'0' * 64}\nx:\n\t{FETCH} "
    if len(problems(planted)) != 3 or problems(fetch + "$(X_URL) $(X_SHA256) $@\n") or \
            len(problems(fetch + "$(X_URL) $(Y_SHA256) $@\n")) != 1 or \
            len(problems(fetch + "https://example.invalid/x $(X_SHA256) $@\n")) != 1:
        print("FAIL pinned-downloads: the planted control was not refused", file=sys.stderr)
        return 1
    report_pass("pinned-downloads",
                f"{len(URL_RE.findall(text))} downloaded package(s), each "
                f"fetched by {FETCH} with a sha256 ({len(FETCH_CASES)} cases of cache, "
                f"release and origin), {len(manifest['packages'])} held with their source by "
                f"{release[0]}, and "
                f"{sh_urls} in {len(scripts)} scripts/*.sh, each with a "
                "sha256 partner, and no unpinned fetch in "
                f"{len(workflows)} workflow(s); planted unpinned ones are refused",
                packages=len(URL_RE.findall(text)),
                script_urls=sh_urls,
                pins=len(SHA_RE.findall(text)),
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
