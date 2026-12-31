#!/usr/bin/env python3
"""CI's parallel parts cover cicheck exactly, and set up only what they use (#816).

`make cicheck` runs on GitHub Actions as one matrix job per part
(`make cicheck-<part>`). A part left out of the matrix, or a lane left out of
every part, would silently drop coverage that allcheck still has; a lane in
two parts costs its minutes twice; and a part that sets up a tool none of its
lanes runs pays for it on every run (the herd7 build cost the lang and QEMU
parts seven minutes each in run 39108650565). So:

  - every goal `make allbuild` builds is one the land builds too: an allcheck
    lane, a prerequisite of langcheck (so CI builds it as well), or
    linuxbuild or kernelbuild, whose targets allcheck-prebuild runs (#2781: a
    land published an AMD64 entry image that only allbuild compiled);
  - the Makefile defines CICHECK_PART_<NAME> for each part, and cicheck's
    lane list CICHECK_LANES is exactly their concatenation;
  - expanded by make itself, the parts hold every hardware-free lane of
    allcheck exactly once (allcheck's lane list with kernelcheck replaced by
    KERNELCHECK_QEMU_LANES);
  - every part has a `cicheck-<part>` target sharing cicheck's recipe;
  - .github/workflows/ci.yml's hardware-free matrix lists exactly those
    parts, runs `make cicheck-${{ matrix.part }}`, records the job start and,
    between setup and the first check, the start of the checks (#2233),
    runs scripts/ci_time_budget.py on both, and uploads the failure evidence (lane
    timing) on cancellation as well as failure;
  - the fixture packages are restored from a cache keyed on the Makefile's
    pinned hashes before they are fetched, and saved after a fetch that
    passed, where fetch_pinned looks for them (#1533);
  - cached packages are admitted to apt after the index update and before
    the first install, and collected after setup-ocaml (#2233); main alone
    saves them (#2910);
  - the OCaml switch with the dependencies is restored after setup-ocaml,
    which makes no pin, and before the install, keyed on the release, LLVM,
    OCaml and takibi.opam, and saved by main alone (#2910);
  - each part uploads its source-coverage export, and the source-coverage
    job, after every part, checks the exports of exactly the matrix's parts
    (#1975);
  - each tool step (Java, the model-tools cache, the herd7 cache and build,
    the kernel-image prebuild) has an `if:` that admits exactly the parts
    whose lanes use it, derived from the expanded part lists below;
  - every executable a script under scripts/ or the Makefile probes or runs
    by literal name (subprocess.*(["tool", shutil.which("tool"), a
    `for exe in (...)` loop over shutil.which, `command -v tool`) has a row
    in scripts/ci_executables.tsv saying where CI gets it, and every `apt:` row's package
    is in ci.yml's apt-get install list (#1680: the lang part needed openocd,
    the workstation had it, CI did not). The scan sees literal names only;
    a tool named through a variable is outside it.

Also runs its own controls. Exit code only (0 = pass, 1 = fail).
"""

import pathlib
import re
import subprocess
import sys

from pass_line import CaseCount, report_pass

MAKEFILE = pathlib.Path("Makefile")
CI = pathlib.Path(".github/workflows/ci.yml")
PART_DEF = re.compile(r"^CICHECK_PART_([A-Z]+) := ", re.M)
LANES_DEF = re.compile(r"^CICHECK_LANES := (.*)$", re.M)
TARGETS = re.compile(r"^(cicheck(?: cicheck-[a-z]+)*):\n", re.M)
MATRIX = re.compile(r"^\s+part: \[([^\]]*)\]\s*$", re.M)
# #1193: allcheck builds first (allcheck-prebuild), then runs its lanes.
MODEL_JOB_ARG = r'(?: MODELCHECK_JOBS="\$\$\{MODELCHECK_JOBS\}")?'
ALLCHECK = re.compile(
    r"resource_lease_run_suite allcheck bash -c \\\n\t+"
    r"'\$\(MAKE\)" + MODEL_JOB_ARG + r" allcheck-prebuild \|\| exit \$\$\?; \\\n\t+"
    r"model_status=0; \$\(MAKE\)" + MODEL_JOB_ARG +
    r" (modelcheck) \|\| model_status=\$\$\?; \\\n\t+"
    r"\$\(MAKE\)" + MODEL_JOB_ARG + r" ([a-z ]+?) \|\| exit \$\$\?; \\\n\t+"
    # #1973: a step after the lanes (the source coverage check).
    r"(?:[^\n']*\|\| exit \$\$\?; \\\n\t+)?"
    r"exit \$\$model_status' \\\n\t+\|\|")
ALLBUILD = re.compile(
    r"^allbuild:\n(?:\t.*\n)*?\t@status=0; \$\(MAKE\) ([a-z0-9 -]+?) \\\n", re.M)
LANGCHECK = re.compile(r"^langcheck: (?!export )(.*)$", re.M)
# The allbuild goals allcheck builds under another name, and the Makefile text
# that does it.
PREBUILD_RECIPE = (
    "\t@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _allcheck-prebuild-kernel\n"
    "\t@$(LINUX_BUILD_LOCK_RUN) $(MAKE) _linuxbuild\n")
BUILT_AS = {
    "linuxbuild": (PREBUILD_RECIPE,),
    "kernelbuild": (PREBUILD_RECIPE,
                    "\n_allcheck-prebuild-kernel: _kernelbuild-images "),
}
RUN = "make cicheck-${{ matrix.part }}"
FIXTURE_STATIC_APK = "make -k -j1 kernel-fixture-static-apk"
FIXTURE_APKS = "make -k -j1 kernel-fixture-apks"
BUDGET = ('python3 scripts/ci_time_budget.py "$CI_JOB_START" "$CI_CHECKS_START" '
          '"${{ matrix.part }}" _build/lane-timing')
CHECKS_START = 'echo "CI_CHECKS_START=$(date +%s)" >> "$GITHUB_ENV"'
# #2233: the setup steps and this repository's own work, on either side of
# the CHECKS_START stamp.
SETUP_STEPS = ("sudo apt-get install", "uses: ocaml/setup-ocaml@", "opam install -y",
               "scripts/build_herd7.sh /home/runner/herd7", "uses: actions/cache/save@")
CHECK_STEPS = ("make kernelbuild-images", "make cicheck-${{ matrix.part }}")
# #2233: cached packages enter apt only through the signed index's hashes, so
# the admission follows the index update and precedes the first install.
APT_ORDER = ("key: apt-debs-newest", "sudo apt-get update",
             "scripts/ci_apt_cache.py admit", "sudo apt-get install",
             "uses: ocaml/setup-ocaml@", "scripts/ci_apt_cache.py collect",
             "key: apt-debs-${{ steps.apt-debs.outputs.key }}")
# #2910: a copy of the packages under a pull request's ref is read by that
# pull request alone, and the copies filled the repository's cache limit.
APT_SAVE = ("        if: steps.apt-debs.outputs.changed == 'true' && github.ref == 'refs/heads/main'\n"
            "        uses: actions/cache/save@v4\n")
# #1533: Alpine removes superseded packages, so CI keeps the pinned ones. The
# key is the pins, a changed pin restores the newest older set (a file is
# named by its sha256, so an old one never stands in for a new pin), and
# fetch_pinned verifies each file (scripts/check_pinned_downloads.py).
FIXTURE_CACHE_ENV = "      TAKIBI_PINNED_CACHE: /home/runner/fixture-apks\n"
FIXTURE_CACHE_ORDER = (
    "      - id: fixture-pins\n",
    """key=fixture-apks-$(grep -hE '^[A-Z0-9_]+_SHA256 *:=' Makefile scripts/cpython_canary_packages.mk | sha256sum | cut -c1-32)""",
    "      - id: fixture-cache\n",
    "        uses: actions/cache/restore@v4\n        with:\n"
    "          path: /home/runner/fixture-apks\n"
    "          key: ${{ steps.fixture-pins.outputs.key }}\n"
    "          restore-keys: fixture-apks-\n",
    FIXTURE_APKS,
    "        if: steps.fixture-cache.outputs.cache-hit != 'true'\n"
    "        uses: actions/cache/save@v4\n        with:\n"
    "          path: /home/runner/fixture-apks\n"
    "          key: ${{ steps.fixture-pins.outputs.key }}\n")
# #2910: setup-ocaml's cache holds no dependency, so the switch is cached
# with them. Restored before setup-ocaml it would be overwritten by that
# one's; a pin made there would be lost under the restored state.
SWITCH_CACHE_ORDER = (
    "uses: ocaml/setup-ocaml@",
    "          opam-pin: false\n",
    'key=opam-switch-$VERSION_ID-llvm$(llvm-config-20 --version)-ocaml5.4.0-$(sha256sum takibi.opam | cut -c1-32)',
    "      - id: opam-switch\n",
    "        uses: actions/cache/restore@v4\n        with:\n"
    "          path: _opam\n"
    "          key: ${{ steps.opam-switch-key.outputs.key }}\n",
    "opam install -y --deps-only",
    "        if: steps.opam-switch.outputs.cache-hit != 'true' && github.ref == 'refs/heads/main'\n"
    "        uses: actions/cache/save@v4\n        with:\n"
    "          path: _opam\n"
    "          key: ${{ steps.opam-switch-key.outputs.key }}\n")
UPLOAD = "      - name: Preserve failure evidence\n        if: failure() || cancelled()\n"
COVERAGE_UPLOAD = "path: _build/source-coverage/cicheck-${{ matrix.part }}.covered"
COVERAGE_JOB = re.compile(
    r"^  source-coverage:\n    needs: hardware-free\n(?:.*\n)*?.*"
    r"buildcheck_kernel_source_coverage\.py --parts ([a-z,]+) _build/source-coverage$", re.M)
START = 'echo "CI_JOB_START=$(date +%s)" >> "$GITHUB_ENV"'
STEP = re.compile(r"^      - ", re.M)
QEMU_LANE = re.compile(r"^kernelcheck-.*qemu.*$")

# Where CI gets each executable the scripts name (#1680): see the header of
# scripts/ci_executables.tsv.
EXECUTABLES_TSV = pathlib.Path("scripts/ci_executables.tsv")


def load_executables(path=EXECUTABLES_TSV):
    rows = (l.split("\t") for l in path.read_text().splitlines()
            if l and not l.startswith("#"))
    return {name: source for name, source in rows}


EXECUTABLES = load_executables()
PROBES = [
    re.compile(r"subprocess\.\w+\(\s*\[\s*[\"']([A-Za-z][\w.+-]*)[\"']"),
    re.compile(r"shutil\.which\(\s*[\"']([A-Za-z][\w.+-]*)[\"']"),
    re.compile(r"command -v ([A-Za-z][\w.+-]*)"),
]
WHICH_LOOP = re.compile(r"for (\w+) in \(([^)]*)\):\n[^\n]*shutil\.which\(\1\)")
APT_INSTALL = re.compile(r"apt-get install[^\n]*\\\n((?:[^\n]*\\\n)*[^\n]*)")


def probed_executables(sources):
    """{executable: first file naming it} over {path: text}."""
    named = {}
    for path, text in sorted(sources.items()):
        hits = [m.group(1) for probe in PROBES for m in probe.finditer(text)]
        for loop in WHICH_LOOP.finditer(text):
            hits += re.findall(r"[\"']([A-Za-z][\w.+-]*)[\"']", loop.group(2))
        for name in hits:
            if not name.endswith((".py", ".sh")):
                named.setdefault(name, path)
    return named


def apt_packages(ci):
    found = APT_INSTALL.search(ci)
    words = found.group(1).replace("\\", " ").split() if found else []
    return {w for w in words if not w.startswith("-")}


def executable_problems(ci, sources):
    found = []
    packages = apt_packages(ci)
    if not packages:
        found.append("ci.yml: no apt-get install list found")
    for name, path in sorted(probed_executables(sources).items()):
        source = EXECUTABLES.get(name)
        if source is None:
            found.append(f"{path} names {name}, which has no EXECUTABLES row "
                         "(say where CI gets it: apt:, runner, setup: or not-ci:)")
        elif source.startswith("apt:") and source[4:] not in packages:
            found.append(f"{path} names {name}, from apt package {source[4:]}, "
                         "which ci.yml's apt-get install list does not install")
    return found


def script_sources():
    paths = sorted(pathlib.Path("scripts").glob("*.py")) + \
        sorted(pathlib.Path("scripts").glob("*.sh")) + [MAKEFILE]
    # This file names planted tools in its own controls.
    return {str(p): p.read_text() for p in paths if p.name != "check_ci_parts.py"}


def uses_qemu(lanes):
    return any(QEMU_LANE.match(lane) for lane in lanes)


# Which parts need each tool, as a function of a part's expanded lanes, and
# how to recognise the step that sets it up. Java and the model tools: TLC
# and Apalache in modelcheck, and every QEMU lane's boot replays its protocol
# trace under TLC (scripts/run_kernel_qemutest.sh, #606). herd7: litmuscheck,
# a prerequisite of modelcheck only.
TOOLS = {
    "java": ("uses: actions/setup-java@",
             lambda lanes: "modelcheck" in lanes or uses_qemu(lanes)),
    "model-tools cache": ("path: /home/runner/model-tools",
                          lambda lanes: "modelcheck" in lanes or uses_qemu(lanes)),
    "herd7 cache": ("path: /home/runner/herd7", lambda lanes: "modelcheck" in lanes),
    "herd7 build": ("scripts/build_herd7.sh /home/runner/herd7",
                    lambda lanes: "modelcheck" in lanes),
    # Lang also runs trustedbasecheck after its lane list, which builds the kernel.
    "rootfs fixture download": (FIXTURE_APKS, lambda lanes: True),
    "kernel-image prebuild": ("make kernelbuild-images", uses_qemu),
}


def expand(names, makefile_path=MAKEFILE):
    """{VAR: [words]} as make expands them."""
    recipe = "; ".join(f"echo '{n}='$({n})" for n in names)
    out = subprocess.run(
        ["make", "-s", "--no-print-directory", "-f", str(makefile_path),
         "--eval", f"_ci_parts_print: ; @{recipe}", "_ci_parts_print"],
        capture_output=True, text=True, check=True, timeout=10).stdout
    return {k: v.split() for k, v in (line.split("=", 1) for line in out.splitlines())}


def admits(condition, part):
    """Evaluate a step's `if:` for one matrix part; None means unparseable."""
    if condition is None:
        return True
    expr = re.sub(r"steps\.[\w.-]+", "'step'", condition)
    expr = expr.replace("matrix.part", repr(part)).replace("||", " or ").replace("&&", " and ")
    if not re.fullmatch(r"(\s|'[\w-]*'|==|!=|\(|\)|or|and)*", expr):
        return None
    return bool(eval(expr, {"__builtins__": {}}))  # noqa: S307 -- tokens checked above


def tool_problems(ci, part_lanes):
    found = []
    steps = STEP.split(ci)[1:]
    for tool, (needle, needs) in TOOLS.items():
        blocks = [s for s in steps if needle in s]
        if len(blocks) != 1:
            found.append(f"{CI}: {len(blocks)} steps set up {tool} (`{needle}`), expected 1")
            continue
        cond = re.search(r"^        if: (.*)$", blocks[0], re.M)
        cond = cond.group(1).strip() if cond else None
        if needle == FIXTURE_APKS and cond is not None:
            found.append(f"{CI}: the {tool} step must run unconditionally in every part")
            continue
        for part, lanes in part_lanes.items():
            got = admits(cond, part)
            if got is None:
                found.append(f"{CI}: cannot read the {tool} step's `if: {cond}`")
                break
            if got != needs(lanes):
                found.append(f"{CI}: the {tool} step {'runs' if got else 'does not run'} "
                             f"for part {part}, whose lanes {'do not ' if got else ''}use it")
    return found


def allbuild_problems(makefile):
    allbuild = ALLBUILD.search(makefile)
    allcheck = ALLCHECK.search(makefile)
    langcheck = LANGCHECK.findall(makefile)
    if not allbuild or len(langcheck) != 1 or not allcheck:
        return [f"{MAKEFILE}: cannot find allbuild's goals, or the allcheck "
                "lanes and langcheck prerequisites they are held against"]
    built = set((allcheck.group(1) + " " + allcheck.group(2)).split())
    built |= set(langcheck[0].split())
    built |= {goal for goal, texts in BUILT_AS.items()
              if all(text in makefile for text in texts)}
    return [f"{MAKEFILE}: allbuild builds {goal}, which allcheck does not: make "
            "it a langcheck prerequisite, or a land can publish it broken"
            for goal in allbuild.group(1).split() if goal not in built]


def problems(makefile, ci, part_lanes, qemu_lanes):
    found = allbuild_problems(makefile)
    parts = [p.lower() for p in PART_DEF.findall(makefile)]
    if not parts:
        return [f"{MAKEFILE} defines no CICHECK_PART_<NAME>"]
    lanes = LANES_DEF.search(makefile)
    expected = " ".join(f"$(CICHECK_PART_{p.upper()})" for p in parts)
    if not lanes or lanes.group(1).split() != expected.split():
        found.append(f"{MAKEFILE}: CICHECK_LANES must be exactly `{expected}`")
    allcheck = ALLCHECK.search(makefile)
    if not allcheck:
        found.append(f"{MAKEFILE}: cannot find allcheck's lane list")
    else:
        want = []
        for lane in (allcheck.group(1) + " " + allcheck.group(2)).split():
            want += qemu_lanes if lane == "kernelcheck" else [lane]
        got = [lane for p in parts for lane in part_lanes.get(p, [])]
        for lane in sorted(set(want) - set(got)):
            found.append(f"{MAKEFILE}: allcheck lane {lane} is in no CI part")
        for lane in sorted({x for x in got if got.count(x) > 1}):
            found.append(f"{MAKEFILE}: lane {lane} is in more than one CI part")
        for lane in sorted(set(got) - set(want)):
            found.append(f"{MAKEFILE}: CI part lane {lane} is not an allcheck lane")
    targets = TARGETS.search(makefile)
    names = targets.group(1).split() if targets else []
    want_t = ["cicheck"] + [f"cicheck-{p}" for p in parts]
    if sorted(names) != sorted(want_t):
        found.append(f"{MAKEFILE}: one recipe must build {' '.join(want_t)}, found {names}")
    for name in want_t:
        if not re.search(rf"^cicheck_lanes_{re.escape(name)} := ", makefile, re.M):
            found.append(f"{MAKEFILE}: no cicheck_lanes_{name}")
    matrix = MATRIX.findall(ci)
    if len(matrix) != 1:
        found.append(f"{CI} has {len(matrix)} `part:` matrices, expected 1")
    elif sorted(x.strip() for x in matrix[0].split(",")) != sorted(parts):
        found.append(f"{CI}'s matrix parts {matrix[0]!r} differ from the Makefile's {parts}")
    for needle, what in ((RUN, "run each part"), (BUDGET, "check the time budget"),
                         (START, "record the job start"),
                         (CHECKS_START, "record the start of the checks"),
                         (UPLOAD, "keep failure evidence on cancellation too")):
        if needle not in ci:
            found.append(f"{CI} does not {what} (`{needle}`)")
    if COVERAGE_UPLOAD not in ci:
        found.append(f"{CI} does not upload each part's source coverage (`{COVERAGE_UPLOAD}`)")
    job = COVERAGE_JOB.search(ci)
    if not job:
        found.append(f"{CI}: no source-coverage job after hardware-free checking --parts")
    elif sorted(job.group(1).split(",")) != sorted(parts):
        found.append(f"{CI}: source-coverage checks parts {job.group(1)}, the matrix has {parts}")
    if FIXTURE_STATIC_APK in ci:
        found.append(f"{CI}: use the full rootfs fixture preflight in every part")
    if FIXTURE_APKS in ci and not 0 <= ci.find(FIXTURE_APKS) < ci.find("sudo apt-get update"):
        found.append(f"{CI}: {FIXTURE_APKS} must precede toolchain setup")
    stamp = ci.find(CHECKS_START)
    for needle in SETUP_STEPS:
        if not 0 <= ci.find(needle) < stamp:
            found.append(f"{CI}: setup (`{needle}`) must precede the checks-start stamp")
    for needle in CHECK_STEPS:
        if not 0 <= stamp < ci.find(needle):
            found.append(f"{CI}: the checks-start stamp must precede `{needle}`")
    places = [ci.find(needle) for needle in APT_ORDER]
    if -1 in places or places != sorted(places):
        found.append(f"{CI}: the package cache steps must be, in order: {', '.join(APT_ORDER)}")
    if APT_SAVE not in ci:
        found.append(f"{CI}: main alone must save the package cache (no step text {APT_SAVE!r})")
    if FIXTURE_CACHE_ENV not in ci:
        found.append(f"{CI}: the job does not name the fixture cache (`{FIXTURE_CACHE_ENV.strip()}`)")
    places = [ci.find(needle) for needle in FIXTURE_CACHE_ORDER]
    for needle, place in zip(FIXTURE_CACHE_ORDER, places):
        if place < 0:
            found.append(f"{CI}: no fixture cache step text {needle!r}")
    if -1 not in places and places != sorted(places):
        found.append(f"{CI}: the fixture cache must be keyed, restored, fetched, then saved")
    places = [ci.find(needle) for needle in SWITCH_CACHE_ORDER]
    for needle, place in zip(SWITCH_CACHE_ORDER, places):
        if place < 0:
            found.append(f"{CI}: no OCaml switch cache step text {needle!r}")
    if -1 not in places and places != sorted(places):
        found.append(f"{CI}: the OCaml switch cache must be restored after setup-ocaml, "
                     "filled by the install, then saved")
    found += tool_problems(ci, {p: part_lanes.get(p, []) for p in parts})
    return found


def swap(text, old, new):
    assert old in text, f"control text {old!r} not found"
    return new.join(text.split(old))


def controls(makefile, ci, part_lanes, qemu_lanes):
    cases = CaseCount()
    # A propagated job setting is an argument, never another lane. Keep
    # accepting the older command shape as well as the explicit assignment.
    legacy = makefile.replace(' MODELCHECK_JOBS="$${MODELCHECK_JOBS}"', "")
    assert not problems(legacy, ci, part_lanes, qemu_lanes)
    cases.note()
    malformed = makefile.replace(' MODELCHECK_JOBS="$${MODELCHECK_JOBS}"',
                                 ' MODELCHECK_JOBS="unrecognised"', 1)
    assert malformed != makefile
    assert problems(malformed, ci, part_lanes, qemu_lanes)
    cases.note()
    race = part_lanes["race"]
    moved = dict(part_lanes, qemu=part_lanes["qemu"] + race[:1])
    dropped = dict(part_lanes, race=race[1:])
    failing = {
        "part missing from matrix": (makefile, swap(ci, "[lang, models, debug, qemu, racelong, race]",
                                                    "[lang, models, debug, qemu, racelong]"), part_lanes),
        "lane list drops a part": (swap(
            makefile, "$(CICHECK_PART_RACELONG) $(CICHECK_PART_RACE)\n", "$(CICHECK_PART_RACELONG)\n"),
            ci, part_lanes),
        "target missing": (swap(makefile, " cicheck-race:\n", ":\n"), ci, part_lanes),
        "one serial run": (makefile, swap(ci, RUN, "make cicheck"), part_lanes),
        "source coverage not uploaded": (makefile, swap(ci, COVERAGE_UPLOAD, "path: x"), part_lanes),
        "source coverage drops a part": (makefile, swap(
            ci, "--parts lang,models,debug,qemu,racelong,race", "--parts lang,models,debug,qemu,racelong"),
            part_lanes),
        "source coverage before the parts": (makefile, swap(
            ci, "    needs: hardware-free\n", ""), part_lanes),
        "budget step removed": (makefile, swap(ci, BUDGET, "true"), part_lanes),
        "checks start not recorded": (makefile, swap(ci, CHECKS_START, "true"), part_lanes),
        "checks counted as setup": (makefile, swap(swap(
            ci, CHECKS_START, "true"), "make cicheck-${{ matrix.part }}\n",
            "make cicheck-${{ matrix.part }}\n          " + CHECKS_START + "\n"), part_lanes),
        "setup counted as checks": (makefile, swap(swap(
            ci, CHECKS_START, "true"), 'run: echo "CI_JOB_START=$(date +%s)" >> "$GITHUB_ENV"',
            'run: echo "CI_JOB_START=$(date +%s)" >> "$GITHUB_ENV" && ' + CHECKS_START), part_lanes),
        "cached packages not verified": (makefile, swap(
            ci, "sudo python3 scripts/ci_apt_cache.py admit", "sudo cp"), part_lanes),
        "cached packages verified against an old index": (makefile, swap(swap(
            ci, "            retry sudo apt-get update\n", ""),
            "            retry sudo apt-get install", "            retry sudo apt-get update\n"
            "            retry sudo apt-get install"), part_lanes),
        "package cache saved by every ref": (makefile, swap(
            ci, APT_SAVE, APT_SAVE.replace(" && github.ref == 'refs/heads/main'", "")), part_lanes),
        "evidence on failure only": (makefile, swap(ci, "failure() || cancelled()",
                                                    "failure()"), part_lanes),
        "model failure skips remaining lanes": (swap(
            makefile, "modelcheck || model_status=$$?;",
            "modelcheck || exit $$?;"), ci, part_lanes),
        "an image only allbuild builds": (swap(swap(
            makefile, "riscv32-roots-compile amd64-entry-image\n",
            "riscv32-roots-compile\n"), "linuxbuild kernelbuild \\\n",
            "linuxbuild kernelbuild amd64-entry-image \\\n"), ci, part_lanes),
        "a new allbuild goal": (swap(
            makefile, "linuxbuild kernelbuild \\\n",
            "linuxbuild kernelbuild other-image \\\n"), ci, part_lanes),
        "prebuild drops the kernels": (swap(
            makefile, "\n_allcheck-prebuild-kernel: _kernelbuild-images ",
            "\n_allcheck-prebuild-kernel: "), ci, part_lanes),
        "prebuild drops linux_user": (swap(
            makefile, PREBUILD_RECIPE,
            "\t@$(KERNEL_BUILD_LOCK_RUN) $(MAKE) _allcheck-prebuild-kernel\n"),
            ci, part_lanes),
        "lane in two parts": (makefile, ci, moved),
        "lane in no part": (makefile, ci, dropped),
        "herd7 built for every part": (makefile, swap(
            ci, "cache-hit != 'true' && matrix.part == 'models'",
            "cache-hit != 'true'"), part_lanes),
        "herd7 restored for qemu": (makefile, swap(
            ci, "        if: matrix.part == 'models'\n        uses: actions/cache@v4",
            "        if: matrix.part != 'lang'\n        uses: actions/cache@v4"), part_lanes),
        "java for lang": (makefile, swap(
            ci, "        if: matrix.part != 'lang'\n        uses: actions/setup-java@",
            "        uses: actions/setup-java@"), part_lanes),
        "java missing for a QEMU part": (makefile, swap(
            ci, "        if: matrix.part != 'lang'\n        uses: actions/setup-java@",
            "        if: matrix.part == 'models'\n        uses: actions/setup-java@"), part_lanes),
        "rootfs fixtures omitted for lang": (makefile, swap(
            ci, "Fetch pinned rootfs fixtures\n",
            "Fetch pinned rootfs fixtures\n        if: matrix.part != 'lang'\n"), part_lanes),
        "only static fixture for lang": (makefile, swap(
            ci, "      - name: Fetch pinned rootfs fixtures\n",
            "      - name: Fetch pinned BusyBox static fixture\n"
            "        if: matrix.part == 'lang'\n"
            f"        run: {FIXTURE_STATIC_APK}\n\n"
            "      - name: Fetch pinned rootfs fixtures\n"
            "        if: matrix.part != 'lang'\n"), part_lanes),
        "fixture cache not restored": (makefile, swap(
            ci, FIXTURE_CACHE_ORDER[3], ""), part_lanes),
        "fixture cache restored after the fetch": (makefile, swap(swap(
            ci, FIXTURE_CACHE_ORDER[3], ""), FIXTURE_APKS + "\n",
            FIXTURE_APKS + "\n" + FIXTURE_CACHE_ORDER[3]), part_lanes),
        "fixture cache not saved": (makefile, swap(
            ci, FIXTURE_CACHE_ORDER[5], ""), part_lanes),
        "fixture cache keyed on the whole Makefile": (makefile, swap(
            ci, FIXTURE_CACHE_ORDER[1], "key=fixture-apks-$(sha256sum Makefile)"), part_lanes),
        "fixture cache saved after a failed fetch": (makefile, swap(
            ci, "if: steps.fixture-cache.outputs.cache-hit != 'true'\n",
            "if: always() && steps.fixture-cache.outputs.cache-hit != 'true'\n"), part_lanes),
        "switch cache not restored": (makefile, swap(
            ci, SWITCH_CACHE_ORDER[4], ""), part_lanes),
        "switch cache restored before setup-ocaml": (makefile, swap(swap(
            ci, SWITCH_CACHE_ORDER[4], ""), "      - uses: ocaml/setup-ocaml@",
            SWITCH_CACHE_ORDER[4] + "      - uses: ocaml/setup-ocaml@"), part_lanes),
        "setup-ocaml left to pin": (makefile, swap(ci, SWITCH_CACHE_ORDER[1], ""), part_lanes),
        "switch cache key without takibi.opam": (makefile, swap(
            ci, "$(sha256sum takibi.opam | cut -c1-32)", "x"), part_lanes),
        "switch cache saved by every ref": (makefile, swap(
            ci, " && github.ref == 'refs/heads/main'\n", "\n"), part_lanes),
        "fetch_pinned not told of the cache": (makefile, swap(
            ci, FIXTURE_CACHE_ENV, ""), part_lanes),
        "extra static preflight": (makefile, swap(
            ci, "      - name: Fetch pinned rootfs fixtures\n",
            f"      - name: Fetch pinned BusyBox static fixture\n        run: {FIXTURE_STATIC_APK}\n\n"
            "      - name: Fetch pinned rootfs fixtures\n"), part_lanes),
        "duplicate full fixture preflight": (makefile, swap(
            ci, "      - name: Fetch pinned rootfs fixtures\n",
            f"      - name: Extra rootfs fetch\n        run: {FIXTURE_APKS}\n\n"
            "      - name: Fetch pinned rootfs fixtures\n"), part_lanes),
        "rootfs fixture download removed": (makefile, swap(ci, FIXTURE_APKS, "true"), part_lanes),
        "kernel fixture download after setup": (makefile, swap(
            ci, "      - name: Fetch pinned rootfs fixtures",
            "      - name: Premature toolchain setup\n"
            "        run: sudo apt-get update\n\n"
            "      - name: Fetch pinned rootfs fixtures"), part_lanes),
        "kernel images for models": (makefile, swap(
            ci, "if: matrix.part == 'qemu' || matrix.part == 'debug' || matrix.part == 'racelong' || matrix.part == 'race'",
            "if: matrix.part != 'lang'"), part_lanes),
        "unreadable condition": (makefile, swap(
            ci, "if: matrix.part == 'qemu' || matrix.part == 'debug' || matrix.part == 'racelong' || matrix.part == 'race'",
            "if: startsWith(matrix.part, 'q')"), part_lanes),
    }
    for name, (mk, yml, lanes) in failing.items():
        assert (mk, yml, lanes) != (makefile, ci, part_lanes), f"control {name} changed nothing"
        cases.note()
        assert problems(mk, yml, lanes, qemu_lanes), name
    return cases.ran


def executable_controls(ci, sources):
    cases = CaseCount()
    assert not executable_problems(ci, sources)
    cases.note()
    failing = {
        "openocd dropped from apt": (swap(ci, "python3-serial openocd", "python3-serial"),
                                     sources),
        "unclassified tool": (ci, dict(sources, planted='subprocess.run(["frobnicate", "-v"])')),
        "unclassified which": (ci, dict(sources, planted='shutil.which("frobnicate")')),
        "unclassified loop": (ci, dict(sources, planted=(
            'for exe in ("frobnicate", "bash"):\n    if shutil.which(exe) is None:'))),
        "unclassified shell probe": (ci, dict(sources, planted="command -v frobnicate")),
        "apt list unreadable": (swap(ci, "apt-get install -y", "apt-get satisfy -y"), sources),
    }
    for name, (yml, src) in failing.items():
        cases.note()
        assert executable_problems(yml, src), name
    return cases.ran


def main():
    makefile, ci = MAKEFILE.read_text(), CI.read_text()
    parts = [p.lower() for p in PART_DEF.findall(makefile)]
    values = expand([f"CICHECK_PART_{p.upper()}" for p in parts] + ["KERNELCHECK_QEMU_LANES"])
    part_lanes = {p: values[f"CICHECK_PART_{p.upper()}"] for p in parts}
    qemu_lanes = values["KERNELCHECK_QEMU_LANES"]
    sources = script_sources()
    found = problems(makefile, ci, part_lanes, qemu_lanes) + \
        executable_problems(ci, sources)
    for problem in found:
        print(f"FAIL ci-parts: {problem}")
    if found:
        return 1
    ran = controls(makefile, ci, part_lanes, qemu_lanes) + \
        executable_controls(ci, sources)
    lanes = sum(len(v) for v in part_lanes.values())
    report_pass("ci-parts", f"{len(parts)} CI parts hold {lanes} lanes, each exactly once, "
                f"check their time budget and set up only the {len(TOOLS)} tools their lanes "
                f"use, and the apt list covers the {len(probed_executables(sources))} "
                f"executables the scripts name; {ran} drift shapes are refused",
                parts=len(parts), lanes=lanes, controls=ran)
    return 0


if __name__ == "__main__":
    sys.exit(main())
