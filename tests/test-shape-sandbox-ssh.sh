#!/usr/bin/env bash
#
#
# test-shape-sandbox-ssh.sh — workers get no SSH identity by default (#638).
#
# The operator's ~/.ssh key logs in to other hosts (live kdeyoga), so sandbox.sh
# no longer mounts ~/.ssh or forwards the agent unless SANDBOX_SSH=1. Git over
# github.com is rewritten to HTTPS (authenticated by GH_TOKEN) with env-based
# git config, and signing is turned off because the signing key is the SSH key.
#
# CI-safe: docker and gh are PATH-stubbed, HOME is a temp dir.
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SANDBOX="$REPO_ROOT/sandbox.sh"
PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; [ $# -gt 1 ] && printf '      %s\n' "$2"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
STUB="$TMP/stub"
mkdir -p "$STUB"
cat > "$STUB/docker" <<'STUB_EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "run" ]; then
    printf '%s\n' "$@" > "$ARGV_FILE"
fi
exit 0
STUB_EOF
printf '#!/usr/bin/env bash\nexit 1\n' > "$STUB/gh"
chmod +x "$STUB/docker" "$STUB/gh"

PROJECT="$TMP/project"
mkdir -p "$PROJECT"
git -C "$PROJECT" init -q 2>/dev/null
FAKE_HOME="$TMP/home"
mkdir -p "$FAKE_HOME/.ssh"
printf '{}\n' > "$FAKE_HOME/.claude.json"
printf '[user]\n\tname = Host Human\n' > "$FAKE_HOME/.gitconfig"

run_sandbox() {
    ARGV_FILE="$TMP/argv.txt"
    rm -f "$ARGV_FILE"
    env -i PATH="$STUB:/usr/bin:/bin" HOME="$FAKE_HOME" TERM=dumb \
        ARGV_FILE="$ARGV_FILE" "$@" \
        bash "$SANDBOX" "$PROJECT" bash true >/dev/null 2>&1
    cat "$ARGV_FILE" 2>/dev/null
}
# Here-strings, not `printf | grep -q`: grep -q exits on first match and a
# still-writing printf dies of SIGPIPE, failing the pipeline under pipefail (#1150).
argv_has() { grep -qxF -- "$2" <<<"$1"; }
argv_grep() { grep -q -- "$2" <<<"$1"; }

echo ""
echo "=== sandbox ssh shape (#638) ==="
echo ""

ARGV="$(run_sandbox SSH_AUTH_SOCK=/tmp/fake-agent.sock)"
if [ -z "$ARGV" ]; then
    bad "default run reached docker run" "no argv captured"
else
    if argv_grep "$ARGV" '\.ssh'; then
        bad "1. default: ~/.ssh is not mounted" "$(printf '%s\n' "$ARGV" | grep '\.ssh')"
    else
        ok "1. default: ~/.ssh is not mounted"
    fi
    if argv_grep "$ARGV" 'SSH_AUTH_SOCK\|ssh-agent'; then
        bad "2. default: agent is not forwarded" "$(printf '%s\n' "$ARGV" | grep 'SSH_AUTH_SOCK\|ssh-agent')"
    else
        ok "2. default: agent is not forwarded (SSH_AUTH_SOCK unset in container)"
    fi
    if argv_has "$ARGV" "GIT_CONFIG_COUNT=5" \
       && argv_has "$ARGV" "GIT_CONFIG_KEY_0=url.https://github.com/.insteadOf" \
       && argv_has "$ARGV" "GIT_CONFIG_VALUE_0=git@github.com:" \
       && argv_has "$ARGV" "GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf" \
       && argv_has "$ARGV" "GIT_CONFIG_VALUE_1=ssh://git@github.com/"; then
        ok "3. default: both github SSH remote forms are rewritten to HTTPS"
    else
        bad "3. default: github SSH remotes rewritten to HTTPS" "$(printf '%s\n' "$ARGV" | grep GIT_CONFIG | tr '\n' ' ')"
    fi
    if argv_has "$ARGV" "GIT_CONFIG_KEY_2=commit.gpgsign" && argv_has "$ARGV" "GIT_CONFIG_VALUE_2=false"; then
        ok "4. default: commit signing disabled (the signing key is the SSH key)"
    else
        bad "4. default: commit signing disabled" "$(printf '%s\n' "$ARGV" | grep GIT_CONFIG | tr '\n' ' ')"
    fi
fi

ARGV="$(run_sandbox SANDBOX_SSH=1 SSH_AUTH_SOCK=/tmp/fake-agent.sock)"
if argv_has "$ARGV" "$FAKE_HOME/.ssh:/home/sandbox/.ssh:ro" \
   && argv_has "$ARGV" "$FAKE_HOME/.ssh:$FAKE_HOME/.ssh:ro" \
   && argv_has "$ARGV" "SSH_AUTH_SOCK=/tmp/ssh-agent.sock"; then
    ok "5. SANDBOX_SSH=1 restores both ~/.ssh mounts and agent forwarding"
else
    bad "5. SANDBOX_SSH=1 restores today's behaviour" "$(printf '%s\n' "$ARGV" | grep -i 'ssh' | tr '\n' ' ')"
fi
if argv_grep "$ARGV" 'insteadOf\|gpgsign'; then
    bad "6. SANDBOX_SSH=1 adds no HTTPS rewrite or signing override" "$(printf '%s\n' "$ARGV" | grep 'insteadOf\|gpgsign')"
else
    ok "6. SANDBOX_SSH=1 adds no HTTPS rewrite or signing override"
fi

# A caller's own GIT_CONFIG_* entries must survive: ours append after them.
ARGV="$(run_sandbox GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=foo.bar GIT_CONFIG_VALUE_0=baz)"
if argv_has "$ARGV" "GIT_CONFIG_COUNT=6" && argv_has "$ARGV" "GIT_CONFIG_KEY_0" \
   && argv_has "$ARGV" "GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf"; then
    ok "7. caller's GIT_CONFIG_* entries are kept; sandbox entries append after them"
else
    bad "7. caller's GIT_CONFIG_* entries are kept" "$(printf '%s\n' "$ARGV" | grep GIT_CONFIG | tr '\n' ' ')"
fi

# SANDBOX_SSH set in a project .swarm/.env must reach worker windows, which
# only get the vars provision-worker.sh hands over in PASS_VARS.
if grep -qE '^[[:space:]]+.*\bSANDBOX_SSH\b' "$REPO_ROOT/scripts/provision-worker.sh"; then
    ok "8. SANDBOX_SSH is in provision-worker.sh PASS_VARS (per-project knob reaches workers)"
else
    bad "8. SANDBOX_SSH is in provision-worker.sh PASS_VARS"
fi

# A project with a worktrees/ admin dir takes the gc.auto lockdown branch;
# gc.auto must still go out, alongside the SSH entries, with one count.
WT_MAIN="$TMP/wtmain"; mkdir -p "$WT_MAIN"
git -C "$WT_MAIN" init -q 2>/dev/null
git -C "$WT_MAIN" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init 2>/dev/null
git -C "$WT_MAIN" worktree add -q "$TMP/wtlinked" -b wtb 2>/dev/null
PROJECT="$TMP/wtlinked"
ARGV="$(run_sandbox)"
if argv_has "$ARGV" "GIT_CONFIG_COUNT=6" && argv_has "$ARGV" "GIT_CONFIG_KEY_0=gc.auto" && argv_has "$ARGV" "GIT_CONFIG_VALUE_0=0" \
   && argv_has "$ARGV" "GIT_CONFIG_KEY_1=url.https://github.com/.insteadOf"; then
    ok "9. worktree project: gc.auto=0 still emitted, with the SSH entries, one count"
else
    bad "9. worktree project: gc.auto=0 still emitted" "$(printf '%s\n' "$ARGV" | grep GIT_CONFIG | tr '\n' ' ')"
fi

ARGV="$(run_sandbox)"
if argv_grep "$ARGV" "^GIT_CONFIG_KEY_[0-9]*=credential.https://github.com.helper$" && argv_has "$ARGV" "GIT_CONFIG_VALUE_5=!gh auth git-credential"; then
    ok "10. default: gh credential helper is set in the container, not left to the host gitconfig"
else
    bad "10. default: gh credential helper set" "$(printf '%s\n' "$ARGV" | grep GIT_CONFIG | tr '\n' ' ')"
fi

# #918: a host gitconfig with an https->ssh insteadOf must not reach the
# container; a filtered copy (insteadOf/pushInsteadOf stripped, rest kept) is
# mounted instead. SANDBOX_SSH=1 mounts the raw file.
PROJECT="$TMP/project"
printf '[user]\n\tname = Host Human\n[url "git@github.com:"]\n\tinsteadOf = https://github.com/\n[url "ssh://x/"]\n\tpushInsteadOf = https://x/\n[url "https://mirror.example/"]\n\tinsteadOf = https://upstream.example/\n[core]\n\teditor = vi\n' > "$FAKE_HOME/.gitconfig"
chmod 600 "$FAKE_HOME/.gitconfig"
ARGV="$(run_sandbox)"
FILTERED="$FAKE_HOME/.claude-sandbox-configs/gitconfig.filtered"
if argv_has "$ARGV" "$FILTERED:/home/sandbox/.gitconfig:ro" && [ -f "$FILTERED" ] \
   && ! grep -qi 'git@github.com:\|ssh://x/' "$FILTERED" && grep -q 'Host Human' "$FILTERED" && grep -q 'editor = vi' "$FILTERED"; then
    ok "11. default: mounted gitconfig has insteadOf/pushInsteadOf stripped, other settings kept"
else
    bad "11. default: filtered gitconfig mounted" "$(cat "$FILTERED" 2>/dev/null | tr '\n' ' ')"
fi
# https->https rewrites don't break push: they must survive the filter.
if grep -q 'https://upstream.example/' "$FILTERED" && ! grep -q 'git@github.com:\|ssh://x/' "$FILTERED"; then
    ok "11b. filter strips only ssh-target rewrites; https->https rule kept"
else
    bad "11b. filter is narrow" "$(tr '\n' ' ' < "$FILTERED")"
fi
# A 600 host file must not become more readable in the copy.
if [ "$(stat -c %a "$FILTERED")" = "600" ]; then
    ok "11c. filtered copy keeps the source mode (600), not world-readable"
else
    bad "11c. filtered copy mode" "$(stat -c %a "$FILTERED")"
fi
if grep -q 'insteadOf' "$FAKE_HOME/.gitconfig"; then
    ok "12. host ~/.gitconfig itself is untouched"
else
    bad "12. host ~/.gitconfig itself is untouched"
fi
# Copy failure: warn once, fall back to the raw file (spawn must not abort).
printf '#!/bin/bash\ncase "$*" in *"/.gitconfig "*) exit 1;; esac\nexec /bin/cp "$@"\n' > "$STUB/cp"; chmod +x "$STUB/cp"
WARN="$(env -i PATH="$STUB:/usr/bin:/bin" HOME="$FAKE_HOME" TERM=dumb ARGV_FILE="$TMP/argv2.txt" \
    bash "$SANDBOX" "$PROJECT" bash true 2>&1 >/dev/null </dev/null | grep -c 'WARNING: could not')"
if [ "$WARN" -ge 1 ] && grep -qxF "$FAKE_HOME/.gitconfig:/home/sandbox/.gitconfig:ro" "$TMP/argv2.txt"; then
    ok "13a. filter failure warns and mounts the raw ~/.gitconfig"
else
    bad "13a. filter failure warns and falls back" "warnings=$WARN"
fi
rm -f "$STUB/cp"
ARGV="$(run_sandbox SANDBOX_SSH=1)"
if argv_has "$ARGV" "$FAKE_HOME/.gitconfig:/home/sandbox/.gitconfig:ro"; then
    ok "13. SANDBOX_SSH=1 mounts the raw ~/.gitconfig"
else
    bad "13. SANDBOX_SSH=1 mounts the raw ~/.gitconfig"
fi

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
