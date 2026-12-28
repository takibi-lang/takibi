#!/usr/bin/env python3
"""Inventory explicit trusted boundaries in the maintained kernel build.

The source set comes from depfiles emitted by successful builds.
This is an audit aid, not a proof: TRUSTED_BASE.md records the assumptions that
cannot be counted.

`--check-raw-deref TARGET AUDIT DEPFILE [--lower]` is the one gate in here
(GitHub issue #639, #637 stage 0). It holds a kernel build's raw-pointer
dereference sites, which the compiler lists with --facts rawderef.tsv, to
the per-file budget in scripts/raw_deref_budget.tsv, and is run by the rules
that compile each kernel or standalone EL0 object. A ratchet: a file with no row, over its row or
UNDER its row fails, so the number only moves down by an edit made on purpose.
"""

import argparse
import re
import sys
from collections import defaultdict
from pathlib import Path

import trust_class
from pass_line import report_pass
from source_scan import kernel_tree

REPO_ROOT = Path(__file__).resolve().parent.parent
KERNEL_DIR = REPO_ROOT / "kernel"
ATOMIC_CATEGORY = "raw atomic operation"
# The raw intrinsics, read from the compiler's own inventory (GitHub issue
# #613 slice 4: a hand-written copy went stale). Which files may call one is
# the compiler's --confine-raw-authority mint list (#989), not this script.
ATOMIC_SPEC = REPO_ROOT / "lib/atomic_spec.ml"


def atomic_intrinsics() -> list:
    text = ATOMIC_SPEC.read_text(encoding="ascii")
    body = text[text.index("let all = ["):]
    body = body[:body.index("]\n")]
    return re.findall(r'name = "(atomic_\w+)"', body)


ATOMIC_NAMES = atomic_intrinsics()
if len(ATOMIC_NAMES) < 8 or "atomic_compare_swap_acq_rel" not in ATOMIC_NAMES:
    sys.exit(f"error: lib/atomic_spec.ml's intrinsic list was not read (found {ATOMIC_NAMES!r})")
ATOMIC_RE = re.compile(r"\b(?:" + "|".join(ATOMIC_NAMES) + r")\b")


def read_depfile_sources(depfile: Path) -> list[str]:
    if not depfile.exists():
        sys.exit(f"error: {depfile} does not exist -- run `make kernelbuild` first")
    # The first rule line is the compiled `use` closure; the policy inputs
    # (device semantics, raw mint, execution model) follow on a line of
    # their own (GitHub issue #1214) and are not compiled sources.
    text = depfile.read_text().replace("\\\n", " ").split("\n", 1)[0]
    _, _, prereqs = text.partition(":")
    return sorted(set(p for p in prereqs.split() if p.endswith(".tkb")))


RAW_DEREF_BUDGET = Path(__file__).resolve().parent / "raw_deref_budget.tsv"


def read_raw_deref_budget(path: Path) -> dict[str, tuple[int, int, str]]:
    """file -> (plain, io, reason), from the tab separated budget."""
    rows = {}
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split("\t")
        if len(fields) != 4 or not fields[3].strip():
            sys.exit(f"error: {path.name}:{number}: a row is file, plain, io "
                     "and a reason, tab separated")
        if fields[0] in rows:
            sys.exit(f"error: {path.name}:{number}: {fields[0]} appears twice")
        rows[fields[0]] = (int(fields[1]), int(fields[2]), fields[3])
    return rows


def read_raw_deref_audit(path: Path) -> dict[str, list[int]]:
    """file -> [plain, io] counts, from --facts rawderef.tsv's output."""
    lines = path.read_text().splitlines()
    if not lines or lines[0].split("\t")[:6] != [
            "file", "line", "column", "function", "form", "pointer"]:
        sys.exit(f"error: {path} is not a raw-deref audit")
    counts: dict[str, list[int]] = defaultdict(lambda: [0, 0])
    for line in lines[1:]:
        fields = line.split("\t")
        counts[fields[0]][1 if fields[5] == "io" else 0] += 1
    return dict(counts)


def raw_deref_problems(audit: dict[str, list[int]],
                       budget: dict[str, tuple[int, int, str]],
                       compiled: set[str], exists) -> list[str]:
    """Everything the ratchet refuses; `compiled` is this target's files."""
    problems = []
    for name in sorted(audit):
        plain, io = audit[name]
        if name not in budget:
            problems.append(
                f"{name}: {plain} plain and {io} io raw-pointer dereference "
                "site(s) and no row in scripts/raw_deref_budget.tsv; a new "
                "file that dereferences a raw pointer is declared there, "
                "with its reason")
    for name, (want_plain, want_io, _) in sorted(budget.items()):
        if not exists(name):
            problems.append(f"{name}: has a row and no longer exists; "
                            "delete the row")
        elif want_plain == 0 and want_io == 0:
            problems.append(f"{name}: a row of zero; delete the row")
        if name not in compiled:
            continue
        plain, io = audit.get(name, [0, 0])
        for kind, have, want in (("plain", plain, want_plain),
                                 ("io", io, want_io)):
            if have > want:
                problems.append(
                    f"{name}: {have} {kind} dereference site(s), over its "
                    f"budget of {want}; a new dereference is a decision, "
                    "made in the budget with a reason")
            elif have < want:
                problems.append(
                    f"{name}: {have} {kind} dereference site(s), under its "
                    f"budget of {want}; lower the row (`--lower` does it) so "
                    "the count cannot climb back unnoticed")
    return problems


def lower_raw_deref_budget(path: Path, audit: dict[str, list[int]],
                           compiled: set[str]) -> list[str]:
    """Lower every row of a compiled file to what it now has; never raise."""
    changed = []
    out = []
    for line in path.read_text().splitlines():
        fields = line.split("\t")
        if line.startswith("#") or len(fields) != 4 or fields[0] not in compiled:
            out.append(line)
            continue
        plain, io = audit.get(fields[0], [0, 0])
        want_plain, want_io = int(fields[1]), int(fields[2])
        new_plain, new_io = min(plain, want_plain), min(io, want_io)
        if (new_plain, new_io) != (want_plain, want_io):
            changed.append(f"{fields[0]}: {want_plain}/{want_io} -> "
                           f"{new_plain}/{new_io}")
        if (new_plain, new_io) == (0, 0):
            continue  # a zero row is deleted
        out.append("\t".join([fields[0], str(new_plain), str(new_io), fields[3]]))
    path.write_text("\n".join(out) + "\n")
    return changed


def check_raw_deref_main(args: list[str]) -> int:
    lower = "--lower" in args
    args = [arg for arg in args if arg != "--lower"]
    if len(args) != 3 or args[0] not in ("qemu", "rpi5", "el0", "amd64"):
        sys.exit("usage: measure_trusted_base.py --check-raw-deref "
                 "qemu|rpi5|el0|amd64 AUDIT DEPFILE [--lower]")
    target, audit_path, depfile = args[0], Path(args[1]), Path(args[2])
    audit = read_raw_deref_audit(audit_path)
    budget = read_raw_deref_budget(RAW_DEREF_BUDGET)
    compiled = {
        Path(name).relative_to(REPO_ROOT).as_posix()
        if Path(name).is_absolute() else name
        for name in read_depfile_sources(depfile)}
    if lower:
        for line in lower_raw_deref_budget(RAW_DEREF_BUDGET, audit, compiled):
            print(f"lowered {line}")
        return 0
    problems = raw_deref_problems(
        audit, budget, compiled,
        # The compiler's built-in definitions (#672) are not a file on disk;
        # their row names them by the file name the compiler gives them.
        # So are a protocol's generated owners (#720).
        lambda name: name.startswith("<builtin ") or name.startswith("<protocol ")
        or (REPO_ROOT / name).exists())
    for problem in problems:
        print(f"ERROR raw-deref-ratchet: {problem}")
    if problems:
        print(f"FAIL raw-deref-ratchet: {len(problems)} problem(s) in the "
              f"{target} build's raw-pointer dereferences")
        return 1
    report_pass(
        "raw-deref-ratchet",
        f"{target}: {sum(a[0] for a in audit.values())} plain and "
        f"{sum(a[1] for a in audit.values())} io dereference site(s) in "
        f"{len(audit)} file(s), checked across {len(compiled)} compiled source(s), "
        f"each equal to its recorded budget",
        files=len(compiled))
    return 0


def count_lines(paths: list[Path]) -> int:
    return sum(len(path.read_text().splitlines()) for path in paths)


def code_tokens(text: str) -> list[tuple[str, int, int]]:
    """Return code tokens while skipping lexer-equivalent comments/literals."""
    tokens = []
    i = 0
    while i < len(text):
        ch = text[i]
        nxt = text[i + 1] if i + 1 < len(text) else ""
        if ch.isspace():
            i += 1
        elif ch == "/" and nxt == "/":
            newline = text.find("\n", i + 2)
            i = len(text) if newline < 0 else newline + 1
        elif ch == "/" and nxt == "*":
            end = text.find("*/", i + 2)
            i = len(text) if end < 0 else end + 2
        elif ch in {'"', "'"}:
            start = i
            quote = ch
            i += 1
            while i < len(text):
                if text[i] == "\\":
                    i = min(i + 2, len(text))
                elif text[i] == quote:
                    i += 1
                    break
                else:
                    i += 1
            tokens.append(("literal", start, i))
        elif ch.isalpha() or ch == "_":
            start = i
            i += 1
            while i < len(text) and (text[i].isalnum() or text[i] == "_"):
                i += 1
            tokens.append((text[start:i], start, i))
        else:
            tokens.append((ch, i, i + 1))
            i += 1
    return tokens


def unsafe_blocks(path: Path) -> list[tuple[int, str]]:
    """Return real unsafe-block line/body pairs from one lexical token pass."""
    text = path.read_text()
    tokens = code_tokens(text)
    result = []
    for index, (token, start, _) in enumerate(tokens):
        if token != "unsafe" or index + 1 >= len(tokens):
            continue
        if tokens[index + 1][0] != "{":
            continue
        depth = 0
        for closing in range(index + 1, len(tokens)):
            current = tokens[closing][0]
            if current == "{":
                depth += 1
            elif current == "}":
                depth -= 1
                if depth == 0:
                    end = tokens[closing][2]
                    result.append((text.count("\n", 0, start) + 1,
                                   text[start:end]))
                    break
        else:
            sys.exit(f"error: unterminated unsafe block in {path}")
    return result


def classify_unsafe(body: str) -> str:
    if ATOMIC_RE.search(body):
        return ATOMIC_CATEGORY
    if re.search(r"\bas\s+\*io\b", body):
        return "MMIO pointer construction/access"
    if re.search(r"\bas\s+\*", body):
        return "raw memory pointer/cast"
    if "[" in body:
        return "unchecked indexing/slice operation"
    return "unclassified"


def classify_raw_pointer_casts(paths: list[Path]) -> dict[str, int]:
    counts = {"total": 0, "device": 0, "string": 0, "memory": 0}
    for path in paths:
        text = path.read_text()
        for match in re.finditer(r"\bas\s+\*", text):
            counts["total"] += 1
            if text[match.end():match.end() + 3] == "io ":
                counts["device"] += 1
            elif text[:match.start()].rstrip().endswith('"'):
                counts["string"] += 1
            else:
                counts["memory"] += 1
    return counts


def classify_assembly() -> dict[str, list[Path]]:
    result = {"production handwritten": [], "generated": [], "fixture": []}
    paths = sorted(list(kernel_tree(KERNEL_DIR.parent, "*.S")) + list(kernel_tree(KERNEL_DIR.parent, "*.inc")))
    for path in paths:
        relative = path.relative_to(KERNEL_DIR)
        if "test" in relative.parts or "tests" in relative.parts:
            kind = "fixture"
        elif "GENERATED" in path.read_text()[:512]:
            kind = "generated"
        else:
            kind = "production handwritten"
        result[kind].append(path)
    return result


def count_pattern(paths: list[Path], pattern: str) -> int:
    regex = re.compile(pattern)
    return sum(len(regex.findall(path.read_text())) for path in paths)


RAW_POINTER_TYPE_PATTERN = r"(?::|->)\s*\*(?!io\b)\w"
EXTERN_PATTERN = r"\bextern\s+(?:fn|symbol)\b"
DMA_PATTERN = (r"\b(?:dma_prepare_tx|dma_prepare_rx|dma_finish_rx|dma_publish"
               r"|dma_consume)\s*\(")
UNSAFE_CATEGORIES = (
    ATOMIC_CATEGORY, "MMIO pointer construction/access",
    "raw memory pointer/cast", "unchecked indexing/slice operation",
    "unclassified",
)
CLASSES = (trust_class.PRODUCTION, trust_class.KERNEL_TEST, trust_class.EL0_TEST)
IMAGE_OBJECTS = ("main.o.facts", "main.debug.o.facts", "main-production.o.facts")


def build_depfiles(build: Path = KERNEL_DIR / "build") -> tuple[list[Path], list[Path]]:
    """(kernel image depfiles, every other kernel object's depfile)."""
    for required in ("rpi5/main.o.facts", "qemu/main.o.facts",
                     "amd64/main.o.facts", "rpi5/user_payload_tkb.o.facts"):
        if not (build / required / "deps.d").exists():
            sys.exit(f"error: {build / required}/deps.d does not exist -- "
                     "run `make kernelbuild` first")
    images, others = [], []
    for platform in ("rpi5", "qemu", "amd64"):
        for depfile in sorted((build / platform).glob("*.o.facts/deps.d")):
            kind = images if depfile.parent.name in IMAGE_OBJECTS else others
            kind.append(depfile)
    return images, others


def class_sources(images: list[Path], others: list[Path],
                  table: "trust_class.Table",
                  exists=lambda name: (REPO_ROOT / name).exists()) -> tuple[dict[str, list[str]], list[str]]:
    """Each class's compiled sources, and what the classification refuses."""
    image_sources = set().union(*(read_depfile_sources(d) for d in images))
    every = image_sources.union(*(read_depfile_sources(d) for d in others))
    by_class: dict[str, list[str]] = {name: [] for name in CLASSES}
    for name in sorted(every):
        by_class[trust_class.classify(name, table, image_sources)].append(name)
    problems = [
        f"{name}: linked into a kernel image and named like test machinery, "
        "with no test or production row in scripts/trust_class.tsv"
        for name in trust_class.unnamed_test_files(table, image_sources)]
    edges = trust_class.use_edges()
    for depfile in images:
        callgraph = depfile.parent / "callgraph.tsv"
        if callgraph.exists():
            edges |= trust_class.call_edges(callgraph)
    problems += trust_class.table_problems(
        table, {e for e in edges if e[0] in image_sources}, exists)
    problems += [
        f"{name}: a test row, but no kernel image compiles it; delete the row "
        "(a file outside every image is el0-test from the depfiles)"
        for name in sorted(table.test) if name not in image_sources]
    return by_class, problems


def measure(paths: list[Path]) -> dict:
    blocks: dict[str, int] = defaultdict(int)
    lines: dict[str, int] = defaultdict(int)
    for path in paths:
        for _, body in unsafe_blocks(path):
            category = classify_unsafe(body)
            blocks[category] += 1
            lines[category] += body.count("\n") + 1
    return {
        "files": len(paths), "lines": count_lines(paths),
        "blocks": blocks, "block_lines": lines,
        "casts": classify_raw_pointer_casts(paths),
        "raw_types": count_pattern(paths, RAW_POINTER_TYPE_PATTERN),
        "externs": count_pattern(paths, EXTERN_PATTERN),
        "dma": count_pattern(paths, DMA_PATTERN),
    }


# GitHub issue #1696, maintainer D73 (c): a string literal is already *u8,
# NUL-terminated by the compiler, so a cast `"..." as *u8` only hides where a
# string leaves the checked forms. The production images reached zero; a
# name that is not a literal travels as []const u8 (log.tkb's uart_write).
# `as *u8 as T` (an EL0 syscall argument) is not this cast.
STRING_CAST_RE = re.compile(r'(?<![A-Za-z0-9_])"(?:\\.|[^"\\])*"\s*as\s*\*u8\b(?!\s*as\b)')


def string_casts(text: str) -> list[int]:
    """Line numbers of each string-literal cast to *u8 outside comments."""
    from source_scan import code_only
    code = code_only(text)
    return [code.count("\n", 0, match.start()) + 1
            for match in STRING_CAST_RE.finditer(code)]


def check_string_casts_main(args: list[str]) -> int:
    if len(args) != 2 or args[0] not in ("qemu", "rpi5", "amd64"):
        sys.exit("usage: measure_trusted_base.py --check-string-casts "
                 "qemu|rpi5|amd64 PRODUCTION_DEPFILE")
    target, depfile = args[0], Path(args[1])
    compiled = sorted(
        Path(name).relative_to(REPO_ROOT).as_posix()
        if Path(name).is_absolute() else name
        for name in read_depfile_sources(depfile))
    if not compiled:
        print(f"FAIL string-casts: {depfile} names no source; nothing was examined")
        return 1
    found = [f"{name}:{line}" for name in compiled
             for line in string_casts((REPO_ROOT / name).read_text())]
    for site in found:
        print(f"ERROR string-casts: {site}: a string literal cast to *u8; a "
              "literal already is one (drop the cast), and a name that is not "
              "a literal is []const u8 (#1696)")
    if found:
        print(f"FAIL string-casts: {len(found)} in the {target} production image")
        return 1
    report_pass("string-casts",
                f"{target} production: no string literal cast to *u8 in "
                f"{len(compiled)} compiled source(s)", files=len(compiled))
    return 0


def main() -> None:
    if len(sys.argv) > 1 and sys.argv[1] == "--check-raw-deref":
        sys.exit(check_raw_deref_main(sys.argv[2:]))
    if len(sys.argv) > 1 and sys.argv[1] == "--check-string-casts":
        sys.exit(check_string_casts_main(sys.argv[2:]))
    parser = argparse.ArgumentParser()
    parser.add_argument("--verbose", action="store_true",
                        help="list each class's sources and unsafe-site classifications")
    args = parser.parse_args()

    images, others = build_depfiles()
    table, problems = trust_class.read_table()
    by_class, more = class_sources(images, others, table)
    problems += more
    for problem in problems:
        print(f"ERROR trust-class: {problem}")
    if problems:
        sys.exit(f"FAIL trust-class: {len(problems)} problem(s) classifying "
                 "the build's sources")
    paths = {c: [REPO_ROOT / n for n in by_class[c]] for c in CLASSES}
    all_paths = [p for c in CLASSES for p in paths[c]]
    outside = sorted(set(kernel_tree(KERNEL_DIR.parent, "*.tkb")) - set(all_paths))
    stats = {c: measure(paths[c]) for c in CLASSES}
    stats["total"] = measure(all_paths)
    import trusted_modules  # it imports this module
    listed_names = set(trusted_modules.read_table()[0])
    for c in CLASSES:
        stats[c]["listed"] = len(listed_names & set(by_class[c]))
    stats["total"]["listed"] = sum(stats[c]["listed"] for c in CLASSES)
    columns = CLASSES + ("total",)

    def row(label: str, value) -> None:
        print(f"  {label:40}" + "".join(f"{value(stats[c]):>13}" for c in columns))

    print("Takibi trusted-boundary inventory")
    print("=================================")
    print("Trust classes (scripts/trust_class.py, GitHub issue #1621): production")
    print("and kernel-test are linked into a kernel image, so both are inside the")
    print("trusted base; el0-test is compiled only into EL0 test programs and")
    print("fixture kernels.")
    print(f"  {'':40}" + "".join(f"{c:>13}" for c in columns))
    row("source files", lambda s: s["files"])
    row("source lines", lambda s: s["lines"])
    print("Explicit unsafe blocks (primary syntactic rationale)")
    for category in UNSAFE_CATEGORIES:
        row(category, lambda s, c=category: s["blocks"][c])
    row("total blocks", lambda s: sum(s["blocks"].values()))
    row("total lines inside blocks", lambda s: sum(s["block_lines"].values()))
    print("Other explicit source boundaries")
    row("raw pointer casts", lambda s: s["casts"]["total"])
    row("  memory / MMIO / string",
        lambda s: "{memory}/{device}/{string}".format(**s["casts"]))
    row("plain raw pointer types (: *T, -> *T)", lambda s: s["raw_types"])
    row("extern function/symbol declarations", lambda s: s["externs"])
    row("DMA/cache builtin operations", lambda s: s["dma"])
    atomic_files = {path for path in all_paths for _, body in unsafe_blocks(path)
                    if classify_unsafe(body) == ATOMIC_CATEGORY}
    print(f"  atomic ordering files (mint-listed, #989): {len(atomic_files)}")
    # The only files that may hold the three counts above (#1622); the
    # fast gate's check_trusted_modules.py holds each row to its file.
    row("trusted modules (scripts/trusted_modules.tsv)",
        lambda s: s["listed"])
    print("Checked kernel source coverage (depfiles)")
    for depfile in images + others:
        print(f"  {depfile.parent.relative_to(KERNEL_DIR / 'build').as_posix():44}: "
              f"{len(read_depfile_sources(depfile))} files")
    print(f"  outside every build: {len(outside)} kernel .tkb files")

    assembly = classify_assembly()
    print("Assembly boundary")
    for category in ("production handwritten", "generated", "fixture"):
        found = assembly[category]
        print(f"  {category:24}: {len(found)} files, {count_lines(found)} lines")

    if args.verbose:
        for c in CLASSES:
            print(f"\n{c} sources")
            for name in by_class[c]:
                print(f"  {name}")
        print("\nKernel .tkb files outside every build")
        for path in outside:
            print(f"  {path.relative_to(REPO_ROOT)}")
        print("\nUnsafe-site classifications")
        for path in all_paths:
            for line, body in unsafe_blocks(path):
                print(f"  {classify_unsafe(body)}: "
                      f"{path.relative_to(REPO_ROOT)}:{line}")


if __name__ == "__main__":
    main()
