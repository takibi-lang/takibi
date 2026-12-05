#!/usr/bin/env bash
# Shared policy check for the `Found-by:` provenance field.
#
# The field records HOW a defect was discovered. That fact is only available
# while the work is happening: the defect itself, its symptom, and its fix can
# all be reconstructed later from the issue tracker and from git history, but
# "the type checker rejected it" versus "three hours on a board with SWD" is
# written down at the time or lost. See AGENTS.md, "Record How a Defect Was
# Found", for why this is enforced rather than left to convention.
#
# Modes:
#   --command <command-string>        inspect an agent's shell command
#   --commit-message-file <path>      inspect a prepared commit message
#
# Exit codes:
#   0:  allowed, or outside this policy's scope
#   10: a closing directive or required trailer violates policy
set -euo pipefail

VALUES='type-error|compiler-lint|runtime-check|test|qemu|hardware|review|design'
FOUND_BY_RE="Found-by:[ \t]*($VALUES)(?![\w-])"
# `Protocol:` records whether the defect broke a multicore protocol property
# (blocking, waking, migration, lock hand-off, stack ownership), the evidence
# base for deciding what to model in PlusCal. `yes` carries the broken
# property in one line so it can be restated as a model property later.
PROTOCOL_FIELD_RE='Protocol:[ \t]*(no(?![\w-])|yes[ \t]+--[ \t]+\S)'
CLOSING_REFERENCE='(fix|fixes|fixed|close|closes|closed|resolve|resolves|resolved)\s+#[0-9]+'
CLOSES_RE="(?i)(^|[\\s(])$CLOSING_REFERENCE"
# GitHub still reads the directive when simple negation precedes it.
NEGATED_CLOSE_RE="(?i)\\b(not|never|cannot|[a-z]+n't)\\s+$CLOSING_REFERENCE"

reject_negated_close() {
  if LC_ALL=C grep -qP "$NEGATED_CLOSE_RE" <<<"$1"; then
    printf '%s\n' 'Negated GitHub issue-closing directive. Use `Refs #NUMBER` or say that the issue remains open.'
    exit 10
  fi
}

vocabulary_help() {
  cat <<'HELP'
Use exactly one of these values:

  type-error     the Takibi compiler's type checker rejected it
  compiler-lint  a compiler lint or a scripts/check_*.py build check flagged it
  runtime-check  a compiler-emitted runtime check or kernel assertion fired
  test           a dune, QEMU-lane, or hardware test failed
  qemu           found while debugging under QEMU (gdb, boot logs)
  hardware       found on a real board (bring-up, bisect, SWD)
  review         found by reading code, by an audit, or reported by the maintainer
  design         not a defect at all: a design, research, or refactoring task

Free text may follow the value, and is the right place for what the discovery
cost:

  Found-by: hardware -- RPi5 SWD register read after a two-hour boot-log bisect
  Found-by: type-error
  Found-by: design
HELP
}

protocol_help() {
  cat <<'HELP'
Add exactly one `Protocol:` trailer line:

  Protocol: no
  Protocol: yes -- <the protocol property the defect broke, one line>

Say yes when the defect broke a multicore protocol property: blocking and
waking, migration or call restart, lock hand-off, stack ownership, idle entry
and leave. Use `no` for design work and for single-core logic errors.
Example:

  Protocol: yes -- a value taken before a call restart is delivered or restored
HELP
}

has_found_by() {
  LC_ALL=C grep -qP "$FOUND_BY_RE" <<<"$1"
}

# Distinguishes "no field at all" from "field present, value not in the
# vocabulary", so the message the author reads names the actual problem.
missing_or_unknown() {
  if LC_ALL=C grep -qP 'Found-by:' <<<"$1"; then
    printf '%s' 'has a `Found-by:` field whose value is not one of the recognized ones'
  else
    printf '%s' 'has no `Found-by:` field'
  fi
}

mode="${1:-}"
case "$mode" in
  --command)
    cmd="${2:-}"

    if grep -Eq '(^|[;&|]|[[:space:]])gh[[:space:]]+issue[[:space:]]+create([[:space:]]|$)' <<<"$cmd"; then
      if ! has_found_by "$cmd"; then
        {
          printf 'This `gh issue create` %s. Every issue records how it was discovered, including issues that are not defects.\n\n' "$(missing_or_unknown "$cmd")"
          vocabulary_help
        }
        exit 10
      fi
    fi

    if grep -Eq '(^|[;&|]|[[:space:]])git[[:space:]]+commit([[:space:]]|$)' <<<"$cmd"; then
      reject_negated_close "$cmd"
      if LC_ALL=C grep -qP "$CLOSES_RE" <<<"$cmd" && ! has_found_by "$cmd"; then
        {
          printf 'This commit closes a GitHub issue and %s. Add a `Found-by:` trailer line to the commit message body.\n\n' "$(missing_or_unknown "$cmd")"
          vocabulary_help
        }
        exit 10
      fi
      if LC_ALL=C grep -qP "$CLOSES_RE" <<<"$cmd" && ! LC_ALL=C grep -qP "$PROTOCOL_FIELD_RE" <<<"$cmd"; then
        {
          printf '%s\n\n' 'This commit closes a GitHub issue and has no valid `Protocol:` trailer.'
          protocol_help
        }
        exit 10
      fi
    fi
    ;;

  --commit-message-file)
    path="${2:-}"
    [ -f "$path" ] || exit 0
    # Drop the comment block git appends; it quotes the diff and the branch name.
    message="$(grep -v '^#' "$path" || true)"
    reject_negated_close "$message"

    if LC_ALL=C grep -qP "$CLOSES_RE" <<<"$message"; then
      if ! LC_ALL=C grep -qP "^$FOUND_BY_RE" <<<"$message"; then
        {
          printf '%s\n\n' 'This commit message closes a GitHub issue but carries no valid `Found-by:` trailer. The trailer must be a line of its own in the message body.'
          vocabulary_help
        }
        exit 10
      fi
      if ! LC_ALL=C grep -qP "^$PROTOCOL_FIELD_RE" <<<"$message"; then
        {
          printf '%s\n\n' 'This commit message closes a GitHub issue but carries no valid `Protocol:` trailer. The trailer must be a line of its own in the message body.'
          protocol_help
        }
        exit 10
      fi
    fi
    ;;

  *)
    exit 0
    ;;
esac

exit 0
