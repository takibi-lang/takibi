#!/usr/bin/env bash
# Offer the current branch to takibi-lang/takibi as a pull request: push it to
# origin and open the request. origin is the person's fork, or, in a direct
# clone that may write, takibi-lang/takibi itself (maintainer, 2026-12-28).
# This is the only way an agent pushes without landing (the coordinate and
# contribute skills); a bare `git push` stays denied.
#
#   scripts/pr_submit.sh --title "..." --body .contribute/pull-request.txt
#
# It never forces and never pushes `main`.
# Running it again after new commits updates the open request. It does not run
# the tests: the caller does that first.
set -euo pipefail

UPSTREAM=takibi-lang/takibi
upstream_url="${TAKIBI_UPSTREAM_URL:-https://github.com/$UPSTREAM}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "pr_submit: $*" >&2; exit 1; }
usage() { die 'usage: pr_submit.sh --title TITLE --body FILE'; }

title='' body=''
while [ $# -gt 0 ]; do
    case "$1" in
        --title) [ $# -ge 2 ] || usage; title="$2"; shift 2 ;;
        --body) [ $# -ge 2 ] || usage; body="$2"; shift 2 ;;
        *) usage ;;
    esac
done
[ -n "$title" ] && [ -n "$body" ] || usage
[ -f "$body" ] || die "no description file $body"

branch="$(git symbolic-ref --quiet --short HEAD)" || die 'HEAD is detached; switch to the branch to offer'
[ "$branch" != main ] || die 'refusing to offer main; work on a branch of its own'
[ -z "$(git status --porcelain)" ] || die 'the tree has uncommitted changes; commit them first'

# The last two parts of the URL, for https, ssh and local paths alike.
url="$(git remote get-url --push origin)" || die 'no origin remote'
path="${url%/}"; path="${path%.git}"; path="${path//:/\/}"
repo="${path##*/}"; rest="${path%/*}"; owner="${rest##*/}"
# A request from a branch of the upstream repository names the branch alone.
head="$owner:$branch"
[ "${owner,,}/${repo,,}" != "$UPSTREAM" ] || head="$branch"

# Here-strings, not pipes: under pipefail a quiet grep that stops early can fail
# the pipe and so let the text through.
if [[ "$title" == *$'\n'* ]] || LC_ALL=C grep -qP '[^\x20-\x7E]' <<<"$title"; then
    die 'the title must be one line of printable ASCII'
fi
LC_ALL=C grep -qP '[^\x00-\x7F]' "$body" && die 'the description must be ASCII'
# A description is public: refuse what looks like a home path or a GitHub token.
grep -qE '/home/[A-Za-z0-9_.-]+|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_' "$body" \
    && die 'the description holds a home directory path or a token; remove it'
python3 "$here/pr_defect_report.py" "$body" >/dev/null \
    || die 'the description does not pass scripts/pr_defect_report.py'

git fetch --quiet "$upstream_url" main
base="$(git rev-parse FETCH_HEAD)"
[ -n "$(git rev-list "$base..HEAD")" ] || die "no commit on $branch that upstream main lacks"
messages="$(git log --format=%B "$base..HEAD")"
LC_ALL=C grep -qP '[^\x00-\x7F]' <<<"$messages" && die 'a commit message is not ASCII'

git push origin "refs/heads/$branch:refs/heads/$branch"

open="$(gh pr list --repo "$UPSTREAM" --head "$branch" --state open \
    --json url,headRepositoryOwner \
    --jq ".[] | select(.headRepositoryOwner.login == \"$owner\") | .url")"
if [ -n "$open" ]; then
    echo "pr_submit: updated $open"
    exit 0
fi
gh pr create --repo "$UPSTREAM" --base main --head "$head" \
    --title "$title" --body-file "$body" \
    || die "the branch is pushed but the request was not opened; open https://github.com/$UPSTREAM/compare/main...$head and paste $body"
