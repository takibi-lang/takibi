#!/usr/bin/env python3
"""GitHub issue #1533: collect the pinned packages with their source.

Alpine removes a superseded package revision, so the project wants to keep
the exact packages it uses, each with its corresponding source. This script
fills a directory with what one release would hold. It uploads nothing.

    fixture_sources.py collect DIR [--pins FILE]
    fixture_sources.py check DIR [--pins FILE | --manifest-only]

The packages are the `X_URL := .../x.apk` lines, each with its `X_SHA256`,
of FILE (the Makefile by default), so another list needs no new code. A package
file keeps its name, except that an x86_64 one is x86_64-<file>: Alpine names
the architectures alike, and scripts/fetch_pinned.sh asks for that name. DIR is
outside the repository or under _build. It gets, all at one level because a
release has no directories:

  * each package, checked against its pinned sha256;
  * for each origin that the packages' .PKGINFO names, the aports directory
    (APKBUILD, patches, configuration) at the commit named there, as a tar
    written the same way every time. git transfers it, so each file is bound
    to that commit by its hashes;
  * the upstream archives that the APKBUILD names, checked against its
    sha512sums. One that its URL does not give comes from Alpine's mirror;
  * the same two for each origin that LINKED names, a library linked into a
    package. Nothing in a package records the revision that was linked, so it
    is taken from the package's own aports commit, and the manifest says
    "inferred" for it, not "recorded";
  * manifest.json, computed from those files alone. The same files give the
    same bytes.

`check` needs no network. It refuses a missing, changed or extra file and a
package without its source, computes the manifest again from the files and
compares, and compares the packages with the pins. --manifest-only leaves
the pins out, for a directory older than the current ones.

Everything downloaded is data. No APKBUILD is sourced or run: `apkbuild()`
reads the few forms it knows and refuses the others. sha512sums names every
source, so where the script cannot read `source` (it is made in a loop, say),
the names come from there and the URLs are the mirror's. Archives are read in
memory, never extracted.

What it does not see: a static library that LINKED does not name. A new
package needs that question answered by a person.

Controls: scripts/check_fixture_sources_controls.py.
"""
import argparse
import fnmatch
import hashlib
import http.client
import io
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

from pass_line import report_pass

ROOT = Path(__file__).resolve().parent.parent
# Alpine's own mirror. gitlab.alpinelinux.org, the origin, stops a client that
# runs no JavaScript, git included (seen 2026-12-26). git names each object by
# its hash, so the commit of the package gives the same files from both.
APORTS = "https://github.com/alpinelinux/aports.git"
# Alpine keeps a copy of every source of the branch that the pins are from.
MIRROR = "https://distfiles.alpinelinux.org/distfiles/v3.24"
CLIENT = "fixture-sources/1"
MANIFEST = "manifest.json"
LIMIT = 256 << 20  # bytes of one download

# A release asset keeps such a name unchanged, and no path escapes DIR.
NAME_RE = re.compile(r"[A-Za-z0-9_][A-Za-z0-9._+-]*")
PIN_URL_RE = re.compile(r"^([A-Z0-9_]+)_URL\s*:?=\s*(\S+\.apk)\s*$", re.M)
PIN_SHA_RE = re.compile(r"^([A-Z0-9_]+)_SHA256\s*:?=\s*([0-9a-f]{64})\s*$", re.M)
# The files that pin the packages, each read on its own.
PIN_FILES = ("Makefile", "scripts/cpython_canary_packages.mk")
# Package name -> the aports directories of the libraries linked into it, each
# with the reason. Read from the binaries of the 2026-12 pins:
#   * busybox-extras holds no utmps code: its configuration has UTMP and WTMP
#     off, and no utmps socket path is in it.
#   * util-linux-misc holds none either: `wall`, its one user of getutxent,
#     loads libutmps.so, and no program has a socket path.
# libgcc is not listed. busybox.static is stripped and does not show it, but
# long double arithmetic in musl's printf needs it on AArch64. The GCC Runtime
# Library Exception is meant for that case. CPython's packages hold no static
# library and load every shared one from another of them.
LINKED = {
    "busybox-static": (
        ("main/musl", "a static program; MUSL_LOCPATH is among its strings"),
        ("main/utmps", "the APKBUILD links libutmps with pkg-config --static; "
                       "the utmps socket paths are among its strings"),
        ("main/skalibs", "libutmps calls it for every request and links with -lskarnet"),
    ),
}
RECORDED, INFERRED = "recorded", "inferred"

APK_URL_RE = re.compile(r"https://\S+/v[0-9.]+/(main|community)/([a-z0-9_]+)/([^/\s]+\.apk)")
# An architecture whose packages are kept under a prefixed name.
PREFIXED = {"x86_64": "x86_64-"}


class Problem(Exception):
    pass


def safe(name: str) -> str:
    if not isinstance(name, str) or not NAME_RE.fullmatch(name):
        raise Problem(f"unsafe file name {name!r}")
    return name


def digest(kind: str, data: bytes) -> str:
    return hashlib.new(kind, data).hexdigest()


def read_pins(text: str) -> list[tuple[str, str]]:
    """The (url, sha256) of every package that `text` pins."""
    shas = dict(PIN_SHA_RE.findall(text))
    pins = []
    for stem, url in PIN_URL_RE.findall(text):
        if stem not in shas:
            raise Problem(f"{stem}_URL has no {stem}_SHA256")
        pins.append((url, shas[stem]))
    if not pins:
        raise Problem("the pin list names no package")
    return pins


def project_pins() -> list[tuple[str, str]]:
    return sorted({pin for name in PIN_FILES for pin in read_pins((ROOT / name).read_text())})


def package_file(url: str) -> tuple[str, str]:
    """(repository, file name in a directory or release) of a package URL."""
    match = APK_URL_RE.fullmatch(url) if isinstance(url, str) else None
    if not match:
        raise Problem(f"not an Alpine package URL: {url!r}")
    return match.group(1), safe(PREFIXED.get(match.group(2), "") + match.group(3))


# ---- APKBUILD, read as text --------------------------------------------

ASSIGN_RE = re.compile(r"([A-Za-z_]\w*)=")
SEGMENT_RE = re.compile(r'"((?:[^"\\]|\\.)*)"|\'([^\']*)\'|(\$\{[^\s{}]*\}|[^\s"\';&|()<>`#]+)', re.S)
EXPAND_RE = re.compile(r"\\(.)|\$(\w+)|\$\{(\w+)(?:(%%?|##?)([^{}$\"'\\]*))?\}|([$`])", re.S)
DEFAULT_RE = re.compile(r"\$\{(\w+):?=")  # ${v:=value} sets v
FUNCTION_RE = re.compile(r"[\w-]+\(\)\s*\{")


def trimmed(value: str, operator: str, pattern: str) -> str:
    """${value%pattern} and its three relatives."""
    cuts = range(len(value) + 1)
    if operator in ("%", "##"):  # the shortest suffix, the longest prefix
        cuts = reversed(cuts)
    for cut in cuts:
        head, tail = value[:cut], value[cut:]
        if fnmatch.fnmatchcase(tail if "%" in operator else head, pattern):
            return head if "%" in operator else tail
    return value


def expand(text: str, variables: dict) -> str | None:
    """`text` with its variables replaced, None if one is not known."""
    known = True

    def value(match: re.Match) -> str:
        nonlocal known
        escaped, plain, braced, operator, pattern, other = match.groups()
        if escaped is not None:
            return "" if escaped == "\n" else escaped if escaped in '$`"\\' else "\\" + escaped
        found = None if other else variables.get(plain or braced)
        if found is None:
            known = False
            return ""
        return trimmed(found, operator, pattern) if operator else found

    result = EXPAND_RE.sub(value, text)
    return result if known else None


def word(text: str, at: int, variables: dict) -> tuple[str | None, int]:
    """The shell word at `at`: its value, None if not known, and its end."""
    parts: list[str | None] = []
    while match := SEGMENT_RE.match(text, at):
        double, single, bare = match.groups()
        parts.append(single if single is not None
                     else expand(double if double is not None else bare, variables))
        at = match.end()
    return (None if None in parts else "".join(parts)), at


def skip_to(lines: list[str], index: int, end: str) -> int:
    for number in range(index, len(lines)):
        if re.match(end, lines[number]):
            return number + 1
    raise Problem(f"APKBUILD line {index + 1}: no {end!r} closes this block")


def case_value(block: list[str], variables: dict) -> tuple[str, str] | None:
    """The one assignment of the arm that a simple `case` selects."""
    head = re.fullmatch(r"case\s+(\S+)\s+in\s*", block[0])
    subject = word(head.group(1), 0, variables)[0] if head else None
    if subject is None:
        return None
    for line in block[1:-1]:
        arm = re.fullmatch(r"\s*([^\s()\"'$]+)\)\s*([A-Za-z_]\w*)=(\S*?)\s*;;\s*", line)
        if not arm:
            return None
        if any(fnmatch.fnmatchcase(subject, p) for p in arm.group(1).split("|")):
            value, end = word(arm.group(3), 0, variables)
            return (arm.group(2), value) if end == len(arm.group(3)) else None
    return None


def apkbuild_variables(text: str) -> dict:
    """The top-level variables of an APKBUILD; None marks one not known.

    A variable that some branch may set is not known. A line of another form
    is refused, because it could change any of them.
    """
    variables: dict[str, str | None] = {}
    lines = text.splitlines()
    index = 0
    while index < len(lines):
        line = lines[index]
        start = index
        assign = ASSIGN_RE.match(line)
        if not line.strip() or line.lstrip().startswith("#"):
            index += 1
        elif assign:
            rest = "\n".join(lines[index:])
            value, end = word(rest, assign.end(), variables)
            if not re.match(r"[ \t]*(?:[ \t]#[^\n]*)?(?:\n|$)", rest[end:]):
                raise Problem(f"APKBUILD line {start + 1}: cannot read {line.strip()!r}")
            variables[assign.group(1)] = value
            index += rest[:end].count("\n") + 1
        elif FUNCTION_RE.match(line):
            index = index + 1 if line.rstrip().endswith("}") else skip_to(lines, index, r"\}")
        elif match := re.match(r"(if|for|while|case)\s|\[ |: |\$\w+ && ", line):
            closer = {"if": r"fi\b", "for": r"done\b", "while": r"done\b",
                      "case": r"esac\b"}.get(match.group(1))
            index = skip_to(lines, index, closer) if closer else index + 1
            block = lines[start:index]
            chosen = case_value(block, variables) if match.group(1) == "case" else None
            body = "\n".join(block)
            for name in ASSIGN_RE.findall(body) + DEFAULT_RE.findall(body):
                variables[name] = None
            if chosen:
                variables[chosen[0]] = chosen[1]
        else:
            raise Problem(f"APKBUILD line {start + 1}: cannot read {line.strip()!r}")
    return variables


def apkbuild(data: bytes, beside=()) -> tuple[str, list[tuple[str, str | None, str]]]:
    """(version, sources) of an APKBUILD; `beside` names the files of its directory.

    A source is (file name, URL or None for a file of the aports directory,
    sha512). `source` and `sha512sums` must name the same files.
    """
    try:
        variables = apkbuild_variables(data.decode())
    except UnicodeDecodeError as error:
        raise Problem("the APKBUILD is not UTF-8") from error
    for name in ("pkgver", "pkgrel", "sha512sums"):
        if variables.get(name) is None:
            raise Problem(f"cannot read {name} in the APKBUILD")
    sums: dict[str, str] = {}
    for line in variables["sha512sums"].splitlines():
        if not line.strip():
            continue
        match = re.fullmatch(r"\s*([0-9a-f]{128})\s+(\S+)\s*", line)
        if not match or match.group(2) in sums:
            raise Problem(f"cannot read the sha512sums line {line!r}")
        sums[safe(match.group(2))] = match.group(1)
    version = f"{variables['pkgver']}-r{variables['pkgrel']}"
    if "source" not in variables:
        raise Problem("the APKBUILD has no source")
    if variables["source"] is None:
        return version, [(name, None if name in beside else f"{MIRROR}/{name}", sha512)
                         for name, sha512 in sums.items()]
    sources: list[tuple[str, str | None, str]] = []
    for item in variables["source"].split():
        name, url = item, None
        if "://" in item:
            name, separator, url = item.partition("::")
            if not separator:
                name, url = item.rsplit("/", 1)[1], item
            if not re.match(r"https?://", url):
                raise Problem(f"cannot fetch the source {item!r}")
        if name not in sums:
            raise Problem(f"source {name!r} has no sha512sums line")
        sources.append((name, url, sums.pop(name)))
    if sums:
        raise Problem(f"sha512sums names {sorted(sums)}, which source does not")
    return version, sources


# ---- The files of a directory ------------------------------------------

def pkginfo(data: bytes) -> dict[str, str]:
    """The fields of an .apk's .PKGINFO that the manifest needs."""
    try:
        # An .apk is several gzip streams; the mode "r|gz" reads only one.
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as archive:
            text = next((archive.extractfile(member).read(1 << 20).decode()
                         for member in archive
                         if member.isreg() and member.name == ".PKGINFO"), None)
    except (tarfile.TarError, OSError, EOFError, UnicodeDecodeError) as error:
        raise Problem(f"cannot read the package: {error}") from error
    if text is None:
        raise Problem("the package has no .PKGINFO")
    fields: dict[str, list[str]] = {}
    for line in text.splitlines():
        name, separator, value = line.partition(" = ")
        if separator and not line.startswith("#"):
            fields.setdefault(name, []).append(value)
    result = {}
    for name, form in (("pkgname", NAME_RE), ("pkgver", NAME_RE), ("origin", NAME_RE),
                       ("license", re.compile(r"[ -~]+")),
                       ("commit", re.compile(r"[0-9a-f]{40}"))):
        values = fields.get(name, [])
        if len(values) != 1 or not form.fullmatch(values[0]):
            raise Problem(f".PKGINFO has no usable {name}: {values}")
        result[name] = values[0]
    return result


def pack(files: dict[str, tuple[str, bytes]]) -> bytes:
    """A tar of path -> (mode, bytes) that depends on nothing else."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        for path, (mode, data) in sorted(files.items()):
            for part in path.split("/"):
                safe(part)
            member = tarfile.TarInfo(path)
            member.size, member.mode = len(data), int(mode, 8)
            archive.addfile(member, io.BytesIO(data))
    return out.getvalue()


def unpack(data: bytes) -> dict[str, tuple[str, bytes]]:
    """The inverse of pack, in memory. Any other tar is refused."""
    files = {}
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:") as archive:
            for member in archive:
                if not member.isreg():
                    raise Problem(f"{member.name!r} is not a regular file")
                files[member.name] = (f"{member.mode:04o}", archive.extractfile(member).read())
    except (tarfile.TarError, OSError) as error:
        raise Problem(f"cannot read the aports archive: {error}") from error
    if pack(files) != data:
        raise Problem("the aports archive is not in the form this script writes")
    return files


def read_file(directory: Path, name: str) -> bytes:
    path = directory / safe(name)
    if path.is_symlink() or not path.is_file():
        raise Problem(f"{name} is missing")
    return path.read_bytes()


def entry(file: str, data: bytes, **more) -> dict:
    return {"file": file, "size": len(data), "sha256": digest("sha256", data), **more}


def about(what: str, function, *arguments):
    try:
        return function(*arguments)
    except Problem as error:
        raise Problem(f"{what}: {error}") from error


def describe_package(directory: Path, url: str, linked: dict) -> dict:
    repository, name = package_file(url)
    data = read_file(directory, name)
    info = about(name, pkginfo, data)
    if package_file(url.rsplit("/", 1)[0] + f"/{info['pkgname']}-{info['pkgver']}.apk")[1] != name:
        raise Problem(f"{name} holds {info['pkgname']} {info['pkgver']}")
    return entry(name, data, url=url, name=info["pkgname"], version=info["pkgver"],
                 license=info["license"], origin=info["origin"],
                 aports_commit=info["commit"],
                 aports_directory=f"{repository}/{info['origin']}",
                 linked=[{"aports_directory": place, "reason": reason, "revision": INFERRED}
                         for place, reason in sorted(linked.get(info["pkgname"], ()))])


def wanted_sources(package: dict) -> list[tuple[str, str, str]]:
    """The (aports directory, commit, recorded or inferred) a package needs."""
    commit = package["aports_commit"]
    return [(package["aports_directory"], commit, RECORDED)] + [
        (item["aports_directory"], commit, INFERRED) for item in package["linked"]]


def aports_name(want: tuple[str, str, str]) -> str:
    place, commit, revision = want
    return safe(f"aports-{place.rsplit('/', 1)[1]}-{commit[:12]}"
                f"{'-linked' if revision == INFERRED else ''}.tar")


def aports_sources(data: bytes) -> tuple[str, dict, list]:
    """(version, files, upstream sources) of an aports archive."""
    files = unpack(data)
    if "APKBUILD" not in files:
        raise Problem("no APKBUILD")
    version, sources = apkbuild(files["APKBUILD"][1], files)
    upstream = []
    for name, url, sha512 in sources:
        if url:
            upstream.append((name, url, sha512))
        elif name not in files:
            raise Problem(f"{name} is missing")
        elif digest("sha512", files[name][1]) != sha512:
            raise Problem(f"{name} does not have the sha512 of the APKBUILD")
    return version, files, upstream


def describe_source(directory: Path, want: tuple[str, str, str]) -> dict:
    archive = aports_name(want)
    data = read_file(directory, archive)
    version, files, upstream = about(archive, aports_sources, data)
    described = []
    for name, url, sha512 in sorted(upstream):
        body = read_file(directory, name)
        if digest("sha512", body) != sha512:
            raise Problem(f"{name} does not have the sha512 of the APKBUILD")
        described.append(entry(name, body, url=url, sha512=sha512))
    place, commit, revision = want
    return {"aports_directory": place, "aports_commit": commit, "revision": revision,
            "version": version,
            "aports": entry(archive, data, contents=[
                {"path": path, "mode": mode, "sha256": digest("sha256", body)}
                for path, (mode, body) in sorted(files.items())]),
            "upstream": described}


def same_version(package: dict, version: str) -> None:
    if version != package["version"]:
        raise Problem(f"the APKBUILD is of {version}, the package of {package['version']}")


def describe(directory: Path, urls: list[str], linked: dict) -> dict:
    """The manifest of the packages at `urls`, from the files alone."""
    packages = [describe_package(directory, url, linked) for url in sorted(set(urls))]
    wants = sorted({want for package in packages for want in wanted_sources(package)})
    sources = {want: describe_source(directory, want) for want in wants}
    for package in packages:
        about(package["file"], same_version, package,
              sources[wanted_sources(package)[0]]["version"])
    return {"format": 1, "aports": APORTS, "packages": packages,
            "sources": [sources[want] for want in wants]}


def as_text(manifest: dict) -> bytes:
    return (json.dumps(manifest, indent=1, sort_keys=True) + "\n").encode()


def listed(manifest: dict) -> dict[str, dict]:
    """Every file that a manifest names, with its entry."""
    files: dict[str, dict] = {}
    for item in (list(manifest["packages"]) + [s["aports"] for s in manifest["sources"]]
                 + [u for s in manifest["sources"] for u in s["upstream"]]):
        known = files.setdefault(safe(item["file"]), item)
        if (known["sha256"], known["size"]) != (item["sha256"], item["size"]):
            raise Problem(f"{item['file']} has two entries that differ")
    return files


def unnamed_sources(manifest: dict, linked: dict) -> list[str]:
    """The packages of a manifest that lack a linked library or a source."""
    found = []
    have = {(source["aports_directory"], source["aports_commit"], source["revision"])
            for source in manifest["sources"]}
    for package in manifest["packages"]:
        named = {item["aports_directory"] for item in package["linked"]}
        found += [f"package {package['file']} does not name the linked {place}"
                  for place, _ in linked.get(package["name"], ()) if place not in named]
        found += [f"package {package['file']} has no {want[2]} source {want[0]} "
                  "in the manifest" for want in wanted_sources(package) if want not in have]
    return found


def unlisted_pins(manifest: dict, pins: list[tuple[str, str]]) -> list[str]:
    """The pinned packages without a row of that name and sha256."""
    held = {(package["file"], package["sha256"]) for package in manifest["packages"]}
    return [f"pinned package {name} ({sha}) is not in the manifest" for name, sha in
            sorted({(package_file(url)[1], sha) for url, sha in pins} - held)]


def check(directory: Path, pins: list[tuple[str, str]] | None,
          linked: dict = LINKED) -> tuple[dict, list[str]]:
    """(manifest, problems) of a collected directory. Uses no network.

    Without pins the manifest itself says which libraries are linked, since
    the table is about the current pins.
    """
    try:
        text = read_file(directory, MANIFEST)
        manifest = json.loads(text)
        files = listed(manifest)
        if pins is None:
            linked = {p["name"]: [(item["aports_directory"], item["reason"])
                                  for item in p["linked"]] for p in manifest["packages"]}
        found = unnamed_sources(manifest, linked)
        for name, item in sorted(files.items()):
            path = directory / name
            if path.is_symlink() or not path.is_file():
                found.append(f"{name} is missing")
            elif digest("sha256", path.read_bytes()) != item["sha256"]:
                found.append(f"{name} does not have the sha256 of the manifest")
        for path in sorted(directory.iterdir()):
            if path.name != MANIFEST and path.name not in files:
                found.append(f"{path.name} is not in the manifest")
        if pins is not None:
            held = {(p["file"], p["sha256"]) for p in manifest["packages"]}
            wanted = {(package_file(url)[1], sha) for url, sha in pins}
            found += unlisted_pins(manifest, pins)
            found += [f"package {name} ({sha}) is not pinned"
                      for name, sha in sorted(held - wanted)]
        if not found and as_text(describe(
                directory, [p["url"] for p in manifest["packages"]], linked)) != text:
            found.append("the manifest is not the one that the files give")
        return manifest, found
    except Problem as error:
        return {}, [str(error)]
    except (ValueError, KeyError, TypeError, AttributeError) as error:
        return {}, [f"cannot read {MANIFEST}: {type(error).__name__} {error}"]


# ---- Collecting --------------------------------------------------------

def download(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": CLIENT})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            data = response.read(LIMIT + 1)
    except (OSError, http.client.HTTPException) as error:
        raise Problem(f"cannot fetch {url}: {error}") from error
    if len(data) > LIMIT:
        raise Problem(f"{url} is larger than {LIMIT} bytes")
    return data


def git_aports(commit: str, places: list[str]) -> dict[str, dict[str, tuple[str, bytes]]]:
    """For each aports directory, path -> (mode, bytes) at `commit`.

    A partial fetch transfers the commit, its trees on the way and these
    files, not the whole tree. git names each object by its hash.
    """
    with tempfile.TemporaryDirectory() as tmp:
        # No user or system configuration: no name, credential or hook.
        env = {"PATH": os.environ["PATH"], "HOME": tmp, "LC_ALL": "C",
               "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0"}

        def git(*arguments: str, data: bytes = b"") -> bytes:
            try:
                run = subprocess.run(["git", "-C", tmp, *arguments], input=data, env=env,
                                     capture_output=True, timeout=300)
            except subprocess.TimeoutExpired as error:
                raise Problem(f"git {arguments[0]} took over {error.timeout} s") from error
            if run.returncode:
                raise Problem(f"git {arguments[0]}: {run.stderr.decode(errors='replace')}")
            return run.stdout

        git("init", "--quiet", "--bare")
        for name, value in (("remote.aports.url", APORTS), ("http.userAgent", CLIENT),
                            ("remote.aports.promisor", "true"),
                            ("remote.aports.partialclonefilter", "tree:0")):
            git("config", name, value)
        git("fetch", "--quiet", "--depth=1", "--filter=tree:0", "aports", commit)
        blobs = []
        for place in places:
            for row in git("ls-tree", "-r", "-z", f"{commit}:{place}").split(b"\0")[:-1]:
                head, path = row.decode().split("\t", 1)
                mode, kind, name = head.split()
                if kind != "blob" or mode not in ("100644", "100755"):
                    raise Problem(f"{place}/{path} is not a regular file")
                blobs.append((place, path, "0" + mode[-3:], name))
        names = sorted({name for _, _, _, name in blobs})
        # One request for all of them; cat-file would ask for each.
        git("fetch", "--quiet", "--filter=blob:none", "--no-write-fetch-head",
            "--stdin", "aports", data="\n".join(names).encode() + b"\n")
        env["GIT_NO_LAZY_FETCH"] = "1"
        found: dict[str, dict[str, tuple[str, bytes]]] = {place: {} for place in places}
        for place, path, mode, name in blobs:
            found[place][path] = (mode, git("cat-file", "blob", name))
        return found


def keep(directory: Path, name: str, data: bytes) -> None:
    part = directory / f"{name}.part"
    part.write_bytes(data)
    part.replace(directory / name)


def fetch_checked(directory: Path, name: str, url: str, kind: str, pin: str, fetch) -> None:
    """Put `url` in `directory`, unless the right bytes are there."""
    path = directory / safe(name)
    if path.is_file() and not path.is_symlink() and digest(kind, path.read_bytes()) == pin:
        return
    try:
        data = fetch(url)
    except Problem:
        if kind != "sha512" or url.startswith(MIRROR):
            raise
        data = fetch(f"{MIRROR}/{name}")
    if digest(kind, data) != pin:
        raise Problem(f"{url} does not have the {kind} {pin}")
    keep(directory, name, data)


def collect(directory: Path, pins: list[tuple[str, str]], fetch=download,
            read_aports=git_aports, linked: dict = LINKED) -> dict:
    directory.mkdir(parents=True, exist_ok=True)
    (directory / MANIFEST).unlink(missing_ok=True)
    wants: dict[str, set] = {}
    for url, sha in sorted(pins):
        fetch_checked(directory, package_file(url)[1], url, "sha256", sha, fetch)
        for want in wanted_sources(describe_package(directory, url, linked)):
            wants.setdefault(want[1], set()).add(want)
    for commit, group in sorted(wants.items()):
        places = read_aports(commit, sorted({place for place, _, _ in group}))
        for want in sorted(group):
            data = pack(places[want[0]])
            for source, url, sha512 in about(aports_name(want), aports_sources, data)[2]:
                fetch_checked(directory, source, url, "sha512", sha512, fetch)
            keep(directory, aports_name(want), data)
    keep(directory, MANIFEST,
         as_text(describe(directory, [url for url, _ in pins], linked)))
    manifest, found = check(directory, pins, linked)
    if found:
        raise Problem("; ".join(found))
    return manifest


def allowed_output(directory: Path) -> bool:
    path = directory.resolve()
    return not path.is_relative_to(ROOT) or (
        path != ROOT / "_build" and path.is_relative_to(ROOT / "_build"))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("action", choices=("collect", "check"))
    parser.add_argument("directory", type=Path)
    parser.add_argument("--pins", type=Path,
                        help="the one file that pins the packages, not " + " and ".join(PIN_FILES))
    parser.add_argument("--manifest-only", action="store_true",
                        help="check: do not compare the packages with the pins")
    args = parser.parse_args()
    try:
        if args.manifest_only and args.action == "check":
            pins = None
        else:
            pins = read_pins(args.pins.read_text()) if args.pins else project_pins()
        if args.action == "collect":
            if not allowed_output(args.directory):
                raise Problem("DIR must be outside the repository or under _build")
            manifest, found = collect(args.directory, pins), []
        else:
            manifest, found = check(args.directory, pins)
    except Problem as error:
        manifest, found = {}, [str(error)]
    for item in found:
        print(f"FAIL fixture-sources: {item}", file=sys.stderr)
    if found:
        return 1
    files = listed(manifest)
    report_pass("fixture-sources",
                f"{len(manifest['packages'])} package(s), each with its source; "
                f"{len(files)} files of {sum(f['size'] for f in files.values())} bytes "
                "match the manifest" + (" and the pins" if pins else ""),
                packages=len(manifest["packages"]), sources=len(manifest["sources"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
