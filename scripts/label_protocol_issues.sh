#!/usr/bin/env bash
# Applies the `protocol` label to every issue closed by a commit whose message
# carries `Protocol: yes -- ...`. The trailer, enforced by
# scripts/hooks/found-by-policy.sh, is the source of truth; the label is its
# index on GitHub. Idempotent, so rerun it over any range.
#
# Usage: scripts/label_protocol_issues.sh [<revision-range>]   (default: HEAD~50..HEAD)
set -euo pipefail

range="${1:-HEAD~50..HEAD}"
# Awk succeeds when a reviewed commit closes no issue. Pipefail still
# preserves a Git failure before the labeling loop.
issues="$(
  git log --format='%B' --grep='^Protocol:[[:space:]]*yes' -E "$range" -- |
    awk '{
      line = tolower($0)
      while (match(line, /(^|[[:space:](])(fix(es|ed)?|close(s|d)?|resolve(s|d)?)[[:space:]]+#[0-9]+/)) {
        issue = substr(line, RSTART, RLENGTH)
        line = substr(line, RSTART + RLENGTH - 1)
        sub(/^.*#/, "", issue)
        print issue
      }
    }' | sort -un
)"

for issue in $issues; do
  gh issue edit "$issue" --add-label protocol >/dev/null
  printf 'labeled #%s\n' "$issue"
done
