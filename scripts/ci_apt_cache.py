#!/usr/bin/env python3
"""Keep the .deb files of a CI job's apt installs across runs (GitHub issue #2233).

usage: ci_apt_cache.py admit CACHE_DIR ARCHIVES_DIR
       ci_apt_cache.py collect ARCHIVES_DIR CACHE_DIR

Every hardware-free part fetches about 333 MB of packages: 152 MB for ci.yml's
own list and 181 MB that ocaml/setup-ocaml installs by itself, with no input
to turn that off. A runner in some Azure regions gets them at 50 to 300 kB/s
(up to 56 minutes for one apt-get call, run 51071458223). Both installs read
apt's archives directory first, so .deb files put there are not fetched.

`admit` copies the restored cache into apt's archives directory. apt compares
only the size of a file it finds there, so this script is the check: a file
is admitted only when its SHA-256 is the one that the signed package index
(`apt-cache dumpavail`, after `apt-get update`) gives for exactly the package,
version and architecture its name states. Everything else is dropped from the
cache: a superseded version, a renamed file, a damaged one.

`collect` copies what apt fetched back into the cache directory. When that
adds a file it writes `changed=true` and a `key=` naming the content to
$GITHUB_OUTPUT, and the workflow saves a new cache; otherwise nothing is saved.
"""

import hashlib
import os
import pathlib
import shutil
import subprocess
import sys

KEEP_CONF = pathlib.Path("/etc/apt/apt.conf.d/99takibi-keep-debs")


def archive_name(package: str, version: str, arch: str) -> str:
    """apt's file name in its archives directory (`_` and `:` are quoted)."""
    quote = lambda s: s.replace("%", "%25").replace("_", "%5f").replace(":", "%3a")
    return f"{quote(package)}_{quote(version)}_{quote(arch)}.deb"


def index_hashes(dumpavail: str) -> dict:
    """{archive file name: {sha256}} from `apt-cache dumpavail`."""
    wanted = ("Package", "Version", "Architecture", "SHA256")
    names = {}
    for stanza in dumpavail.split("\n\n"):
        fields = {}
        for line in stanza.split("\n"):
            key, colon, value = line.partition(": ")
            if colon and key in wanted:
                fields[key] = value.strip()
        if len(fields) == len(wanted):
            name = archive_name(fields["Package"], fields["Version"], fields["Architecture"])
            names.setdefault(name, set()).add(fields["SHA256"])
    return names


def sha256(path: pathlib.Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def debs(directory: pathlib.Path) -> dict:
    """{name: path} of the regular .deb files; a link is not one."""
    if not directory.is_dir():
        return {}
    return {p.name: p for p in sorted(directory.glob("*.deb"))
            if p.is_file() and not p.is_symlink()}


def admit(cache: pathlib.Path, archives: pathlib.Path, names: dict) -> tuple:
    """Copy verified files into apt's archives; ([admitted], [dropped])."""
    admitted, dropped = [], []
    for name, path in debs(cache).items():
        if sha256(path) in names.get(name, ()):
            shutil.copyfile(path, archives / name)
            admitted.append(name)
        else:
            path.unlink()
            dropped.append(name)
    return admitted, dropped


def collect(archives: pathlib.Path, cache: pathlib.Path) -> tuple:
    """Copy new files into the cache; ([added], content key)."""
    cache.mkdir(parents=True, exist_ok=True)
    have, added = debs(cache), []
    for name, path in debs(archives).items():
        if name not in have:
            shutil.copyfile(path, cache / name)
            added.append(name)
    # The content, not only the names: a damaged file that was fetched again
    # must give a new key, or the damaged cache would stay.
    listing = "\n".join(f"{name} {sha256(path)}" for name, path in debs(cache).items())
    return added, hashlib.sha256(listing.encode()).hexdigest()[:32]


def size_mb(directory: pathlib.Path, names: list) -> float:
    return sum((directory / n).stat().st_size for n in names) / 1e6


def main(argv: list) -> int:
    if len(argv) != 4 or argv[1] not in ("admit", "collect"):
        print("\n".join(__doc__.splitlines()[2:4]), file=sys.stderr)
        return 2
    source, target = pathlib.Path(argv[2]), pathlib.Path(argv[3])
    if argv[1] == "admit":
        KEEP_CONF.write_text('APT::Keep-Downloaded-Packages "true";\n')
        available = subprocess.run(["apt-cache", "dumpavail"], capture_output=True,
                                   text=True, check=True).stdout
        admitted, dropped = admit(source, target, index_hashes(available))
        print(f"ci-apt-cache: {len(admitted)} package file(s), "
              f"{size_mb(target, admitted):.0f} MB, match the signed index; "
              f"{len(dropped)} dropped")
        for name in dropped:
            print(f"  dropped {name}")
        return 0
    added, key = collect(source, target)
    print(f"ci-apt-cache: {len(added)} package file(s), {size_mb(target, added):.0f} MB, "
          f"were fetched and join the cache of {len(debs(target))}")
    if not debs(source):
        print("WARN ci-apt-cache: apt kept no package file; nothing to cache")
    output = os.environ.get("GITHUB_OUTPUT")
    if output and added:
        with open(output, "a") as stream:
            stream.write(f"changed=true\nkey={key}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
