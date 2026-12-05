#!/usr/bin/env python3
"""Exercise ext2 host signature parity with controlled compiler-format facts."""

from copy import deepcopy

import call_graph_table
from buildcheck_ext2_host_signatures import PROVIDERS, TARGETS, problems
from pass_line import report_pass


def table(index):
    rows = []
    for name, *files in PROVIDERS:
        params = "-"
        returned = "DiskIoResult"
        declared = "-"
        if name == "virtio_blk_read_block":
            formal = "buf" if index == 0 else "destination"
            params = f"guard: borrow BlockDeviceGuard[&block_device_lock], sector: u32, {formal}: borrow[u8;1024..]"
            returned = "bool"
        elif name == "virtio_blk_capacity_sectors":
            params = "guard: borrow BlockDeviceGuard[&block_device_lock]"
            returned = "usize"
            declared = "unsafe"
        effects = "-" if index == 0 else "requires_devices"
        rows.append((files[index], "1", "3", name, "-", declared, effects, params,
                     returned, "-", "-", "-", "-"))
    cells = [call_graph_table.COLUMNS, *rows]
    return call_graph_table.parse("# takibi call graph, format 3\n" +
                                  "\n".join("\t".join(row) for row in cells), TARGETS[index])


def main():
    graphs = [table(index) for index in range(len(TARGETS))]
    assert not problems(graphs), "parameter spelling or inferred effects changed parity"
    claims = ["matching signatures"]

    def check_replace(target, name, field, replacement):
        changed = deepcopy(graphs)
        row = next(row for row in changed[target] if row["name"] == name)
        row[field] = replacement
        failures = problems(changed)
        expected = TARGETS[1:] if target == 0 else (TARGETS[target],)
        assert len(failures) == len(expected), failures
        assert all(name in failure and f"vs {label}:" in failure
                   for failure, label in zip(failures, expected, strict=True)), failures
        claims.append(field)

    name = "virtio_blk_read_block"
    params = ["guard: borrow BlockDeviceGuard[&block_device_lock]", "sector: u32"]
    check_replace(0, name, "params", [*params, "buf: borrow[]u8"])
    check_replace(0, name, "params", [*params, "buf: [u8;1024..]"])
    check_replace(1, name, "returns", "usize")
    check_replace(2, "virtio_blk_capacity_sectors", "declared", "-")

    for change, count in ((lambda rows: rows.pop(), 0), (lambda rows: rows.append(rows[-1]), 2)):
        changed = deepcopy(graphs)
        change(changed[2])
        try:
            problems(changed)
        except ValueError as error:
            assert "rpi5: " in str(error) and f"expected one declaration, found {count}" in str(error), error
            claims.append(f"provider count {count}")
        else:
            raise AssertionError("absent or duplicate target provider was accepted")
    report_pass("ext2-host-signatures controls",
                "borrow, refinement, return and declared-effect drift are refused on actual fact columns",
                cases=len(claims))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
