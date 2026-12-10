#!/usr/bin/env python3
"""Check scripts/trust_class.tsv against the kernel's `use` edges (#1621).

The rules live in scripts/trust_class.py; this is its fast-gate entry.
"""

import sys

import trust_class

if __name__ == "__main__":
    sys.exit(trust_class.main())
