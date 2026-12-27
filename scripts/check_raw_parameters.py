#!/usr/bin/env python3
"""A raw pointer parameter of a function that is not `unsafe fn` stands on the
reviewed list scripts/raw_parameters.tsv (GitHub issue #2137). Scanned: the
.tkb files of kernel/ and of linux_user/, and the templates of the latter.

A raw pointer says nothing about its object, so such a function answers for
whatever address it is given. A new one should take `&T`, `&mut T`, a slice or
a typed handle, or be an `unsafe fn` that names what its caller shows. A row
gives the file, the function, its raw parameters and why they stay; a row that
names nothing any more is refused, so the list only follows the tree. Device
pointers (`*io`) and extern declarations have rules of their own.

Controls: scripts/check_raw_parameters_controls.py.
"""

from pathlib import Path
import re
import sys

from pass_line import report_pass
from source_scan import code_skeleton, kernel_tree, per_file

TABLE = "scripts/raw_parameters.tsv"
# The formatter writes a product `2 * SIZE` and a pointer `*T`.
RAW = re.compile(r"(?:^|[\s(\[,])\*(?=[\w(\[])(?!io\b)")
MARKED = re.compile(r"\bunsafe\s+(?:inline\s+)?$")


def source_files(root: str = ".") -> list:
    """The files whose functions the list covers."""
    top = Path(root) / "linux_user"
    hosted = [path for pattern in ("*.tkb", "*.tkb.in") for path in top.rglob(pattern)
              if top / "build" not in path.parents]
    return kernel_tree(root) + sorted(hosted)


def split_parameters(code: str, start: int) -> list[str]:
    """The parameters of the list that opens at code[start]."""
    depth, parts, last = 0, [], start + 1
    for i in range(start, len(code)):
        if code[i] in "([{":
            depth += 1
        elif code[i] in ")]}":
            depth -= 1
        if depth == 0 or (depth == 1 and code[i] == ","):
            parts.append(" ".join(code[last:i].split()))
            last = i + 1
        if depth == 0:
            return [part for part in parts if part]
    raise ValueError("a parameter list does not end")


@per_file
def raw_parameters(source: str) -> tuple:
    """(function, raw parameter names) of each function that is not marked."""
    code = code_skeleton(source)
    found = []
    for match in re.finditer(r"\bfn\s+(\w+)\s*\(", code):
        before = code[code.rfind("\n", 0, match.start()) + 1:match.start()]
        if MARKED.search(before) or re.search(r"\bextern\b", before):
            continue
        names = [part.split(":", 1)[0].strip()
                 for part in split_parameters(code, match.end() - 1)
                 if ":" in part and RAW.search(part.split(":", 1)[1])]
        if names:
            found.append((match.group(1), ",".join(names)))
    return tuple(found)


def read_table(text: str) -> tuple[dict, list[str]]:
    rows, problems = {}, []
    for number, line in enumerate(text.splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        cells = line.split("\t")
        if len(cells) != 4 or not all(cell.strip() for cell in cells):
            problems.append(f"{TABLE}:{number}: a row is FILE, FUNCTION, PARAMETERS and REASON")
        elif tuple(cells[:2]) in rows:
            problems.append(f"{TABLE}:{number}: {cells[1]} of {cells[0]} has two rows")
        else:
            rows[tuple(cells[:2])] = cells[2]
    return rows, problems


def problems(sources: dict, table: str) -> list[str]:
    rows, found = read_table(table)
    seen = {}
    for path, source in sources.items():
        for name, parameters in raw_parameters(source):
            seen[(path, name)] = parameters
    for key in sorted(seen.keys() | rows.keys()):
        path, name = key
        if key not in rows:
            found.append(f"{path}: {name}: raw pointer parameter {seen[key]} and no row in {TABLE}; "
                         "take &T, &mut T, a slice or a typed handle, or make it an `unsafe fn` "
                         "that names what its caller shows, or add the row with its reason")
        elif key not in seen:
            found.append(f"{path}: {name}: a row in {TABLE}, but no raw pointer parameter "
                         "without a mark; remove the row")
        elif seen[key] != rows[key]:
            found.append(f"{path}: {name}: its raw pointer parameters are {seen[key]}, "
                         f"its row in {TABLE} says {rows[key]}")
    return found


def main() -> int:
    sources = {str(path): Path(path).read_text(encoding="utf-8") for path in source_files()}
    table = Path(TABLE).read_text(encoding="utf-8")
    found = problems(sources, table)
    for problem in found:
        print(f"ERROR raw-parameters: {problem}")
    if found:
        print(f"FAIL raw-parameters: {len(found)} problem(s)")
        return 1
    rows = len(read_table(table)[0])
    report_pass("raw-parameters",
                f"{rows} function(s) take a raw pointer without a mark, each on the reviewed list",
                files=len(sources), rows=rows)
    return 0


if __name__ == "__main__":
    sys.exit(main())
