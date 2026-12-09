#!/usr/bin/env python3
"""Append one prepared section to an audit under its adjacent lock."""

import argparse
import fcntl
import pathlib
import re
import sys

# Audit files are named YYYY-MM-DD_<issue>-<slug>.md (#1577).
AUDIT_NAME = re.compile(rb"^\d{4}-\d{2}-\d{2}_(\d+)-")
ISSUE_REF = re.compile(rb"#(\d+)")


def audit_issue(path):
    match = AUDIT_NAME.match(path.name.encode())
    return match.group(1).decode() if match else None


def heading_issue(section):
    """Return the first #N of the section's first Markdown heading, if any."""
    for line in section.splitlines():
        if line.lstrip().startswith(b"#"):
            heading = line.lstrip().lstrip(b"#")
            match = ISSUE_REF.search(heading)
            return match.group(1).decode() if match else None
    return None


def check_issue(audit, section, parser):
    """Refuse a section headed for another issue (2026-12-09: #1569's audit
    received #1570's section drafted at a shared scratchpad path). When the
    audit name carries no issue number the check does not apply; when only
    the first heading lacks one, the section is appended with a note."""
    expected = audit_issue(audit)
    found = heading_issue(section)
    if expected and found and expected != found:
        parser.exit(1, f"audit_append: section heading names #{found} but "
                       f"{audit.name} is the audit of #{expected}; "
                       "draft each section at a path that names its issue\n")
    if expected and found is None:
        print(f"audit_append: issue check skipped: the first heading names no "
              f"issue number (audit of #{expected})", file=sys.stderr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("audit", type=pathlib.Path)
    parser.add_argument("section", type=pathlib.Path)
    args = parser.parse_args()

    try:
        section = args.section.read_bytes()
        if not section:
            parser.exit(1, "audit_append: empty section\n")
        check_issue(args.audit, section, parser)
        lock_path = args.audit.with_name(args.audit.name + ".lock")
        with lock_path.open("ab") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if args.audit.exists() and args.audit.samefile(args.section):
                parser.exit(1, "audit_append: section is the audit itself\n")
            with args.audit.open("ab") as audit:
                audit.write(section)
    except OSError as error:
        parser.exit(1, f"audit_append: {error}\n")


if __name__ == "__main__":
    main()
