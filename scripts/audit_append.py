#!/usr/bin/env python3
"""Append one prepared section to an audit under its adjacent lock."""

import argparse
import fcntl
import pathlib


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("audit", type=pathlib.Path)
    parser.add_argument("section", type=pathlib.Path)
    args = parser.parse_args()

    try:
        section = args.section.read_bytes()
        if not section:
            parser.exit(1, "audit_append: empty section\n")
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
