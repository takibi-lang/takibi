#!/usr/bin/env python3
"""Controls for ci_apt_cache.py (#2233): only what the signed index names, by
SHA-256, reaches apt, which itself compares nothing but the size."""

import contextlib
import hashlib
import io
import os
import pathlib
import tempfile

import ci_apt_cache
from ci_apt_cache import admit, archive_name, collect, index_hashes
from pass_line import CaseCount, report_pass


def stanza(package: str, version: str, arch: str, body: bytes) -> str:
    return (f"Package: {package}\nVersion: {version}\nArchitecture: {arch}\n"
            f"Filename: pool/x.deb\nSHA256: {hashlib.sha256(body).hexdigest()}\n"
            "Description: a: b\n Package: not-a-field\n")


def main() -> int:
    cases = CaseCount()
    assert archive_name("g++-multilib", "4:13.2.0-7ubuntu1", "amd64") == \
        "g++-multilib_4%3a13.2.0-7ubuntu1_amd64.deb", "apt's quoting of an epoch"
    cases.note()
    names = index_hashes("\n".join([
        stanza("good", "1:2.0", "amd64", b"good"), stanza("damaged", "1", "all", b"right"),
        stanza("current", "2", "amd64", b"new"), "Package: no-hash\nVersion: 1\n"]))
    assert len(names) == 3, names
    cases.note()
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        cache, archives = root / "cache", root / "archives"
        archives.mkdir()
        assert admit(cache, archives, names) == ([], []), "an absent cache is not empty"
        cases.note()
        cache.mkdir()
        planted = {
            "good_1%3a2.0_amd64.deb": b"good",     # admitted
            "damaged_1_all.deb": b"wrong",         # the right size, other content
            "current_1_amd64.deb": b"old",         # superseded version
            "current_2_amd64.deb": b"good",        # an indexed package, renamed
            "stranger_1_amd64.deb": b"x",          # not in the index
        }
        for name, body in planted.items():
            (cache / name).write_bytes(body)
        (cache / "linked_1_amd64.deb").symlink_to(cache / "good_1%3a2.0_amd64.deb")
        admitted, dropped = admit(cache, archives, names)
        assert admitted == ["good_1%3a2.0_amd64.deb"], admitted
        assert set(dropped) == set(planted) - set(admitted), dropped
        assert [p.name for p in archives.iterdir()] == admitted, "apt sees more than was admitted"
        for _ in range(len(planted) + 1):
            cases.note()
        # Nothing fetched: nothing to save.
        added, key = collect(archives, cache)
        assert added == [], added
        cases.note()
        (archives / "damaged_1_all.deb").write_bytes(b"right")
        added, fetched = collect(archives, cache)
        assert added == ["damaged_1_all.deb"] and fetched != key, (added, fetched)
        cases.note()
        # The same names with other content are another cache.
        (cache / "damaged_1_all.deb").write_bytes(b"wrong")
        assert collect(archives, cache)[1] != fetched, "a damaged file kept the cache's key"
        cases.note()
        # The step's output: written exactly when something was fetched.
        output = root / "output"
        old = os.environ.get("GITHUB_OUTPUT")
        os.environ["GITHUB_OUTPUT"] = str(output)
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                run = ["x", "collect", str(archives), str(cache)]
                assert ci_apt_cache.main(run) == 0 and not output.exists(), "saved without a change"
                (archives / "new_1_amd64.deb").write_bytes(b"n")
                assert ci_apt_cache.main(run) == 0
        finally:
            if old is None:
                del os.environ["GITHUB_OUTPUT"]
            else:
                os.environ["GITHUB_OUTPUT"] = old
        lines = output.read_text().splitlines()
        assert lines[0] == "changed=true" and lines[1].startswith("key="), lines
        cases.note()
        cases.note()
    report_pass("ci-apt-cache controls",
                f"{cases.ran} shapes -- only a file whose name and SHA-256 are the signed "
                "index's is admitted, and a cache is saved only for new content",
                controls=cases.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
