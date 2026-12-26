#!/usr/bin/env python3
"""Which RISC-V tier a diff requires (GitHub issue #1556).

Maintainer decision on #1556 (2026-12-09): an RTL change (hardware.lock moves
to another takibi-hardware commit) runs the full set -- Verilator RTL run,
FPGA board and QEMU; a Takibi compiler or software change runs only
riscv32 QEMU and the FPGA board. docs/RISCV_TIERS.md maps the change
classes to lanes, their measured cost and the lane cache and budget.

This script only prints the tier and its make targets; `make riscv-tier`
runs them. Neither is wired into an aggregate: placing the lanes is a
maintainer decision (#908, #1556).

(default) --base REV --head REV
    Classify `git diff --name-only BASE...HEAD` (defaults origin/main and
    HEAD) and print one line per class seen, then `tier: <none|software|full>`
    and the lanes that tier requires.

--paths PATH...
    Classify the given repository paths instead of a git diff.

--lanes TIER
    Print only the make targets of TIER, one per line (for make riscv-tier).

--rtl CLONE BASE REV
    GitHub issue #1689: classify a takibi-hardware diff (`git -C CLONE diff
    --name-only BASE REV`) by scripts/rtl_tiers.tsv into `rtl-tier: core`
    or `rtl-tier: peripheral`, one line per path first. The longest
    matching pattern wins and an unlisted path is core.
    scripts/hardware_publish.sh runs its tiers from this line.

--fmax-check BASE_TABLE NEW_TABLE
    GitHub issue #1689: apply rtl_tiers.tsv's fmax rule. Each table has one
    line per seed log and clock, "LOG CLOCK ACHIEVED_MHZ TARGET_MHZ"
    (hardware_publish.sh writes them from takibi-hardware's `make
    fmax-seeds`). A clock is keyed by its design log with the seed<n>
    directory removed and its target, since nextpnr's clock net names
    change with the netlist; two clocks of one design at one target count
    as their slower one. The rule applies to the median over seeds (#1692);
    a new table with fewer seeds than @fmax_seeds is refused. Prints every
    clock's median margin and exits 1 when one breaks the rule.
    Like with like (#1932): a base clock counts only when its table's
    `# oss-cad-suite DATE` and its build's `# pnr-args BUILD ARGS` comments
    equal the new table's; otherwise the clock is judged as new (goal and
    floor). A table without the suite comment (written before #1692) is
    read as the current pinned suite, and a build without pnr-args as
    fmax_seed.sh's default arguments, so either matches whatever the other
    table records.

--fmax-seeds
    Print the seed count rtl_tiers.tsv sets.

--controls
    Planted diffs with a known tier; each must classify to exactly it.

Unlisted paths classify as software, so a new directory errs toward running
QEMU rather than skipping it.
"""
import argparse
import fnmatch
import os
import re
import statistics
import subprocess
import sys

from pass_line import CaseCount, report_pass

TIERS = ("none", "software", "full")

# (class, tier, patterns). First matching class wins for a path; order
# matters only where patterns overlap (the *.md rule is last so a Markdown
# file under kernel/tests/riscv32_bare/ still counts as riscv32 arch code).
CLASSES = (
    ("rtl", "full", (
        "hardware.lock",
        "scripts/fetch_hardware.sh",
        "scripts/hardware_linux_sim.sh",
    )),
    ("riscv32-arch", "software", (
        "kernel/arch/riscv/*",
        "kernel/tests/riscv32_bare/*",
        "kernel/tests/riscv32_kernel/*",
        "scripts/run_riscv32_bare_qemutest.py",
        "scripts/run_riscv32_kernel_qemutest.py",
        "scripts/qemu.sh",
        "scripts/buildcheck_riscv32_compile.py",
        "scripts/riscv32_ptr32_inventory.tsv",
    )),
    ("not-riscv", "none", (
        "kernel/arch/arm64/*",
        "kernel/models/*",
        "linux_user/*",
        "docs/*",
        "img/*",
        ".agents/*",
        ".github/*",
        "*.md",
    )),
    ("compiler", "software", (
        "lib/*",
        "bin/*",
        "dune-project",
        "takibi.opam",
    )),
    ("arch-neutral-kernel", "software", (
        "kernel/*",
    )),
)

LANES = {
    "none": [],
    "software": [
        "riscv32-bare-qemu",
        "riscv32-bare-qemu-controls",
        "riscv32-kernel-qemu",
        "riscv32-kernel-qemu-controls",
        "riscv32-core-qemu",
        "riscv32-core-qemu-controls",
        "fpga-i9-kernel-smoke",
    ],
    # hardware-linux-sim first: it builds the Verilator model the soc lanes use.
    "full": [
        "riscv32-tools-check",
        "riscv32-bare-qemu",
        "riscv32-bare-qemu-controls",
        "riscv32-kernel-qemu",
        "riscv32-kernel-qemu-controls",
        "riscv32-core-qemu",
        "riscv32-core-qemu-controls",
        "hardware-linux-sim",
        "riscv32-bare-soc",
        "riscv32-bare-soc-controls",
        "fpga-i9-kernel-smoke",
        "fpga-hw-ci",
    ],
}


RTL_TIERS = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         "rtl_tiers.tsv")


FMAX_KEYS = ("@fmax_goal_percent", "@fmax_seed_slack_percent",
             "@fmax_floor_percent", "@fmax_seeds")


def rtl_table(path=RTL_TIERS):
    """(patterns [(pattern, class, reason)], {fmax key: percent})."""
    rows, fmax = [], {}
    with open(path) as f:
        for line in f:
            if not line.strip() or line.startswith("#"):
                continue
            parts = line.rstrip("\n").split("\t")
            if len(parts) != 3 or not parts[2]:
                raise SystemExit("rtl_tiers.tsv: not PATTERN CLASS REASON: %r"
                                 % line)
            if parts[0] in FMAX_KEYS:
                fmax[parts[0]] = float(parts[1])
            elif parts[1] in ("core", "peripheral"):
                rows.append(tuple(parts))
            else:
                raise SystemExit("rtl_tiers.tsv: class %r is not core or "
                                 "peripheral" % parts[1])
    missing = [k for k in FMAX_KEYS if k not in fmax]
    if missing:
        raise SystemExit("rtl_tiers.tsv: no %s row" % ", ".join(missing))
    return rows, fmax


SEED_DIR = re.compile(r"/seed(\d+)/")


def fmax_read(path):
    """({(design log, "<target>MHz"): median margin percent}, fewest seeds
    behind any key) from a LOG CLOCK GOT WANT table of seed logs."""
    per_seed = {}
    with open(path) as f:
        for line in f:
            parts = [] if line.startswith("#") else line.split()
            if len(parts) != 4:
                continue
            m = SEED_DIR.search(parts[0])
            log = SEED_DIR.sub("/", parts[0]) if m else parts[0]
            seed = m.group(1) if m else ""
            got, want = float(parts[2]), float(parts[3])
            key = (log, "%gMHz" % want)
            margin = (got / want - 1) * 100
            seeds = per_seed.setdefault(key, {})
            seeds[seed] = min(margin, seeds.get(seed, margin))
    table = {k: statistics.median(v.values()) for k, v in per_seed.items()}
    fewest = min((len(v) for v in per_seed.values()), default=0)
    return table, fewest


def fmax_conf(path):
    """(suite or None, {build dir: nextpnr args}) from a table's
    `# oss-cad-suite` and `# pnr-args` comments (#1692)."""
    suite, args = None, {}
    with open(path) as f:
        for line in f:
            if line.startswith("# oss-cad-suite "):
                suite = line[len("# oss-cad-suite "):].strip()
            elif line.startswith("# pnr-args "):
                rest = line[len("# pnr-args "):].strip().split(None, 1)
                if rest:
                    args[rest[0]] = rest[1] if len(rest) > 1 else ""
    return suite, args


def fmax_comparable(key, base_conf, new_conf):
    """None when base and new built `key` alike, else why not (#1932).
    A missing record is the legacy default and matches anything."""
    build = os.path.dirname(key[0])
    bs, ns = base_conf[0], new_conf[0]
    if bs is not None and ns is not None and bs != ns:
        return "oss-cad-suite %s vs %s" % (bs, ns)
    ba, na = base_conf[1].get(build), new_conf[1].get(build)
    if ba is not None and na is not None and ba != na:
        return "pnr-args '%s' vs '%s'" % (ba, na)
    return None


def fmax_problems(base, new, fmax):
    """Clocks of `new` that break the rule against `base`."""
    goal = fmax["@fmax_goal_percent"]
    slack = fmax["@fmax_seed_slack_percent"]
    floor = fmax["@fmax_floor_percent"]
    problems = []
    for key, margin in sorted(new.items()):
        name = "%s %s %+.1f%%" % (key[0], key[1], margin)
        if margin < floor:
            problems.append("%s is below the %g%% floor" % (name, floor))
        elif key not in base:
            if margin < goal:
                problems.append("%s is a new clock under the %g%% goal"
                                % (name, goal))
        elif margin < goal and margin < base[key] - slack:
            problems.append("%s fell more than %g%% below the base's %+.1f%%"
                            % (name, slack, base[key]))
    return problems


def fmax_check(base_path, new_path):
    _, fmax = rtl_table()
    base, _ = fmax_read(base_path)
    new, fewest = fmax_read(new_path)
    base_conf, new_conf = fmax_conf(base_path), fmax_conf(new_path)
    for key in sorted(set(base) & set(new)):
        why = fmax_comparable(key, base_conf, new_conf)
        if why:
            print("fmax: %s %s base not comparable (%s); judged as new"
                  % (key[0], key[1], why))
            del base[key]
    if not new:
        print("fmax: no clock in %s" % new_path)
        return 1
    if fewest < fmax["@fmax_seeds"]:
        print("fmax: REFUSED a clock in %s has %d seed(s), fewer than %d"
              % (new_path, fewest, fmax["@fmax_seeds"]))
        return 1
    for key, margin in sorted(new.items()):
        was = base.get(key)
        print("fmax: %s %s %+.1f%% (base %s)" % (key[0], key[1], margin,
              "new" if was is None else "%+.1f%%" % was))
    problems = fmax_problems(base, new, fmax)
    for p in problems:
        print("fmax: REFUSED %s" % p)
    return 1 if problems else 0


def rtl_classify(path, rows):
    """(class, pattern or None): the longest matching pattern's class;
    core when none matches."""
    best = None
    for pattern, cls, _ in rows:
        if fnmatch.fnmatchcase(path, pattern) and (
                best is None or len(pattern) > len(best[0])):
            best = (pattern, cls)
    if best is None:
        return "core", None
    return best[1], best[0]


def rtl_tier(paths, rows):
    """core when any path is core or the diff is empty of known paths."""
    if not paths:
        return "core"
    return ("core" if any(rtl_classify(p, rows)[0] == "core" for p in paths)
            else "peripheral")


def rtl_report(clone, base, rev):
    rows, _ = rtl_table()
    out = subprocess.run(["git", "-C", clone, "diff", "--name-only", base, rev],
                         check=True, capture_output=True, text=True).stdout
    paths = [p for p in out.splitlines() if p]
    for p in paths:
        cls, pattern = rtl_classify(p, rows)
        print("%s: %s (%s)" % (cls, p, pattern or "unlisted"))
    print("rtl-tier: %s" % rtl_tier(paths, rows))
    return 0


def classify(path):
    for name, tier, patterns in CLASSES:
        if any(fnmatch.fnmatchcase(path, p) for p in patterns):
            return name, tier
    return "unlisted", "software"


def tier_of(paths):
    """Return (tier, {class: [paths]})."""
    seen, tier = {}, "none"
    for path in paths:
        name, t = classify(path)
        seen.setdefault(name, []).append(path)
        if TIERS.index(t) > TIERS.index(tier):
            tier = t
    return tier, seen


def report(paths):
    tier, seen = tier_of(paths)
    for name in sorted(seen):
        files = seen[name]
        print("%s: %d file(s), e.g. %s" % (name, len(files), files[0]))
    print("tier: %s" % tier)
    for lane in LANES[tier]:
        print("  run: %s" % lane)
    return 0


def controls():
    cases = CaseCount()

    def expect(name, paths, want):
        cases.note()
        got, _ = tier_of(paths)
        if got != want:
            print("FAIL riscv-tier control %s: tier %s, expected %s"
                  % (name, got, want), file=sys.stderr)
            sys.exit(1)

    expect("empty diff", [], "none")
    expect("docs only", ["docs/BUILD_CHECKS.md", "AGENTS.md"], "none")
    expect("arm64 arch only", ["kernel/arch/arm64/mmu.tkb"], "none")
    expect("linux_user only", ["linux_user/tests/foo.tkb"], "none")
    expect("lock bump", ["hardware.lock"], "full")
    expect("lock bump beside docs", ["docs/x.md", "hardware.lock"], "full")
    expect("compiler backend", ["lib/llvm_gen.ml"], "software")
    expect("arch-neutral kernel", ["kernel/mm/frame.tkb"], "software")
    expect("riscv32 arch code", ["kernel/arch/riscv/kernel/trap.tkb"], "software")
    expect("riscv32 bare test markdown",
           ["kernel/tests/riscv32_bare/NOTES.md"], "software")
    expect("unlisted path", ["newdir/thing.c"], "software")
    expect("software and lock", ["lib/llvm_gen.ml", "hardware.lock"], "full")
    # GitHub issue #1689: the RTL publish tiers.
    rows, fmax = rtl_table()

    def expect_rtl(name, paths, want):
        cases.note()
        got = rtl_tier(paths, rows)
        if got != want:
            print("FAIL riscv-tier control %s: rtl tier %s, expected %s"
                  % (name, got, want), file=sys.stderr)
            sys.exit(1)

    expect_rtl("a CPU core diff", ["ip/rv32/src/pipeline.ml"], "core")
    expect_rtl("an unlisted path", ["newblock/src/x.ml"], "core")
    expect_rtl("a peripheral-only diff",
               ["ip/fb/src/fb.ml", "ip/uart/src/tx.ml", "docs/WORKFLOW.md"],
               "peripheral")
    expect_rtl("peripheral beside core", ["ip/fb/src/fb.ml",
                                          "ip/soc/src/cache.ml"], "core")
    expect_rtl("the UART inside ip/soc", ["ip/soc/src/uart16550.ml"],
               "peripheral")
    expect_rtl("a README in the core", ["ip/rv32/README.md"], "core")
    expect_rtl("an empty diff", [], "core")
    # The fmax rule: goal 10, slack 2, floor 0 as rtl_tiers.tsv sets them.
    base = {("soc", "clk"): 8.6, ("fb", "clk"): 0.8, ("wide", "clk"): 299.0}
    for name, new, refused in [
            ("an unchanged margin", {("soc", "clk"): 8.6}, False),
            ("a seed-sized fall", {("soc", "clk"): 7.0}, False),
            ("a fall past the slack", {("soc", "clk"): 6.0}, True),
            ("an existing thin clock that holds", {("fb", "clk"): 0.5}, False),
            ("a fall that stays above the goal", {("wide", "clk"): 280.0}, False),
            ("a clock below its target", {("fb", "clk"): -0.5}, True),
            ("a new clock under the goal", {("new", "clk"): 9.0}, True),
            ("a new clock at the goal", {("new", "clk"): 10.5}, False)]:
        cases.note()
        if bool(fmax_problems(base, new, fmax)) != refused:
            print("FAIL riscv-tier control: fmax %s was %s" % (
                name, "accepted" if refused else "refused"), file=sys.stderr)
            sys.exit(1)
    # #1692: seed logs fold into one key per design and target, renamed
    # clock nets still match, and the value is the median over seeds.
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as t:
        for seed, got in [(1, 51.0), (2, 60.0), (3, 50.5)]:
            t.write("d/build/seed%d/nextpnr.log $glbnet$_%d %s 50.00\n"
                    % (seed, seed, got))
        t.write("d/build/seed1/nextpnr.log other 40.0 50.00\n")
    table, fewest = fmax_read(t.name)
    os.unlink(t.name)
    cases.note()
    want = {("d/build/nextpnr.log", "50MHz"): 1.0}
    if fewest != 3 or {k: round(v, 3) for k, v in table.items()} != want:
        print("FAIL riscv-tier control: fmax seed table read as %r, %d seeds; "
              "expected the median of 2%%, 20%%, 1%% with seed 1 at its "
              "slower clock (-20%%), so 1%%" % (table, fewest), file=sys.stderr)
        sys.exit(1)
    # #1932: only like with like; a missing record matches (legacy).
    k = ("d/build/nextpnr.log", "50MHz")
    for name, bc, nc, ok in [
            ("same suite and args", ("A", {"d/build": "-x"}), ("A", {"d/build": "-x"}), True),
            ("another suite", ("A", {}), ("B", {}), False),
            ("other args", ("A", {"d/build": "-x"}), ("A", {"d/build": "-y"}), False),
            ("other args of another build", ("A", {"e/build": "-x"}), ("A", {"e/build": "-y"}), True),
            ("a legacy base", (None, {}), ("B", {"d/build": "-y"}), True)]:
        cases.note()
        if (fmax_comparable(k, bc, nc) is None) != ok:
            print("FAIL riscv-tier control: fmax base with %s was %s" % (
                name, "excluded" if ok else "compared"), file=sys.stderr)
            sys.exit(1)
    # Every lane a tier names is a make target, so make riscv-tier cannot
    # silently drift from the Makefile.
    makefile = open(os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                 "..", "Makefile")).read()
    for tier, lanes in sorted(LANES.items()):
        for lane in lanes:
            cases.note()
            if not re.search(r"^%s:" % re.escape(lane), makefile, re.M):
                print("FAIL riscv-tier control: %s lane %s is not a make "
                      "target" % (tier, lane), file=sys.stderr)
                sys.exit(1)
    if not set(LANES["software"]) <= set(LANES["full"]):
        print("FAIL riscv-tier control: software lanes not all in full",
              file=sys.stderr)
        sys.exit(1)
    report_pass("riscv-tier-controls",
                "planted diffs classify to their expected tiers, and "
                "planted takibi-hardware diffs to their RTL publish tiers "
                "(a core diff, an unlisted path and an empty diff are core; "
                "peripheral-only is light), and the fmax rule holds a "
                "seed-sized fall, refuses a larger one, a clock below its "
                "target and a new clock under the goal, and compares only base "
                "clocks built with the same suite and nextpnr arguments",
                cases=cases.ran)
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--controls", action="store_true")
    ap.add_argument("--base", default="origin/main")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--paths", nargs="*")
    ap.add_argument("--lanes", choices=TIERS)
    ap.add_argument("--rtl", nargs=3, metavar=("CLONE", "BASE", "REV"))
    ap.add_argument("--fmax-check", nargs=2, metavar=("BASE_TABLE", "NEW_TABLE"))
    ap.add_argument("--fmax-seeds", action="store_true")
    args = ap.parse_args()
    if args.controls:
        return controls()
    if args.rtl:
        return rtl_report(*args.rtl)
    if args.fmax_check:
        return fmax_check(*args.fmax_check)
    if args.fmax_seeds:
        print(int(rtl_table()[1]["@fmax_seeds"]))
        return 0
    if args.lanes:
        print("\n".join(LANES[args.lanes]))
        return 0
    if args.paths is not None:
        return report(args.paths)
    out = subprocess.run(
        ["git", "diff", "--name-only", "%s...%s" % (args.base, args.head)],
        check=True, capture_output=True, text=True).stdout
    return report([p for p in out.splitlines() if p])


if __name__ == "__main__":
    sys.exit(main())
