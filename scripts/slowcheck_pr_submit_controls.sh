#!/usr/bin/env bash
# Controls for scripts/pr_submit.sh (GitHub issue #753), against local bare
# repositories and a stand-in `gh` only: never a real remote.
#
# Refusals: a detached HEAD, main, a dirty tree, a title or description or
# commit message outside ASCII, a home path in the description, an unfilled
# defect section, no new commit, a rewritten branch.
# A green run from a fork pushes exactly HEAD to the fork and nothing to
# upstream; a second run updates the open request without opening another. A
# green run from a direct clone pushes only its own branch to upstream, leaves
# main alone, and neither main nor a rewrite goes through.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
submit="$repo_root/scripts/pr_submit.sh"
cases=0
fail() { echo "FAIL pr-submit control: $*" >&2; exit 1; }
tmp="$(mktemp -d)"
trap '[ -n "${KEEP:-}" ] || rm -rf "$tmp"' EXIT
export GIT_CONFIG_NOSYSTEM=1 HOME="$tmp/home"
mkdir -p "$HOME" "$tmp/bin"
g() { git -c user.name=c -c user.email=c@c -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
[ "$2" = list ] && { cat "$GH_OPEN" 2>/dev/null; exit 0; }
[ "$2" = create ] && echo https://example.invalid/pull/1
exit 0
STUB
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" GH_LOG="$tmp/gh.log" GH_OPEN="$tmp/gh.open"

upstream="$tmp/takibi-lang/takibi.git" fork="$tmp/someone/takibi.git"
export TAKIBI_UPSTREAM_URL="$upstream"
g init -q --bare "$upstream"
g clone -q "$upstream" "$tmp/seed" 2>/dev/null
echo one >"$tmp/seed/file"
g -C "$tmp/seed" add file
g -C "$tmp/seed" commit -q -m seed
g -C "$tmp/seed" push -q origin HEAD:main
g clone -q --bare "$upstream" "$fork"
g clone -q "$fork" "$tmp/work" 2>/dev/null
cd "$tmp/work"

printf '## Defects met on the way\n\nnone\n' >"$tmp/body"
printf '## Defects met on the way\n\nnone\n\n\303\251\n' >"$tmp/body-utf8"
printf '## Defects met on the way\n\nnone\n\nsee /home/someone/log\n' >"$tmp/body-home"
printf '## Defects met on the way\n\n' >"$tmp/body-empty"

upstream_head="$(git -C "$upstream" rev-parse main)"
refuses() {  # refuses WHY EXPECTED_WORDS TITLE BODY
    local out
    if out="$("$submit" --title "$3" --body "$4" 2>&1)"; then fail "$1 was accepted"; fi
    case "$out" in *"$2"*) ;; *) fail "$1: expected '$2', got: $out" ;; esac
    [ -z "$(git -C "$fork" for-each-ref refs/heads/topic)" ] || fail "$1 pushed"
    cases=$((cases + 1))
}

refuses 'main' 'refusing to offer main' t "$tmp/body"
g switch -q -c topic
refuses 'no new commit' 'no commit' t "$tmp/body"
echo two >>file
refuses 'a dirty tree' 'uncommitted' t "$tmp/body"
g commit -q -am change
refuses 'a title outside ASCII' 'title' $'t\303\251' "$tmp/body"
refuses 'a title of two lines' 'title' $'t\nu' "$tmp/body"
refuses 'a description outside ASCII' 'must be ASCII' t "$tmp/body-utf8"
refuses 'a home path' 'home directory path' t "$tmp/body-home"
refuses 'an unfilled defect section' 'pr_defect_report' t "$tmp/body-empty"
git checkout -q --detach
refuses 'a detached HEAD' 'detached' t "$tmp/body"
g switch -q topic
g commit -q --amend -m $'caf\303\251'
refuses 'a commit message outside ASCII' 'commit message' t "$tmp/body"
g commit -q --amend -m change

"$submit" --title t --body "$tmp/body" >/dev/null 2>&1 || fail 'the green run was refused'
[ "$(git -C "$fork" rev-parse topic)" = "$(git rev-parse HEAD)" ] || fail 'the fork did not get HEAD'
[ "$(git -C "$upstream" for-each-ref --format='%(refname) %(objectname)')" = "refs/heads/main $upstream_head" ] \
    || fail 'upstream changed'
grep -q -- 'pr create .*--head someone:topic' "$GH_LOG" || fail 'no request was opened for the fork branch'
cases=$((cases + 1))

echo https://example.invalid/pull/1 >"$GH_OPEN"
echo three >>file
g commit -q -am more
: >"$GH_LOG"
"$submit" --title t --body "$tmp/body" >/dev/null 2>&1 || fail 'the update was refused'
grep -q -- 'pr create' "$GH_LOG" && fail 'a second request was opened'
[ "$(git -C "$fork" rev-parse topic)" = "$(git rev-parse HEAD)" ] || fail 'the fork was not updated'
cases=$((cases + 1))

pushed="$(git -C "$fork" rev-parse topic)"
g commit -q --amend -m rewritten
"$submit" --title t --body "$tmp/body" >/dev/null 2>&1 && fail 'a rewritten branch was pushed'
[ "$(git -C "$fork" rev-parse topic)" = "$pushed" ] || fail 'the rewrite reached the fork'
cases=$((cases + 1))

# A direct clone: origin is upstream itself.
git remote set-url origin "$upstream"
g switch -q -c direct
rm -f "$GH_OPEN"; : >"$GH_LOG"
"$submit" --title t --body "$tmp/body" >/dev/null 2>&1 || fail 'the direct run was refused'
[ "$(git -C "$upstream" rev-parse direct)" = "$(git rev-parse HEAD)" ] || fail 'upstream did not get the branch'
[ "$(git -C "$upstream" rev-parse main)" = "$upstream_head" ] || fail 'the direct run changed main'
grep -q -- 'pr create .*--head direct ' "$GH_LOG" || fail 'no request was opened for the upstream branch'
cases=$((cases + 1))

pushed="$(git -C "$upstream" rev-parse direct)"
g commit -q --amend -m rewritten-again
"$submit" --title t --body "$tmp/body" >/dev/null 2>&1 && fail 'a rewritten branch was pushed to upstream'
[ "$(git -C "$upstream" rev-parse direct)" = "$pushed" ] || fail 'the rewrite reached upstream'
cases=$((cases + 1))

g switch -q main
g commit -q --allow-empty -m 'on main'
if "$submit" --title t --body "$tmp/body" >/dev/null 2>&1; then fail 'main was offered to upstream'; fi
[ "$(git -C "$upstream" rev-parse main)" = "$upstream_head" ] || fail 'main reached upstream'
cases=$((cases + 1))

echo "PASS pr-submit controls: $cases cases; pushes only a new branch state, never forces, never main"
