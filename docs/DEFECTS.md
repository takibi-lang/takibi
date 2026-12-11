# Defect ledger

Generated from `docs/defects.tsv` by `python3 scripts/check_defect_ledger.py
--write`; do not edit by hand. `make langcheck` refuses a stale copy.

One row per defect: when it was found, by which channel (the Found-by
vocabulary of the github-workflow skill), its class, its root cause, why
the tests missed it, and the strongest prevention rung taken. The
defect-followup skill adds a row for every fixed defect; an issue-closing
commit whose Found-by is not `design` must have a row naming its issue.

## Coverage

Each row records where it came from. The periods are not equally complete:

| provenance | rows | dates | meaning |
| --- | --- | --- | --- |
| `audit` | 2146 | 2026-10-12 .. 2026-12-11 | a row of a session audit's defect table (complete from 2026-10-11) |
| `issue+commit` | 444 | 2026-08-27 .. 2026-12-10 | reconstructed from a closed issue's Found-by and its closing commit only |
| `intermittent` | 13 | 2026-09-29 .. 2026-12-09 | a live row of docs/KNOWN_INTERMITTENTS.md (cause not yet known) |
| `wont-compile` | 11 | 2026-07-04 .. 2026-12-10 | a defect class of docs/wont-compile, enforced by the compiler |

- Issues closed before 2026-08-27 carry no Found-by field, so the
  ledger has nothing for them beyond the wont-compile classes.
- Before 2026-10-11 there are no session audits: those months are
  reconstructed from issues and closing commits only, so defects fixed
  without an issue are missing and the cause columns are not recorded.
- From 2026-10-11 to 2026-12-10 rows come from the audits' defect tables
  (complete as far as each audit recorded its defects). Issues closed in
  that period without an audit are reconstructed rows.
- Backfilled rows hold classified labels, not the audits' text: class,
  cause and rung were assigned by keyword and are approximate. Rows added
  from 2026-12-11 on are written by hand and are exact.

## Totals

### Class

| class | rows |
| --- | --- |
| compiler | 233 |
| kernel | 679 |
| linux_user | 16 |
| model | 115 |
| test | 422 |
| tooling | 198 |
| docs | 118 |
| hardware | 62 |
| other | 771 |

### Found by

| found_by | rows |
| --- | --- |
| type-error | 3 |
| compiler-lint | 15 |
| runtime-check | 8 |
| test | 599 |
| qemu | 25 |
| hardware | 31 |
| review | 1922 |
| design | 11 |

### Prevention rung

| rung | rows |
| --- | --- |
| type system | 173 |
| compiler lint | 62 |
| model check | 81 |
| build check | 786 |
| test | 225 |
| none | 1287 |

## Trends by month

### Class

| month | compiler | kernel | linux_user | model | test | tooling | docs | hardware | other | total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 2 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 |
| 2026-08 | 3 | 4 | 0 | 0 | 2 | 1 | 1 | 1 | 10 | 22 |
| 2026-09 | 4 | 26 | 1 | 0 | 12 | 11 | 0 | 2 | 52 | 108 |
| 2026-10 | 111 | 208 | 12 | 72 | 228 | 116 | 75 | 42 | 467 | 1331 |
| 2026-11 | 42 | 367 | 2 | 30 | 90 | 39 | 23 | 6 | 165 | 764 |
| 2026-12 | 71 | 74 | 1 | 13 | 90 | 31 | 19 | 11 | 77 | 387 |

### Found by

| month | type-error | compiler-lint | runtime-check | test | qemu | hardware | review | design | total |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 2 | 2 |
| 2026-08 | 1 | 0 | 0 | 0 | 2 | 1 | 16 | 2 | 22 |
| 2026-09 | 0 | 2 | 0 | 21 | 11 | 9 | 64 | 1 | 108 |
| 2026-10 | 2 | 10 | 8 | 347 | 11 | 20 | 928 | 5 | 1331 |
| 2026-11 | 0 | 1 | 0 | 160 | 1 | 0 | 602 | 0 | 764 |
| 2026-12 | 0 | 2 | 0 | 71 | 0 | 1 | 312 | 1 | 387 |

### Prevention rung

| month | type system | compiler lint | model check | build check | test | none | total |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2026-07 | 2 | 0 | 0 | 0 | 0 | 0 | 2 |
| 2026-08 | 2 | 0 | 0 | 0 | 0 | 20 | 22 |
| 2026-09 | 1 | 0 | 7 | 33 | 24 | 43 | 108 |
| 2026-10 | 113 | 60 | 46 | 381 | 125 | 606 | 1331 |
| 2026-11 | 37 | 2 | 21 | 236 | 48 | 420 | 764 |
| 2026-12 | 18 | 0 | 7 | 136 | 28 | 198 | 387 |

## Root cause (rows written from 2026-12-11)

| id | date | class | root cause | rung | issues |
| --- | --- | --- | --- | --- | --- |
| D2611 | 2026-12-11 | tooling | backfill wrote an empty commits cell for audit rows whose issue had no closing commit | build check | #1655 |
| D2612 | 2026-12-11 | test | control fixture with non-ASCII text was written with the ascii codec and raised | test | #1655 |
| D2613 | 2026-12-11 | test | a control patched a fixture with str.replace(..., 1) instead of replace_once | build check | #1655 |
| D2614 | 2026-12-11 | tooling | issue titles quoting removed compiler flags tripped the removed-flag check | build check | #1655 |
