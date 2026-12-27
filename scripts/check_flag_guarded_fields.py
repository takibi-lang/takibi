#!/usr/bin/env python3
"""Refuse a read of a field that is only valid when its flag says so.

A struct in this kernel often carries a pair: an optional field `X` and a
boolean `has_X` that says whether `X` was ever written. `X` is assigned
only on the path that makes it meaningful -- linking a child, recording a
parent -- so on a record that never took that path it holds whatever the
pool slot's memory held. `has_X` is the only thing that makes it readable.

That is a convention, and conventions are kept by hand until they are not.
GitHub issue #464's neighbourhood had exactly one place that broke it:
`kernel_process_reap_zombie` read `parent.first_child` before asking
`has_first_child`, reachable only from the teardown sweep, which finds an
Exited record by scanning every slot and gets the record ITSELF back as
its own parent when `has_parent` is false. The walk that followed indexed
`record_at()` at a number nobody chose. Running this checker at that
commit reports it; running it one commit later does not.

WHAT COUNTS AS GUARDED

  * `has_X` is mentioned anywhere in the function before the read, or
  * `has_X` is mentioned within the two statements after it.

The second is the read-then-decide shape this tree uses on purpose:

      let mut following = record_at(c).next_sibling;      // value copy
      let has_following = record_at(c).has_next_sibling;  // decides it

Copying an unset field into a local is harmless; only USING it is not, and
the flag arrives before any use. Accepting that shape is what keeps this
check at zero findings on a clean tree instead of three it cannot explain.

WHERE A PAIR IS LOOKED FOR

In the file that declares it. The two may be fields of one struct, or `X` of a
struct `NPart` and `has_X` of `NFlags` (GitHub issue #2135: a flag that is read
with no lock is a cell of its own).

A pair of an `NPart` is a part that other files reach through accessors, so it
is looked for in each file that `use`s the declaring file too. There, a
function `..._X` of the declaring file that reads `.X` is a getter: it only
copies, and a call of it is a read of `X`.

This is a lint over text, not a proof over a program. It does not follow
the flag into a helper, and a function that checks a DIFFERENT record's
flag satisfies it. It is cheap, it runs on every build, and it caught the
one real instance -- which is the bar it was written to meet.

  usage: check_flag_guarded_fields.py [ROOT ...]      default: kernel
"""

import re
import sys
import pathlib

from pass_line import report_pass
from source_scan import code_skeleton, kernel_tree, per_file
from source_scan import function_header

READ_THEN_CHECK_ENDS = 3  # the read's own statement and the next two
FUNCTION = function_header()


def struct_flag_pairs(text):
    """Field names X where a struct declares both `X` and `has_X`, or a
    struct `NPart` declares `X` and `NFlags` declares `has_X`."""
    structs = {}
    for match in re.finditer(r'struct\s+(\w+)\s*\{(.*?)\n\}', code_skeleton(text), re.S):
        structs[match.group(1)] = set(re.findall(r'^\s*(?:private\s+)?(\w+)\s*:',
                                                 match.group(2), re.M))
    pairs, part_pairs = set(), set()
    for struct, names in structs.items():
        values = names
        if struct.endswith("Flags"):
            values = names | structs.get(struct[:-len("Flags")] + "Part", set())
        for name in names:
            if name.startswith("has_") and name[4:] in values:
                pairs.add(name[4:])
        for name in names:
            flags = structs.get(struct[:-len("Part")] + "Flags", set())
            if struct.endswith("Part") and "has_" + name in names | flags:
                part_pairs.add(name)
    return frozenset(pairs), frozenset(part_pairs)


def functions(text):
    """(name, first line index, body lines) for each `fn` in the file, with
    comments and strings blanked, so neither a brace nor a flag in one counts."""
    lines = code_skeleton(text).split("\n")
    found, index = [], 0
    while index < len(lines):
        header = FUNCTION.match(lines[index])
        if not header:
            index += 1
            continue
        depth, cursor, opened = 0, index, False
        while cursor < len(lines):
            depth += lines[cursor].count("{") - lines[cursor].count("}")
            if "{" in lines[cursor]:
                opened = True
            if opened and depth <= 0:
                break
            cursor += 1
        found.append((header.group(1), index, lines[index:cursor + 1]))
        index = cursor + 1
    return found


def after_read(lines):
    """The text from the read's line up to the end of the second statement
    after it, so the read-then-decide shape does not depend on line breaks.
    Each of `;`, `{` and `}` ends a statement; a blank line ends none."""
    text = "\n".join(lines)
    ends = list(re.finditer(r"[;{}]", text))
    return text if len(ends) < READ_THEN_CHECK_ENDS else text[:ends[READ_THEN_CHECK_ENDS - 1].end()]


def getters_of(text, pairs):
    """(function name, field) for each getter of the declaring file's text."""
    found = set()
    for name, _, body in functions(text):
        for field in pairs:
            if (name.endswith("_" + field)
                    and not name.endswith("has_" + field)
                    and not name.endswith("set_" + field)
                    and re.search(r'\.' + field + r'\b', "\n".join(body))):
                found.add((name, field))
    return frozenset(found)


def declarations(text):
    """(pairs, pairs of a part, getters of those) that a file declares."""
    pairs, part_pairs = struct_flag_pairs(text)
    return pairs, part_pairs, getters_of(text, part_pairs)


@per_file
def findings_for_text(path, text, used_pairs=frozenset(), used_getters=frozenset()):
    pairs, _, getters = declarations(text)
    pairs, getters = pairs | used_pairs, getters | used_getters
    if not pairs:
        return ()
    out = []
    for name, start, body in functions(text):
        for field in sorted(pairs):
            # A getter of this field copies it and no more: its callers are
            # asked.
            if (name, field) in getters:
                continue
            # A read is any mention that is not an assignment target and
            # not the flag itself. An assignment may end its line, which is
            # why `=` at end of line counts as one. A call of a getter is a
            # read too.
            spellings = [r'\.' + field + r'\b(?!\s*=(?:[^=]|$))']
            spellings += [r'\b' + getter + r'\(' for getter, of in sorted(getters)
                          if of == field]
            read = re.compile("|".join(spellings))
            flag = re.compile(r'(?:\b|_)has_' + field + r'\b')
            flag_read = re.compile(r'\.has_' + field + r'\b')
            first_read = next(
                (i for i, line in enumerate(body)
                 if read.search(line) and not flag_read.search(line)), None)
            if first_read is None:
                continue
            first_flag = next(
                (i for i, line in enumerate(body) if flag.search(line)), None)
            if first_flag is not None and first_flag <= first_read:
                continue
            if flag.search(after_read(body[first_read:])):
                continue
            out.append((path, start + 1 + first_read, name, field))
    return tuple(out)


def findings_in(texts):
    """`texts` maps each path, from the repository root, to its text."""
    declared = {str(path): declarations(text) for path, text in texts.items()}
    findings = []
    for path, text in sorted(texts.items()):
        pairs, getters = frozenset(), frozenset()
        for used in re.findall(r'^use\s+"([^"]+)"\s*;', text, re.M):
            if used in declared:
                pairs |= declared[used][1]
                getters |= declared[used][2]
        findings.extend(findings_for_text(path, text, pairs, getters))
    return findings


def main(argv):
    roots = [pathlib.Path(a) for a in argv[1:]] or [pathlib.Path("kernel")]
    # A kernel tree is walked without its build outputs (#1686).
    texts = {path: path.read_text()
             for root in roots
             for path in (kernel_tree(root.parent) if root.name == "kernel"
                          else root.rglob("*.tkb"))}
    findings = findings_in(texts)
    files = len(texts)
    for path, line, function, field in findings:
        print("  %s:%d: %s() reads .%s before asking has_%s"
              % (path, line, function, field, field))
    if findings:
        print("FAIL kernel/flag-guarded-fields: %d read(s) of a field whose "
              "paired flag was not consulted first" % len(findings))
        return 1
    report_pass("kernel/flag-guarded-fields",
                "every optional field read under its has_ flag (%d files)"
                % files,
                files=files)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
