#!/usr/bin/env python3
"""Compile real kernel overlays to enforce backing-record write authority.

Run after kernelbuild with the built compiler and the QEMU root source list.
Layout emission performs type checking without generating another kernel.
Unlike a copied API fixture, these controls exercise the maintained signatures.
"""

from __future__ import annotations

import argparse
from pathlib import Path

from kernel_compile_flags import kernel_compile_flags
from overlay_jobs import run_overlay_cases
from pass_line import CaseCount, report_pass


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("sources", nargs="+")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    compiler = args.compiler.resolve()
    backing = Path("kernel/mm/address_space.tkb")
    source = (repo / backing).read_text(encoding="ascii")
    cases = [
        ("maintained kernel", backing, "", None),
        ("borrowed evidence", backing, """
private fn backing_exists_control(
        evidence: borrow AddressSpaceBackingExists[slot],
        value: AddressSpaceTables) !{unsafe} {
    address_space_backing_write(evidence, value);
    address_space_backing_write(evidence, value);
}
""", None),
        ("write without evidence", backing, """
private fn backing_exists_control(root: AddressSpaceRoot,
        value: AddressSpaceTables) !{unsafe} {
    address_space_backing_write(root, value);
}
""", ("cannot unify", "AddressSpaceBackingExists", "AddressSpaceRoot")),
        ("allocate without evidence", backing, """
private fn backing_exists_control(root: AddressSpaceRoot)
        -> AddressSpaceAllocateResult {
    return address_space_allocate_root(root);
}
""", ("cannot unify", "AddressSpaceBackingExists", "AddressSpaceRoot")),
        ("foreign evidence constructor", Path(args.sources[-1]), """
private fn backing_exists_control(root: AddressSpaceRoot,
        value: AddressSpaceTables) -> AddressSpaceBackingReady {
    let mut evidence: AddressSpaceBackingExists[0] = { 0, root, value };
    return AddressSpaceBackingReady::Ready(evidence);
}
""", ("private", "AddressSpaceBackingExists")),
    ]
    image = Path("kernel/mm/process_image.tkb")
    cases.extend([
        ("image borrowed evidence", image, """
private fn image_exists_control() {
    let evidence = match process_image_record_ensure(address_space_boot_root()) {
        ProcessImageRecordReady::Missing => { return; }
        ProcessImageRecordReady::Ready(ready) => { ready }
    };
    process_image_set_active_page_count(evidence, 0);
    process_image_set_stack_growth_active(evidence, false);
}
""", None),
        ("foreign image evidence", Path(args.sources[-1]), """
private fn image_exists_control(words: ProcessPoolHandleWords) -> ProcessImageRecordExists[0] {
    let mut evidence: ProcessImageRecordExists[0] = { words };
    return evidence;
}
""", ("private", "ProcessImageRecordExists")),
    ])
    for field, value in [
            ("active_page_count", "0"), ("stack_lowest_leaf_table", "0"),
            ("stack_growth_active", "false"),
            ("stack_low_page", "0"), ("heap_page_count", "0"),
            ("exec_image_installed", "false"), ("exec_image_page_count", "0"),
            ("clone_vm_outstanding", "false")]:
        cases.append((f"image {field} without evidence", image,
                      f"\nprivate fn image_exists_control() {{ process_image_set_{field}({value}); }}\n",
                      (f"process_image_set_{field} expects 2 argument(s), got 1",)))
    cases.extend([
        ("foreign FD view mint", Path(args.sources[-1]), """
private fn fd_exists_control() -> ProcessFdContextExists[0] {
    return view ProcessFdContextExists[0];
}
""", ("private", "ProcessFdContextExists")),
    ])
    def edit(case):
        _, edited, addition, _ = case
        original = source if edited == backing else (repo / edited).read_text(encoding="ascii")
        return edited, original + addition

    def judge(case, result):
        name, _, _, expected = case
        output = result.stdout + result.stderr
        status_ok = result.returncode == 0 if expected is None else result.returncode != 0
        diagnostic_ok = expected is None or all(part in output for part in expected)
        if status_ok and diagnostic_ok:
            return None
        return f"FAIL backing-exists: {name}: status={result.returncode}; expected={expected}\n{output}"

    failures = run_overlay_cases(
        repo, "takibi-backing-exists-", cases, edit,
        lambda overlay: [str(compiler), *args.sources, *kernel_compile_flags(), "--internal-allow-unused",
                         "-o", str(overlay / "check.o")],
        judge)
    ran = CaseCount()
    for failure in failures:
        ran.note()
        if failure is not None:
            print(failure)
    if any(failures):
        return 1
    report_pass("backing-exists", f"{ran.ran} real-kernel cases accept borrowed evidence and reject unensured writes, wrong-record evidence and foreign minting", cases=ran.ran)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
