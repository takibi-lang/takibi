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
from pass_line import CaseCount, report_pass

CASES = CaseCount()
COMMIT = "0123456789abcdef0123456789abcdef01234567"
BASE = "https://example.invalid/alpine/v3.24/main/aarch64/"
UPSTREAM = b"upstream archive"
PATCH = b"a patch\n"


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


def segment(name: str, data: bytes, end: bool) -> bytes:
    """One gzip stream of an .apk; only the last has the tar end blocks."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w", format=tarfile.USTAR_FORMAT) as archive:
        member = tarfile.TarInfo(name)
        member.size = len(data)
        archive.addfile(member, io.BytesIO(data))
    size = 512 + (len(data) + 511) // 512 * 512
    return gzip.compress(out.getvalue() if end else out.getvalue()[:size], mtime=0)


def apk(name: str, version: str = "1.2.3-r4", drop: str = "") -> bytes:
    info = "".join(line + "\n" for line in (
        "# a comment", f"pkgname = {name}", f"pkgver = {version}", "origin = tool",
        f"commit = {COMMIT}", "license = GPL-2.0-only AND MIT") if not drop or drop not in line)
    return (segment(".SIGN.RSA.key", b"signature", False)
            + segment(".PKGINFO", info.encode(), False)
            + segment("bin/tool", name.encode(), True))


class World:
    """What the servers hold, and how often they were asked."""

    def __init__(self) -> None:
        self.web = {BASE + f"{name}-1.2.3-r4.apk": apk(name) for name in ("tool", "tool-extra")}
        self.pins = [(url, hashlib.sha256(data).hexdigest()) for url, data in self.web.items()]
        self.web["https://example.invalid/v1.2/tool-1.2.3.tar.gz"] = UPSTREAM
        self.aports = {"APKBUILD": ("0644", apkbuild_text().encode()),
                       "fix.patch": ("0644", PATCH), "tool.confd": ("0644", b""),
                       "tool.post-install": ("0755", b"#!/bin/sh\n")}
        self.asked: list[str] = []

    def fetch(self, url: str) -> bytes:
        self.asked.append(url)
        if url not in self.web:
            raise sources.Problem(f"cannot fetch {url}")
        return self.web[url]

    def read_aports(self, commit: str, directory: str) -> dict:
        if (commit, directory) != (COMMIT, "main/tool"):
            raise sources.Problem(f"no {directory} at {commit}")
        return dict(self.aports)

    def collect(self, directory: Path) -> bytes:
        sources.collect(directory, self.pins, self.fetch, self.read_aports)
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
    edit(directory, lambda manifest: manifest["sources"][0]["upstream"][0].update(
        sha256=hashlib.sha256(data).hexdigest(), sha512=sha512(data)))


def drop_patch(directory: Path) -> None:
    """An aports archive without a patch, with the manifest made to agree."""
    path = next(directory.glob("aports-*.tar"))
    files = sources.unpack(path.read_bytes())
    del files["fix.patch"]
    data = sources.pack(files)
    path.write_bytes(data)
    edit(directory, lambda manifest: manifest["sources"][0]["aports"].update(
        sha256=hashlib.sha256(data).hexdigest(), size=len(data)))


def link_package(directory: Path) -> None:
    path = directory / "tool-1.2.3-r4.apk"
    path.rename(directory.parent / "elsewhere.apk")
    path.symlink_to(directory.parent / "elsewhere.apk")


CHECK_CASES = (
    ("missing package", "tool-1.2.3-r4.apk is missing",
     lambda d: (d / "tool-1.2.3-r4.apk").unlink()),
    ("missing upstream archive", "tool-1.2.3.tar.gz is missing",
     lambda d: (d / "tool-1.2.3.tar.gz").unlink()),
    ("missing aports archive", "aports-tool-1.2.3-r4-0123456789ab.tar is missing",
     lambda d: next(d.glob("aports-*.tar")).unlink()),
    ("missing manifest", "manifest.json is missing",
     lambda d: (d / sources.MANIFEST).unlink()),
    ("changed package", "tool-1.2.3-r4.apk does not have the sha256",
     lambda d: (d / "tool-1.2.3-r4.apk").write_bytes(apk("other"))),
    ("changed upstream archive", "tool-1.2.3.tar.gz does not have the sha256",
     lambda d: (d / "tool-1.2.3.tar.gz").write_bytes(b"upstream Archive")),
    ("wrong hash in the manifest", "tool-1.2.3-r4.apk does not have the sha256",
     lambda d: edit(d, lambda m: m["packages"][0].update(sha256="0" * 64))),
    ("package without its source", "tool-1.2.3-r4.apk has no source", drop_source),
    ("wrong source, manifest agrees", "does not have the sha512 of the APKBUILD", swap_source),
    ("patch left out, manifest agrees", "fix.patch is missing", drop_patch),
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
    ("command substitution", "cannot read source", "$_files", "$(cat list)"),
    ("unknown variable", "cannot read source", "$_files", "$_other"),
    ("a branch sets the version", "cannot read pkgver", "\tsubpackages=", "\tpkgver="),
    ("source without a hash", "has no sha512sums line", "$_files", "$_files more.patch"),
    ("hash without a source", "which source does not", "\n\ttool.confd\"", "\""),
    ("another protocol", "cannot fetch the source", "https://example", "git://example"),
    ("a path in a source name", "unsafe file name", "  fix.patch", "  ../fix.patch"),
    ("short hash", "cannot read the sha512sums line", sha512(PATCH), "0" * 64),
    ("unclosed function", "closes this block", "\n}\n", "\n"),
)

UPSTREAM_CASES = (
    ("wrong package bytes", "does not have the sha256",
     lambda w: w.web.update({w.pins[0][0]: apk("tool", "1.2.3-r5")})),
    ("package removed upstream", "cannot fetch", lambda w: w.web.pop(w.pins[0][0])),
    ("wrong upstream bytes", "does not have the sha512",
     lambda w: w.web.update({"https://example.invalid/v1.2/tool-1.2.3.tar.gz": b"other"})),
    ("changed patch", "fix.patch does not have the sha512",
     lambda w: w.aports.update({"fix.patch": ("0644", b"other")})),
    ("APKBUILD of another version", "the APKBUILD is of 1.2.4-r4",
     lambda w: w.aports.update({"APKBUILD": ("0644", apkbuild_text(version="1.2.4").encode())})),
)


def main() -> int:
    with tempfile.TemporaryDirectory() as raw:
        root = Path(raw)
        world = World()
        good = root / "good"
        manifest = world.collect(good)
        found = sources.check(good, world.pins)[1]
        expect("collected directory", not found, f"refused: {found}")
        expect("contents", sorted(p.name for p in good.iterdir()) == [
            "aports-tool-1.2.3-r4-0123456789ab.tar", "manifest.json", "tool-1.2.3-r4.apk",
            "tool-1.2.3.tar.gz", "tool-extra-1.2.3-r4.apk"], f"{sorted(good.iterdir())}")
        expect("one fetch for each file", len(world.asked) == 3, f"asked {world.asked}")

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
            found = sources.check(copy, world.pins)[1]
            expect(name, any(message in item for item in found),
                   f"expected {message!r}, got {found}")
            shutil.rmtree(copy.parent)

        newer = [(world.pins[0][0], "1" * 64), world.pins[1]]
        found = sources.check(good, newer)[1]
        expect("another pin", len(found) == 2 and "is not in the manifest" in found[0]
               and "is not pinned" in found[1], f"got {found}")
        found = sources.check(good, None)[1]
        expect("manifest only", not found, f"refused: {found}")

        for name, message, change in UPSTREAM_CASES:
            changed = World()
            change(changed)
            target = root / "upstream"
            refused(name, message, changed.collect, target)
            expect(f"{name}: no manifest", not (target / sources.MANIFEST).exists(),
                   "a refused run left a manifest")
            shutil.rmtree(target)

    for name, message, old, new in APKBUILD_CASES:
        text = apkbuild_text()
        if text.count(old) < 1:
            fail(name, f"{old!r} is not in the APKBUILD")
        refused(name, message, sources.apkbuild, text.replace(old, new, 1).encode())

    for operator, want in (("%", "a.b"), ("%%", "a"), ("#", "b.c"), ("##", "c")):
        pattern = ".*" if "%" in operator else "*."
        got = sources.expand(f"${{v{operator}{pattern}}}", {"v": "a.b.c"})
        expect(f"${{v{operator}}}", got == want, f"expected {want}, got {got}")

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
                "without its source, and unread APKBUILD forms are refused",
                cases=CASES.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
