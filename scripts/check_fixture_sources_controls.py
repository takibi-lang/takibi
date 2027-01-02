#!/usr/bin/env python3
"""Controls for scripts/fixture_sources.py (GitHub issue #1533).

Two small packages of one origin are built in memory and collected through
stand-ins for the download and for git, so nothing here uses a network. Each
refusal case changes one thing in a collected directory, or in what upstream
serves, and names a part of the message it must get.
"""
import gzip
import hashlib
import io
import json
import shutil
import tarfile
import tempfile
from pathlib import Path

import fixture_sources as sources
from control_patch import replace_once
from pass_line import CaseCount, report_pass

CASES = CaseCount()
COMMIT = "0123456789abcdef0123456789abcdef01234567"
BASE = "https://example.invalid/alpine/v3.24/main/aarch64/"
UPSTREAM = b"upstream archive"
PATCH = b"a patch\n"
LIBRARY = b"library archive"
ARCHIVE_URL = "https://example.invalid/v1.2/tool-1.2.3.tar.gz"
LINKED = {"tool": (("main/lib", "a reason"),)}


def sha512(data: bytes) -> str:
    return hashlib.sha512(data).hexdigest()


def apkbuild_text(archive: bytes = UPSTREAM, version: str = "1.2.3") -> str:
    """The forms met in the real files: a case, a ${v%.*}, a list variable,
    a branch on an unset variable, a function and a heredoc."""
    return f'''# Maintainer: nobody
pkgname=tool
pkgver={version}
pkgrel=4
options="suid" # a comment
[ -z "$BOOTSTRAP" ] && makedepends="$makedepends other"
if [ -z "$BOOTSTRAP" ]; then
	subpackages="$pkgname-doc"
fi
: "${{LANG_CXX:=true}}"
$_libtool && subpackages="$subpackages tool-libs"
case $pkgver in
	*.*.*) _v=${{pkgver%.*}};;
	*.*) _v=$pkgver;;
esac
_files="fix.patch
	tool.confd"
source="https://example.invalid/v$_v/tool-$pkgver.tar.gz
	$_files
	"
builddir="$srcdir/tool-$pkgver"

build() {{
	source="not this one"
	touch /nonexistent/never-run
}}

sha512sums="
{sha512(archive)}  tool-{version}.tar.gz
{sha512(PATCH)}  fix.patch
{sha512(b"")}  tool.confd
"
'''


def library_text() -> str:
    return ('pkgname=lib\npkgver=2.0\npkgrel=0\n'
            'source="https://example.invalid/lib-$pkgver.tar.gz"\n'
            f'sha512sums="\n{sha512(LIBRARY)}  lib-2.0.tar.gz\n"\n')


def segment(name: str, data: bytes, end: bool) -> bytes:
    """One gzip stream of an .apk; only the last has the tar end blocks."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        member = tarfile.TarInfo(name)
        member.size = len(data)
        archive.addfile(member, io.BytesIO(data))
    size = 512 + (len(data) + 511) // 512 * 512
    return gzip.compress(out.getvalue() if end else out.getvalue()[:size], mtime=0)


def apk(name: str, version: str = "1.2.3-r4", drop: str = "", arch: str = "") -> bytes:
    info = "".join(line + "\n" for line in (
        "# a comment", f"pkgname = {name}", f"pkgver = {version}", "origin = tool",
        f"commit = {COMMIT}", "license = GPL-2.0-only AND MIT") if not drop or drop not in line)
    return (segment(".SIGN.RSA.key", b"signature", False)
            + segment(".PKGINFO", info.encode(), False)
            + segment("bin/tool", (name + arch).encode(), True))


class World:
    """What the servers hold, and how often they were asked."""

    def __init__(self) -> None:
        self.web = {BASE + f"{name}-1.2.3-r4.apk": apk(name) for name in ("tool", "tool-extra")}
        self.pins = [(url, hashlib.sha256(data).hexdigest()) for url, data in self.web.items()]
        self.web[ARCHIVE_URL] = UPSTREAM
        self.web["https://example.invalid/lib-2.0.tar.gz"] = LIBRARY
        self.library = {"APKBUILD": ("0644", library_text().encode())}
        self.aports = {"APKBUILD": ("0644", apkbuild_text().encode()),
                       "fix.patch": ("0644", PATCH), "tool.confd": ("0644", b""),
                       "tool.post-install": ("0755", b"#!/bin/sh\n")}
        self.asked: list[str] = []

    def fetch(self, url: str) -> bytes:
        self.asked.append(url)
        if url not in self.web:
            raise sources.Problem(f"cannot fetch {url}")
        return self.web[url]

    def read_aports(self, commit: str, places: list) -> dict:
        if (commit, places) != (COMMIT, ["main/lib", "main/tool"]):
            raise sources.Problem(f"no {places} at {commit}")
        return {"main/lib": dict(self.library), "main/tool": dict(self.aports)}

    def collect(self, directory: Path) -> bytes:
        sources.collect(directory, self.pins, self.fetch, self.read_aports, LINKED)
        return (directory / sources.MANIFEST).read_bytes()


def fail(name: str, detail: str) -> None:
    raise SystemExit(f"FAIL fixture-sources-controls {name}: {detail}")


def expect(name: str, wanted: bool, detail: str) -> None:
    CASES.note()
    if not wanted:
        fail(name, detail)


def refused(name: str, message: str, function, *arguments) -> None:
    CASES.note()
    try:
        result = function(*arguments)
    except sources.Problem as error:
        if message not in str(error):
            fail(name, f"expected {message!r}, got {error}")
        return
    fail(name, f"not refused: {result!r}")


def edit(directory: Path, change) -> None:
    path = directory / sources.MANIFEST
    manifest = json.loads(path.read_bytes())
    change(manifest)
    path.write_bytes(sources.as_text(manifest))


def drop_source(directory: Path) -> None:
    """A manifest and directory that agree, but hold no source."""
    edit(directory, lambda manifest: manifest["sources"].clear())
    for path in directory.iterdir():
        if not path.name.endswith((".apk", ".json")):
            path.unlink()


def swap_source(directory: Path) -> None:
    """Another archive under the right name, with the manifest made to agree."""
    data = b"another archive!"
    (directory / "tool-1.2.3.tar.gz").write_bytes(data)
    edit(directory, lambda manifest: manifest["sources"][1]["upstream"][0].update(
        sha256=hashlib.sha256(data).hexdigest(), sha512=sha512(data)))


def drop_patch(directory: Path) -> None:
    """An aports archive without a patch, with the manifest made to agree."""
    path = directory / "aports-tool-0123456789ab.tar"
    files = sources.unpack(path.read_bytes())
    del files["fix.patch"]
    data = sources.pack(files)
    path.write_bytes(data)
    edit(directory, lambda manifest: manifest["sources"][1]["aports"].update(
        sha256=hashlib.sha256(data).hexdigest(), size=len(data)))


def drop_library(directory: Path, name_too: bool) -> None:
    """A directory and manifest that agree, without the linked library."""
    def change(manifest: dict) -> None:
        manifest["sources"].pop(0)
        if name_too:
            manifest["packages"][0]["linked"].clear()
    edit(directory, change)
    (directory / "aports-lib-0123456789ab-linked.tar").unlink()
    (directory / "lib-2.0.tar.gz").unlink()


def link_package(directory: Path) -> None:
    path = directory / "tool-1.2.3-r4.apk"
    path.rename(directory.parent / "elsewhere.apk")
    path.symlink_to(directory.parent / "elsewhere.apk")


CHECK_CASES = (
    ("missing package", "tool-1.2.3-r4.apk is missing",
     lambda d: (d / "tool-1.2.3-r4.apk").unlink()),
    ("missing upstream archive", "tool-1.2.3.tar.gz is missing",
     lambda d: (d / "tool-1.2.3.tar.gz").unlink()),
    ("missing aports archive", "aports-tool-0123456789ab.tar is missing",
     lambda d: (d / "aports-tool-0123456789ab.tar").unlink()),
    ("missing manifest", "manifest.json is missing",
     lambda d: (d / sources.MANIFEST).unlink()),
    ("changed package", "tool-1.2.3-r4.apk does not have the sha256",
     lambda d: (d / "tool-1.2.3-r4.apk").write_bytes(apk("other"))),
    ("changed upstream archive", "tool-1.2.3.tar.gz does not have the sha256",
     lambda d: (d / "tool-1.2.3.tar.gz").write_bytes(b"upstream Archive")),
    ("wrong hash in the manifest", "tool-1.2.3-r4.apk does not have the sha256",
     lambda d: edit(d, lambda m: m["packages"][0].update(sha256="0" * 64))),
    ("package without its source", "tool-1.2.3-r4.apk has no recorded source main/tool", drop_source),
    ("wrong source, manifest agrees", "does not have the sha512 of the APKBUILD", swap_source),
    ("patch left out, manifest agrees", "fix.patch is missing", drop_patch),
    ("linked library without its source", "has no inferred source main/lib",
     lambda d: drop_library(d, False)),
    ("linked library not named", "does not name the linked main/lib",
     lambda d: drop_library(d, True)),
    ("linked archive missing", "lib-2.0.tar.gz is missing",
     lambda d: (d / "lib-2.0.tar.gz").unlink()),
    ("inferred revision called recorded", "has no inferred source main/lib",
     lambda d: edit(d, lambda m: m["sources"][0].update(revision="recorded"))),
    ("inferred library called recorded", "not the one that the files give",
     lambda d: edit(d, lambda m: m["packages"][0]["linked"][0].update(revision="recorded"))),
    ("a symbolic link", "tool-1.2.3-r4.apk is missing", link_package),
    ("extra file", "notes.txt is not in the manifest",
     lambda d: (d / "notes.txt").write_bytes(b"x")),
    ("changed license", "not the one that the files give",
     lambda d: edit(d, lambda m: m["packages"][0].update(license="MIT"))),
    ("path in a file name", "unsafe file name",
     lambda d: edit(d, lambda m: m["packages"][0].update(file="../tool.apk"))),
    ("manifest is not JSON", "cannot read manifest.json",
     lambda d: (d / sources.MANIFEST).write_bytes(b"{")),
    ("package left out", "pinned package tool-extra-1.2.3-r4.apk",
     lambda d: (edit(d, lambda m: m["packages"].pop(1)),
                (d / "tool-extra-1.2.3-r4.apk").unlink())),
)

APKBUILD_CASES = (
    ("a command", "cannot read '. ./common'", "builddir=", ". ./common\nbuilddir="),
    ("eval", "cannot read 'eval", "builddir=", "eval x=1\nbuilddir="),
    ("a second command on the line", "cannot read", "pkgrel=4", "pkgrel=4; pkgver=9"),
    ("a default sets the version", "cannot read pkgver", "LANG_CXX:=true", "pkgver:=true"),
    ("no source", "has no source", "source=\"https", "sources=\"https"),
    ("a branch sets the version", "cannot read pkgver", "\tsubpackages=", "\tpkgver="),
    ("source without a hash", "has no sha512sums line", "$_files", "$_files more.patch"),
    ("hash without a source", "which source does not", "\n\ttool.confd\"", "\""),
    ("another protocol", "cannot fetch the source", "https://example", "git://example"),
    ("a path in a source name", "unsafe file name", "  fix.patch", "  ../fix.patch"),
    ("short hash", "cannot read the sha512sums line", sha512(PATCH), "0" * 64),
    ("unclosed function", "closes this block", "\n}\n", "\n"),
)

MIRRORED = [("tool-1.2.3.tar.gz", f"{sources.MIRROR}/tool-1.2.3.tar.gz"),
            ("fix.patch", None), ("tool.confd", None)]
UNREAD_SOURCES = (
    ("command substitution", "$_files", "$(cat list)"),
    ("unknown variable", "$_files", "$_other"),
    ("replacement", "/v$_v/", "/${pkgver//./_}/"),
    ("a loop adds a source", "builddir=",
     "while [ $_i -le 3 ]; do\n\tsource=\"$source x.patch\"\ndone\nbuilddir="),
)

UPSTREAM_CASES = (
    ("wrong package bytes", "does not have the sha256",
     lambda w: w.web.update({w.pins[0][0]: apk("tool", "1.2.3-r5")})),
    ("package removed upstream", "cannot fetch", lambda w: w.web.pop(w.pins[0][0])),
    ("wrong upstream bytes", "does not have the sha512",
     lambda w: w.web.update({ARCHIVE_URL: b"other"})),
    ("linked archive removed upstream", "cannot fetch",
     lambda w: w.web.pop("https://example.invalid/lib-2.0.tar.gz")),
    ("wrong bytes on the mirror", "does not have the sha512",
     lambda w: w.web.update({f"{sources.MIRROR}/tool-1.2.3.tar.gz":
                             w.web.pop(ARCHIVE_URL) + b"other"})),
    ("changed patch", "fix.patch does not have the sha512",
     lambda w: w.aports.update({"fix.patch": ("0644", b"other")})),
    ("APKBUILD of another version", "the APKBUILD is of 1.2.4-r4",
     lambda w: (w.aports.update({"APKBUILD": ("0644", apkbuild_text(version="1.2.4").encode())}),
                w.web.update({"https://example.invalid/v1.2/tool-1.2.4.tar.gz": UPSTREAM}))),
)


def both_architectures(root: Path) -> None:
    """Two packages that Alpine names alike are two files of one directory."""
    name = "tool-1.2.3-r4.apk"
    url = BASE.replace("/aarch64/", "/x86_64/") + name
    world = World()
    narrow = list(world.pins)
    data = apk("tool", arch="x86_64")
    world.web[url] = data
    world.pins.append((url, hashlib.sha256(data).hexdigest()))
    manifest = json.loads(world.collect(root / "both"))
    found = sources.check(root / "both", world.pins, LINKED)[1]
    expect("both architectures", not found, f"refused: {found}")
    expect("prefixed x86_64 file",
           (root / "both" / f"x86_64-{name}").read_bytes() == data
           and (root / "both" / name).read_bytes() == world.web[BASE + name],
           f"{sorted((root / 'both').iterdir())}")
    expect("prefixed x86_64 row",
           [(p["file"], p["url"]) for p in manifest["packages"] if p["url"] == url]
           == [(f"x86_64-{name}", url)], f"got {manifest['packages']}")
    found = sources.unlisted_pins(
        {"packages": [p for p in manifest["packages"] if p["url"] != url]}, world.pins)
    expect("x86_64 pin not held by its aarch64 namesake",
           len(found) == 1 and f"x86_64-{name}" in found[0], f"got {found}")
    expect("aarch64 names unchanged",
           not sources.unlisted_pins(manifest, narrow)
           and sources.package_file(BASE + name) == ("main", name), "an aarch64 name changed")


def main() -> int:
    with tempfile.TemporaryDirectory() as raw:
        root = Path(raw)
        world = World()
        good = root / "good"
        manifest = world.collect(good)
        found = sources.check(good, world.pins, LINKED)[1]
        expect("collected directory", not found, f"refused: {found}")
        expect("contents", sorted(p.name for p in good.iterdir()) == [
            "aports-lib-0123456789ab-linked.tar", "aports-tool-0123456789ab.tar",
            "lib-2.0.tar.gz", "manifest.json", "tool-1.2.3-r4.apk",
            "tool-1.2.3.tar.gz", "tool-extra-1.2.3-r4.apk"], f"{sorted(good.iterdir())}")
        expect("one fetch for each file", len(world.asked) == 4, f"asked {world.asked}")

        again = World()
        again.pins.reverse()
        again.aports = dict(reversed(again.aports.items()))
        expect("same input, same manifest", again.collect(root / "again") == manifest,
               "another order of the input changed the manifest")
        world.asked.clear()
        expect("second run", world.collect(good) == manifest and not world.asked,
               f"changed the manifest or asked for {world.asked}")

        for name, message, change in CHECK_CASES:
            copy = root / "case" / "files"
            shutil.copytree(good, copy)
            change(copy)
            found = sources.check(copy, world.pins, LINKED)[1]
            expect(name, any(message in item for item in found),
                   f"expected {message!r}, got {found}")
            shutil.rmtree(copy.parent)

        world = World()
        world.web[f"{sources.MIRROR}/tool-1.2.3.tar.gz"] = world.web.pop(ARCHIVE_URL)
        expect("archive from the mirror", world.collect(root / "mirror") == manifest,
               "the same bytes from the mirror gave another manifest")

        newer = [(world.pins[0][0], "1" * 64), world.pins[1]]
        found = sources.check(good, newer, LINKED)[1]
        expect("another pin", len(found) == 2 and "is not in the manifest" in found[0]
               and "is not pinned" in found[1], f"got {found}")
        found = sources.check(good, None)[1]
        expect("manifest only", not found, f"refused: {found}")

        listed = json.loads(manifest)
        expect("marks", [(s["aports_directory"], s["revision"], s["version"])
                         for s in listed["sources"]] ==
               [("main/lib", "inferred", "2.0-r0"), ("main/tool", "recorded", "1.2.3-r4")]
               and [len(p["linked"]) for p in listed["packages"]] == [1, 0],
               f"got {listed['sources']}")
        expect("real table", [place for place, _ in sources.LINKED["busybox-static"]] ==
               ["main/musl", "main/utmps", "main/skalibs"], f"got {sources.LINKED}")

        for name, message, change in UPSTREAM_CASES:
            changed = World()
            change(changed)
            target = root / "upstream"
            refused(name, message, changed.collect, target)
            expect(f"{name}: no manifest", not (target / sources.MANIFEST).exists(),
                   "a refused run left a manifest")
            shutil.rmtree(target)

    for name, message, old, new in APKBUILD_CASES:
        refused(name, message, sources.apkbuild,
                replace_once(apkbuild_text(), old, new, name).encode())

    for name, old, new in UNREAD_SOURCES:
        data = replace_once(apkbuild_text(), old, new, name).encode()
        version, found = sources.apkbuild(data, ("fix.patch", "tool.confd"))
        expect(name, version == "1.2.3-r4" and [item[:2] for item in found] == MIRRORED,
               f"got {version} {found}")

    for operator, want in (("%", "a.b"), ("%%", "a"), ("#", "b.c"), ("##", "c")):
        pattern = ".*" if "%" in operator else "*."
        got = sources.expand(f"${{v{operator}{pattern}}}", {"v": "a.b.c"})
        expect(f"${{v{operator}}}", got == want, f"expected {want}, got {got}")

    with tempfile.TemporaryDirectory() as raw:
        both_architectures(Path(raw))

    refused("package without an origin", "no usable origin", sources.pkginfo,
            apk("tool", drop="origin"))
    refused("not a package", "cannot read the package", sources.pkginfo, b"text")
    refused("a directory outside", "unsafe file name", sources.pack, {"../x": ("0644", b"")})
    refused("pin without a hash", "no X_SHA256", sources.read_pins, f"X_URL := {BASE}x.apk\n")
    refused("no pins", "names no package", sources.read_pins, "all:\n")
    refused("a URL elsewhere", "not an Alpine package URL", sources.package_file,
            "https://example.invalid/x.apk")
    expect("output directory", not sources.allowed_output(sources.ROOT / "docs" / "x")
           and not sources.allowed_output(sources.ROOT / "_build" / ".." / "x")
           and sources.allowed_output(sources.ROOT / "_build" / "x")
           and sources.allowed_output(Path("/nonexistent/x")), "wrong verdict")

    report_pass("fixture-sources-controls",
                f"{CASES.ran} cases: a collected directory passes and is the same "
                "from the same input; missing, changed and extra files, a package "
                "or a linked library without its source, and unread APKBUILD forms are refused; "
                "Alpine's mirror gives an archive that its own URL does not",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
