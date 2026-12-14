#!/usr/bin/env bash
#
# test-ready-sweep.sh — Non-LLM regression test for scripts/ready-sweep.sh
# (issue #602): only drafts whose SWARM_DRAFT_REASON banner is ci-pending
# or ci-unknown get pr-ready.sh re-run. gh is a PATH shim that returns the
# fixture PR list (and, for #635 trigger lookups, applies the real --jq to a
# per-PR state fixture); pr-ready.sh is replaced via PR_READY_SCRIPT.
set -euo pipefail

green()   { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()     { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
heading() { printf '\n\033[1;34m=== %s ===\033[0m\n' "$*"; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SWEEP="$SCRIPT_DIR/../scripts/ready-sweep.sh"
[ -x "$SWEEP" ] || red "ready-sweep.sh not executable: $SWEEP"

TEST_DIR=$(mktemp -d -t ready-sweep-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
mkdir -p "$TEST_DIR/shims"
FIXTURE="$TEST_DIR/prs.json"
READY_LOG="$TEST_DIR/ready.log"
STATES="$TEST_DIR/states.json"
echo "{}" > "$STATES"

cat > "$TEST_DIR/shims/gh" <<EOF
#!/usr/bin/env bash
if [ "\$1 \$2" = "pr view" ]; then
    # issue #635: trigger lookup — state fixture per PR number, real --jq.
    jq -c ".[\"\$3\"] // {\"state\":\"OPEN\"}" "$STATES" | jq -r "\${*: -1}"
    exit
fi
if [ "\$1 \$2" = "pr checks" ]; then
    # issue #729: per-PR CI fixture (file "checks.<N>" = rc then output); logs the call.
    echo "\$3" >> "$TEST_DIR/checks.log"
    f="$TEST_DIR/checks.\$3"
    [ -f "\$f" ] || { echo "no checks fixture" >&2; exit 2; }
    tail -n +2 "\$f"; exit "\$(head -n1 "\$f")"
fi
[ "\${GH_LIST_FAILS:-0}" = "1" ] && exit 1
# issue #612: the sweep lists ALL open PRs (a refused PR is now un-drafted and
# labelled), not only drafts. Fixtures that omit isDraft are drafts.
printf '%s\n' "\$*" | grep -q -- '--draft' && { echo "unexpected --draft (issue #612: sweep reads all open PRs)" >&2; exit 1; }
printf '%s\n' "\$*" | grep -q -- 'isDraft,labels' || { echo "expected isDraft,labels in --json" >&2; exit 1; }
jq 'map(if has("isDraft") then . else . + {isDraft: true} end)' "$FIXTURE"
EOF
chmod +x "$TEST_DIR/shims/gh"

cat > "$TEST_DIR/fake-pr-ready.sh" <<EOF
#!/usr/bin/env bash
echo "\$1" >> "$READY_LOG"
case "\$1" in 11|31|32) exit 0 ;; esac
exit 4
EOF
chmod +x "$TEST_DIR/fake-pr-ready.sh"

run_sweep() {
    : > "$READY_LOG"
    READY_SWEEP_STATE_DIR="$TEST_DIR/state" PATH="$TEST_DIR/shims:$PATH" PR_READY_SCRIPT="$TEST_DIR/fake-pr-ready.sh" "$SWEEP" "$@" > "$TEST_DIR/out.log" 2>&1
}

cat > "$FIXTURE" <<'EOF'
[
  {"number": 11, "body": "<!-- SWARM_DRAFT_REASON: ci-pending sha=abc -->\n> ⏳ x\n<!-- /SWARM_DRAFT_REASON -->\nbody"},
  {"number": 12, "body": "<!-- SWARM_DRAFT_REASON: ci-unknown sha=abc -->\nbody"},
  {"number": 13, "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=abc -->\nbody"},
  {"number": 14, "body": "<!-- SWARM_DRAFT_REASON: review-block sha=abc -->\nbody"},
  {"number": 15, "body": "plain draft, no banner"},
  {"number": 16, "body": null},
  {"number": 17, "body": "prose quoting `<!-- SWARM_DRAFT_REASON: ci-pending sha=abc -->` mid-line"}
]
EOF

heading "Test 1: retries only ci-pending / ci-unknown drafts and reports each result"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(sort "$READY_LOG" | tr '\n' ' ')" = "11 12 " ] || red "expected pr-ready on 11 and 12 only, got: $(tr '\n' ' ' < "$READY_LOG")"
grep -qx '#11 ci-pending: readied' "$TEST_DIR/out.log" || red "expected readied line: $(cat "$TEST_DIR/out.log")"
grep -qx '#12 ci-unknown: still draft (exit 4)' "$TEST_DIR/out.log" || red "expected still-draft line: $(cat "$TEST_DIR/out.log")"
grep -qx '#13 ci-failing: needs a fix push (sha=abc)' "$TEST_DIR/out.log" || red "expected ci-failing report for #13: $(cat "$TEST_DIR/out.log")"
green "ci-failing, review-block, unbannered, null-body and mid-line-quoted drafts are left alone"

heading "Test 2: --dry-run lists candidates without running pr-ready"
run_sweep --dry-run || red "expected exit 0"
[ ! -s "$READY_LOG" ] || red "expected no pr-ready calls in dry run"
grep -qx '#11 ci-pending: would retry (dry run)' "$TEST_DIR/out.log" || red "expected dry-run line: $(cat "$TEST_DIR/out.log")"
green "dry run is read-only"

heading "Test 3: gh pr list failure exits 1"
rc=0; GH_LIST_FAILS=1 run_sweep || rc=$?
[ "$rc" -eq 1 ] || red "expected exit 1, got $rc"
green "list failure is reported, not swallowed"


# ============================================================================
# issue #635: stale waits — a draft whose Next line waits on an already-merged
# same-repo PR gets one stale-wait line; open triggers, non-Next prose and
# cross-repo refs stay silent; WATCH_STALE_WAIT_CHECK=0 turns it off.
# ============================================================================
cat > "$FIXTURE" <<'JSON'
[
  {"number": 21, "body": "> ⛔ **COORDINATOR HOLD** — renumber; fix brief queued to iss-1472.\n> **Next:** coordinator — send the renumber brief — waiting on #1461 merges\nrest"},
  {"number": 22, "body": "**Next:** worker iss-9 — rebase — waiting on #1500 to merge"},
  {"number": 23, "body": "prose: we were waiting on #1461 merges last week"},
  {"number": 24, "body": "**Next:** worker iss-9 — rebase — waiting on other/repo#1461 merges"}
]
JSON
cat > "$STATES" <<'JSON'
{"1461": {"state": "MERGED", "mergedAt": "2026-10-15T06:52:00Z"}, "1500": {"state": "OPEN", "mergedAt": null}}
JSON

heading "Test 4: Next line waiting on a merged PR is reported; open, prose and cross-repo are not"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(cat "$TEST_DIR/out.log")" = "#21 stale-wait: waiting on #1461, which merged at 2026-10-15T06:52:00Z" ] \
    || red "expected exactly one stale-wait line for #21: $(cat "$TEST_DIR/out.log")"
green "only the merged same-repo trigger on a Next line fires"

heading "Test 5: WATCH_STALE_WAIT_CHECK=0 turns the stale-wait check off"
WATCH_STALE_WAIT_CHECK=0 run_sweep || red "expected exit 0"
[ ! -s "$TEST_DIR/out.log" ] || red "expected no output with the check off: $(cat "$TEST_DIR/out.log")"
green "off-switch honoured"

heading "Test 6: --dry-run still reports ci-failing drafts (read-only)"
cat > "$FIXTURE" <<'JSON'
[{"number": 31, "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=deadbeef -->\nbody"}]
JSON
run_sweep --dry-run || red "expected exit 0"
grep -qx '#31 ci-failing: needs a fix push (sha=deadbeef)' "$TEST_DIR/out.log" || red "dry run lost ci-failing line: $(cat "$TEST_DIR/out.log")"
green "ci-failing reported in dry run"

heading "Test 7 (issue #729): head == banner sha is reported ci-failing and NOT retried"
cat > "$FIXTURE" <<'JSON'
[{"number": 41, "headRefOid": "0ddba110ddba11", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba110ddba11 -->\nbody"}]
JSON
run_sweep || red "expected exit 0"
grep -qx '#41 ci-failing: needs a fix push (sha=0ddba110ddba11)' "$TEST_DIR/out.log" || red "expected ci-failing line: $(cat "$TEST_DIR/out.log")"
[ ! -s "$READY_LOG" ] || red "unchanged red head must not be retried: $(cat "$READY_LOG")"
green "unchanged head reports red"

heading "Test 8 (issue #729): head moved is checked read-only; only verified red is reported, pr-ready never called"
: > "$TEST_DIR/checks.log"
printf '1\nlint\tfail\t1m\nunit\tpass\t2m\n' > "$TEST_DIR/checks.51"   # red
printf '8\nlint\tpending\t0\n' > "$TEST_DIR/checks.52"                    # pending
printf '0\nlint\tpass\t1m\n' > "$TEST_DIR/checks.53"                      # green
printf '1\nHTTP 403: Resource not accessible by personal access token\n' > "$TEST_DIR/checks.54"  # unreadable
printf '2\nboom\n' > "$TEST_DIR/checks.55"                                 # unexpected rc
cat > "$FIXTURE" <<'JSON'
[{"number": 51, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"},
 {"number": 52, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"},
 {"number": 53, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"},
 {"number": 54, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"},
 {"number": 55, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"}]
JSON
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
want='#51 ci-failing: needs a fix push (sha=feed5678)
#52 ci-failing-unconfirmed: live head not verifiably red (sha=feed5678)
#53 ci-failing-unconfirmed: live head not verifiably red (sha=feed5678)
#54 ci-failing-unconfirmed: live head not verifiably red (sha=feed5678)
#55 ci-failing-unconfirmed: live head not verifiably red (sha=feed5678)'
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "expected #51 red with the LIVE sha, others unconfirmed: $(cat "$TEST_DIR/out.log")"
[ ! -s "$READY_LOG" ] || red "pr-ready must never run on a moved head: $(cat "$READY_LOG")"
[ "$(sort "$TEST_DIR/checks.log" | tr '\n' ' ')" = "51 52 53 54 55 " ] || red "expected a checks read per moved PR: $(tr '\n' ' ' < "$TEST_DIR/checks.log")"
run_sweep --dry-run || red "expected exit 0"
grep -qx '#51 ci-failing: needs a fix push (sha=feed5678)' "$TEST_DIR/out.log" || red "dry run lost the moved-head red note"
[ ! -s "$READY_LOG" ] || red "dry run must not call pr-ready"
green "moved head: red notes with live sha; pending, green, unreadable, unexpected report ci-failing-unconfirmed (no note); no pr-ready"

heading "Test 8b (issue #536): a failed swarm/worker liveness status on a moved head is not red CI (real jq over gh pr checks --json)"
printf '1\n[{"name":"lint","bucket":"pass","link":"u"},{"name":"swarm/worker","bucket":"fail","link":""}]\n' > "$TEST_DIR/checks.56"  # only the dead-worker status failed
printf '1\n[{"name":"lint","bucket":"fail","link":"u"},{"name":"swarm/worker","bucket":"fail","link":""}]\n' > "$TEST_DIR/checks.57"  # lint really failed too
cat > "$FIXTURE" <<'JSON'
[{"number": 56, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"},
 {"number": 57, "headRefOid": "feed5678", "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=0ddba11 -->\nbody"}]
JSON
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
want='#56 ci-failing-unconfirmed: live head not verifiably red (sha=feed5678)
#57 ci-failing: needs a fix push (sha=feed5678)'
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "liveness failure misread: $(cat "$TEST_DIR/out.log")"
green "dead worker's failure status is not red CI; a real lint failure beside it still is"

heading "Test 9 (issue #757): banner-less green drafts are reported; held, banner, red, pending and empty-CI drafts are not"
G='[{"name":"unit","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"lint","status":"COMPLETED","conclusion":"SKIPPED"}]'
cat > "$FIXTURE" <<JSON
[{"number": 61, "headRefOid": "aaa111", "headRefName": "fix/issue-61", "body": "<!-- BLIND_MERGE_RISK: low -->\nbody", "statusCheckRollup": $G},
 {"number": 62, "headRefOid": "bbb222", "headRefName": "feat/issue-62", "body": "<!-- BLIND_MERGE_RISK: high -->\nbody", "statusCheckRollup": $G},
 {"number": 63, "headRefOid": "ccc333", "headRefName": "x", "body": "no marker", "statusCheckRollup": $G},
 {"number": 64, "headRefOid": "ddd444", "headRefName": "fix/issue-64", "body": "> ⛔ **COORDINATOR HOLD** — wait\nbody", "statusCheckRollup": $G},
 {"number": 65, "headRefOid": "eee555", "headRefName": "fix/issue-65", "body": "<!-- SWARM_DRAFT_REASON: review-block sha=eee555 -->\nbody", "statusCheckRollup": $G},
 {"number": 66, "headRefOid": "fff666", "headRefName": "fix/issue-66", "body": "body", "statusCheckRollup": [{"name":"unit","status":"COMPLETED","conclusion":"FAILURE"}]},
 {"number": 67, "headRefOid": "111777", "headRefName": "fix/issue-67", "body": "body", "statusCheckRollup": [{"name":"unit","status":"IN_PROGRESS"}]},
 {"number": 68, "headRefOid": "222888", "headRefName": "fix/issue-68", "body": "body", "statusCheckRollup": []},
 {"number": 69, "headRefOid": "333999", "headRefName": "fix/issue-69", "body": "body", "statusCheckRollup": [{"name":"unit","status":"COMPLETED","conclusion":"FAILURE","completedAt":"2026-01-01T00:00:00Z"},{"name":"unit","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-01-02T00:00:00Z"}]}]
JSON
: > "$TEST_DIR/states.json"; echo "{}" > "$STATES"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
want='#61 parked-green: banner-less draft, green CI (risk=low, issue=61, sha=aaa111)
#62 parked-green: banner-less draft, green CI (risk=high, issue=62, sha=bbb222)
#63 parked-green: banner-less draft, green CI (risk=unknown, issue=none, sha=ccc333)
#69 parked-green: banner-less draft, green CI (risk=unknown, issue=69, sha=333999)'
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "unexpected parked-green output: $(cat "$TEST_DIR/out.log")"
[ ! -s "$READY_LOG" ] || red "sweep itself must not run pr-ready for parked-green drafts: $(cat "$READY_LOG")"
run_sweep --dry-run || red "dry run failed"
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "dry run lost parked-green lines"
green "banner-less green drafts reported (read-only); held, bannered, red, pending, no-CI left alone; newest run per check wins"

heading "Test 10 (issue #808): ci-cancelled drafts are reported with a re-run hint, not retried"
cat > "$FIXTURE" <<'JSON'
[{"number": 71, "headRefOid": "cab0071", "body": "<!-- SWARM_DRAFT_REASON: ci-cancelled sha=cab0071 -->\nbody"},
 {"number": 72, "headRefOid": "newhead", "body": "<!-- SWARM_DRAFT_REASON: ci-cancelled sha=cab0072 -->\nbody"},
 {"number": 73, "body": "<!-- SWARM_DRAFT_REASON: ci-cancelled sha=cab0073 -->\nbody"}]
JSON
want='#71 ci-cancelled: CI was cancelled, re-run it (`gh run rerun <run-id>`), not a fix push (sha=cab0071)
#73 ci-cancelled: CI was cancelled, re-run it (`gh run rerun <run-id>`), not a fix push (sha=cab0073)'
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "unexpected ci-cancelled output: $(cat "$TEST_DIR/out.log")"
[ ! -s "$READY_LOG" ] || red "ci-cancelled must not call pr-ready: $(cat "$READY_LOG")"
run_sweep --dry-run || red "dry run failed"
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "dry run lost ci-cancelled lines"
green "cancelled drafts reported with re-run hint (moved head silent), never retried"


# ============================================================================
# issue #612: a refused PR is un-drafted and carries swarm-hold:ci, so the
# sweep must retry it by banner whatever its draft state, and the draft-only
# checks (parked-green) must not claim a ready PR or a labelled one.
# ============================================================================
heading "Test 10 (issue #612): a NON-draft PR labelled swarm-hold:ci with a ci-pending banner is retried; drafts parked the old way still are"
cat > "$FIXTURE" <<'JSON'
[{"number": 11, "isDraft": false, "labels": [{"name": "swarm-hold:ci"}], "body": "<!-- SWARM_DRAFT_REASON: ci-pending sha=abc -->\nbody"},
 {"number": 12, "isDraft": true, "labels": [], "body": "<!-- SWARM_DRAFT_REASON: ci-unknown sha=abc -->\nbody"},
 {"number": 13, "isDraft": false, "labels": [{"name": "swarm-hold:ci"}], "body": "<!-- SWARM_DRAFT_REASON: ci-failing sha=abc -->\nbody"},
 {"number": 14, "isDraft": false, "labels": [{"name": "swarm-hold:review"}], "body": "<!-- SWARM_DRAFT_REASON: review-block sha=abc -->\nbody"}]
JSON
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(sort "$READY_LOG" | tr '\n' ' ')" = "11 12 " ] || red "expected pr-ready on 11 (labelled, ready) and 12 (old-style draft): $(tr '\n' ' ' < "$READY_LOG")"
grep -qx '#13 ci-failing: needs a fix push (sha=abc)' "$TEST_DIR/out.log" || red "expected ci-failing report for the labelled PR #13: $(cat "$TEST_DIR/out.log")"
green "banner-driven retries and reports cover labelled non-drafts and old-style drafts alike"

heading "Test 11 (issue #612): parked-green is for banner-less DRAFTS only — a ready PR and a labelled draft are not reported"
G='[{"name":"unit","status":"COMPLETED","conclusion":"SUCCESS"}]'
cat > "$FIXTURE" <<JSON
[{"number": 71, "isDraft": true,  "labels": [], "headRefOid": "a71", "headRefName": "fix/issue-71", "body": "body", "statusCheckRollup": $G},
 {"number": 72, "isDraft": false, "labels": [], "headRefOid": "a72", "headRefName": "fix/issue-72", "body": "body", "statusCheckRollup": $G},
 {"number": 73, "isDraft": true,  "labels": [{"name": "swarm-hold:coordinator"}], "headRefOid": "a73", "headRefName": "fix/issue-73", "body": "body", "statusCheckRollup": $G}]
JSON
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(cat "$TEST_DIR/out.log")" = "#71 parked-green: banner-less draft, green CI (risk=unknown, issue=71, sha=a71)" ] \
    || red "expected only draft #71: $(cat "$TEST_DIR/out.log")"
green "ready and label-held PRs are not parked-green"

heading "Test 12 (issue #612): stale-wait covers drafts and label-held PRs, not an ordinary ready PR"
cat > "$FIXTURE" <<'JSON'
[{"number": 81, "isDraft": false, "labels": [{"name": "swarm-hold:coordinator"}], "body": "> **Next:** coordinator — send brief — waiting on #1461 merges"},
 {"number": 82, "isDraft": false, "labels": [], "body": "**Next:** worker iss-9 — rebase — waiting on #1461 merges"},
 {"number": 83, "isDraft": true, "labels": [], "body": "**Next:** worker iss-9 — rebase — waiting on #1461 merges"}]
JSON
cat > "$STATES" <<'JSON'
{"1461": {"state": "MERGED", "mergedAt": "2026-10-15T06:52:00Z"}}
JSON
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
want='#81 stale-wait: waiting on #1461, which merged at 2026-10-15T06:52:00Z
#83 stale-wait: waiting on #1461, which merged at 2026-10-15T06:52:00Z'
[ "$(cat "$TEST_DIR/out.log")" = "$want" ] || red "unexpected stale-wait output: $(cat "$TEST_DIR/out.log")"
green "stale waits reported for drafts and label-held PRs only"

heading "Test 13 (issue #984): a lone swarm-hold:ci with green CI and no banner is retried; anything else is left alone"
G='[{"name":"unit","status":"COMPLETED","conclusion":"SUCCESS"}]'
P='[{"name":"unit","status":"IN_PROGRESS","conclusion":""}]'
R='[{"name":"unit","status":"COMPLETED","conclusion":"FAILURE"}]'
CI='[{"name":"swarm-hold:ci"}]'
cat > "$FIXTURE" <<JSON
[{"number": 11, "isDraft": false, "labels": $CI, "body": "body", "statusCheckRollup": $G},
 {"number": 91, "isDraft": false, "labels": $CI, "body": "body", "statusCheckRollup": $P},
 {"number": 92, "isDraft": false, "labels": $CI, "body": "body", "statusCheckRollup": $R},
 {"number": 93, "isDraft": false, "labels": [{"name":"swarm-hold:ci"},{"name":"swarm-hold:coordinator"}], "body": "body", "statusCheckRollup": $G},
 {"number": 94, "isDraft": false, "labels": $CI, "body": "> ⛔ **COORDINATOR HOLD** — x\nbody", "statusCheckRollup": $G},
 {"number": 95, "isDraft": false, "labels": [{"name":"swarm-hold:review"}], "body": "body", "statusCheckRollup": $G},
 {"number": 96, "isDraft": false, "labels": $CI, "body": "body", "statusCheckRollup": []},
 {"number": 97, "isDraft": false, "labels": [], "body": "body", "statusCheckRollup": $G}]
JSON
echo '{}' > "$STATES"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(tr '\n' ' ' < "$READY_LOG")" = "11 " ] || red "expected pr-ready on 11 only, got: $(tr '\n' ' ' < "$READY_LOG")"
grep -qx '#11 ci-hold-green: readied' "$TEST_DIR/out.log" || red "expected readied line: $(cat "$TEST_DIR/out.log")"
green "pending, red, no-check, coordinator-held, bannered, review-held and unlabelled PRs keep their labels untouched"

heading "Test 14 (issue #984 cost): a hung review is started at most once per head across sweeps"
rm -rf "$TEST_DIR/state"
cat > "$TEST_DIR/hang-pr-ready.sh" <<HANG
#!/usr/bin/env bash
echo "start reuse=\${PR_READY_REUSE_REVIEW:-}" >> "$TEST_DIR/starts.log"
sleep 30
HANG
chmod +x "$TEST_DIR/hang-pr-ready.sh"
: > "$TEST_DIR/starts.log"
cat > "$FIXTURE" <<JSON
[{"number": 11, "isDraft": false, "labels": $CI, "body": "body", "headRefOid": "aaaaaaa1", "statusCheckRollup": $G}]
JSON
for i in 1 2; do
    READY_SWEEP_PR_READY_TIMEOUT=1 READY_SWEEP_STATE_DIR="$TEST_DIR/state" PATH="$TEST_DIR/shims:$PATH" PR_READY_SCRIPT="$TEST_DIR/hang-pr-ready.sh" "$SWEEP" > "$TEST_DIR/out.log" 2>&1 || red "sweep $i failed"
done
[ "$(wc -l < "$TEST_DIR/starts.log")" = "1" ] || red "expected 1 review start across 2 sweeps: $(cat "$TEST_DIR/starts.log")"
grep -q "reuse=1" "$TEST_DIR/starts.log" || red "sweep must set PR_READY_REUSE_REVIEW=1"
grep -q "retry already spent" "$TEST_DIR/out.log" || red "second sweep should report spent retry: $(cat "$TEST_DIR/out.log")"
# a new head earns a new attempt
sed -i s/aaaaaaa1/bbbbbbb2/ "$FIXTURE"
READY_SWEEP_PR_READY_TIMEOUT=1 READY_SWEEP_STATE_DIR="$TEST_DIR/state" PATH="$TEST_DIR/shims:$PATH" PR_READY_SCRIPT="$TEST_DIR/hang-pr-ready.sh" "$SWEEP" > "$TEST_DIR/out.log" 2>&1
[ "$(wc -l < "$TEST_DIR/starts.log")" = "2" ] || red "new head should allow one more start"
green "hung review: one start per head, none on repeat sweeps"

heading "Test 15 (issue #989): both shapes seen on PRs 987 and 988 clear within one sweep"
cat > "$FIXTURE" <<JSON
[{"number": 31, "isDraft": false, "labels": $CI, "body": "<!-- SWARM_DRAFT_REASON: ci-pending sha=aaaaaaa1 -->\\n> held\\n<!-- /SWARM_DRAFT_REASON -->\\nbody", "headRefOid": "aaaaaaa1", "statusCheckRollup": $G},
 {"number": 32, "isDraft": false, "labels": $CI, "body": "body", "headRefOid": "bbbbbbb2", "statusCheckRollup": $G}]
JSON
rm -rf "$TEST_DIR/state"; echo '{}' > "$STATES"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ "$(sort -n "$READY_LOG" | tr '\n' ' ')" = "31 32 " ] || red "expected pr-ready once on each of 31 and 32, got: $(tr '\n' ' ' < "$READY_LOG")"
grep -qx '#31 ci-pending: readied' "$TEST_DIR/out.log" || red "987 shape (ci-pending banner, CI went green): $(cat "$TEST_DIR/out.log")"
grep -qx '#32 ci-hold-green: readied' "$TEST_DIR/out.log" || red "988 shape (lone label, no banner): $(cat "$TEST_DIR/out.log")"
green "a ci-pending bannered PR and a bannerless lone swarm-hold:ci PR, both green, are each retried once in a single sweep"

heading "Test 16 (issue #1187): old SUCCESS + newer QUEUED rerun (zero completedAt) of one check is not green, in ci-hold-green and parked-green"
Q='[{"name":"unit","status":"COMPLETED","conclusion":"SUCCESS","completedAt":"2026-01-01T00:00:00Z"},{"name":"unit","status":"QUEUED","conclusion":"","completedAt":"0001-01-01T00:00:00Z"}]'
cat > "$FIXTURE" <<JSON
[{"number": 81, "isDraft": false, "labels": $CI, "body": "body", "headRefOid": "a81", "headRefName": "fix/issue-81", "statusCheckRollup": $Q},
 {"number": 82, "isDraft": true, "labels": [], "body": "body", "headRefOid": "a82", "headRefName": "fix/issue-82", "statusCheckRollup": $Q}]
JSON
rm -rf "$TEST_DIR/state"; echo '{}' > "$STATES"; : > "$READY_LOG"
run_sweep || red "expected exit 0: $(cat "$TEST_DIR/out.log")"
[ ! -s "$READY_LOG" ] || red "queued rerun must not read green; pr-ready ran on: $(tr '\n' ' ' < "$READY_LOG")"
! grep -q "parked-green" "$TEST_DIR/out.log" || red "queued rerun must not be parked-green: $(cat "$TEST_DIR/out.log")"
green "an unfinished rerun outranks an older SUCCESS: neither ci-hold-green nor parked-green fires"

green "ALL TESTS PASSED"
