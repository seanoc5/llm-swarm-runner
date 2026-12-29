#!/usr/bin/env bash
#
# test-pr-diff-fallback.sh — regression test for issue #1221: a PR over 300
# files makes `gh pr diff` fail with HTTP 406, which used to make
# self-review-pr.sh exit 1 and pr-ready.sh hold the PR as if the review had
# found a problem. Now the diff is rebuilt locally (scripts/_pr-diff.sh), and
# when even that fails pr-ready.sh says "the review did not run".
# gh and claude are PATH stubs; the git repos are real (local bare origin).
set -euo pipefail

green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$SCRIPT_DIR/../scripts"
T="$(mktemp -d -t pr-diff-fallback-XXXXXX)"
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# --- real repos: origin (bare), author clone (makes PR #7), reviewer clone ---
git init -q --bare -b master "$T/origin.git"
git clone -q "$T/origin.git" "$T/author" 2>/dev/null
( cd "$T/author"
  echo base > a.txt; git add a.txt; git commit -qm base; git push -q origin master
  git checkout -qb pr; echo "changed line" >> a.txt; echo new > b.txt; git add -A; git commit -qm pr
  git push -q origin pr:refs/pull/7/head )
HEAD_SHA="$(git -C "$T/author" rev-parse HEAD)"
git clone -q --no-local "$T/origin.git" "$T/work" 2>/dev/null   # has master only, not the PR head
git -C "$T/work" cat-file -e "$HEAD_SHA^{commit}" 2>/dev/null && red "setup: work clone already has the PR head"

# --- stubs ---------------------------------------------------------------
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<STUB
#!/usr/bin/env bash
a="\$*"
case "\$a" in
  "pr diff"*) echo "gh: HTTP 406: Sorry, the diff exceeded the maximum number of files (300)." >&2; exit 1 ;;
  *headRefOid*) [ "\${GH_NO_META:-0}" = 1 ] && exit 1; echo "$HEAD_SHA" ;;
  *baseRefName*) [ "\${GH_NO_META:-0}" = 1 ] && exit 1; echo master ;;
  *"title,body"*) echo "PR title"; echo; echo "PR body" ;;
  *statusCheckRollup*) echo '{"statusCheckRollup":[]}' ;;
  *"--json comments"*) echo '{"comments":[]}' ;;
  "repo view"*) echo owner/repo ;;
  *) : ;;
esac
STUB
cat > "$T/bin/claude" <<STUB
#!/usr/bin/env bash
cat > "$T/claude-prompt.txt"
echo "APPROVE"
echo "stub review"
STUB
chmod +x "$T/bin/gh" "$T/bin/claude"
export PATH="$T/bin:$PATH"

# --- 1: self-review-pr.sh gets a verdict from the local fallback ----------
rc=0
out="$(cd "$T/work" && "$SCRIPTS/self-review-pr.sh" 7 2>&1)" || rc=$?
[ "$rc" = 0 ] || { printf '%s\n' "$out"; red "1: expected exit 0 (APPROVE) via local diff, got $rc"; }
grep -q "verdict: APPROVE" <<<"$out" || red "1: no verdict printed"
grep -q "built it locally" <<<"$out" || red "1: fallback not announced"
grep -q "^+changed line" "$T/claude-prompt.txt" || red "1: reviewer prompt lacks the locally built diff"
grep -q "^diff --git a/b.txt b/b.txt" "$T/claude-prompt.txt" || red "1: reviewer prompt lacks the new file's diff"
grep -q "git show" "$T/claude-prompt.txt" || red "1: prompt does not point the reviewer at git show"
green "1: 406 -> local git diff -> APPROVE verdict, diff reached the reviewer"

# --- 2: fallback fails too -> exit 5 and 'did not run' wording ------------
rc=0
out="$(cd "$T/work" && GH_NO_META=1 "$SCRIPTS/self-review-pr.sh" 7 2>&1)" || rc=$?
[ "$rc" = 5 ] || { printf '%s\n' "$out"; red "2: expected exit 5, got $rc"; }
grep -q "the review did not run" <<<"$out" || red "2: missing 'the review did not run'"
green "2: fallback failure -> exit 5, 'the review did not run'"

# --- 3: pr-ready.sh turns exit 5 into a coordinator Next, not 'fix the finding'
BODY="$T/body.txt"
printf '<!-- BLIND_MERGE_RISK: medium -->\n**Bottom line:** x\n**Next:** operator — merge — waiting on nothing\n' > "$BODY"
cat > "$T/bin/gh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "$T/gh.log"
case "\$*" in
  "pr view"*"--json body"*) cat "$BODY" ;;
  "pr view"*"--json comments"*) echo 0 ;;
  "pr view"*"--json headRefName"*) echo fix/issue-7 ;;
  "pr view"*"--json headRefOid"*) echo deadbeef ;;
  "pr view"*"--json isDraft"*) echo true ;;
  "pr view"*"--json labels"*) : ;;
  "pr view"*) cat "$BODY" ;;
  "pr edit"*"--body-file -"*) cat > "$BODY" ;;
  *) : ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 5\n' > "$T/fake-review.sh"; chmod +x "$T/fake-review.sh"
rc=0
out="$(cd "$T/work" && SELF_REVIEW_SCRIPT="$T/fake-review.sh" "$SCRIPTS/pr-ready.sh" 7 2>&1)" || rc=$?
[ "$rc" = 2 ] || { printf '%s\n' "$out"; red "3: expected pr-ready exit 2, got $rc"; }
grep -q "the review did not run" <<<"$out" || red "3: pr-ready output lacks 'the review did not run'"
grep -q "fix the finding" <<<"$out" && red "3: pr-ready still tells the worker to fix a finding"
grep -q "the self-review did not run" "$BODY" || { cat "$BODY"; red "3: held banner lacks 'did not run' text"; }
grep -q "Next:\*\* coordinator" "$BODY" || { cat "$BODY"; red "3: held banner Next is not the coordinator"; }
green "3: pr-ready.sh exit 5 -> 'did not run' + coordinator Next"

echo "All tests passed"
