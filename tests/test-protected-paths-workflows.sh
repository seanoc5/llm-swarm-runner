#!/usr/bin/env bash
# Regression test for ADR 0010 / C6: .github/workflows/ must be protected by
# scripts/protected-paths-check.sh (exit 10), while ordinary files pass (exit 0).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
if [[ "$*" == *"/pulls/"*"/files"* ]]; then
  printf "%s\n" "${TEST_FILES:-README.md}"
  exit 0
fi
exit 1
GH
chmod +x "$TMP/bin/gh"

PATH="$TMP/bin:$PATH"

run_case() {
  local name="$1" files="$2" want_rc="$3"
  local rc=0 out=""
  out="$(TEST_FILES="$files" "$ROOT/scripts/protected-paths-check.sh" 42 2>&1)" || rc=$?
  if [ "$rc" -ne "$want_rc" ]; then
    echo "FAIL [$name]: expected rc=$want_rc, got rc=$rc" >&2
    echo "$out" >&2
    exit 1
  fi
  echo "PASS [$name]: rc=$rc"
}

run_case "ordinary-file-clean" "README.md" 0
run_case "workflow-added-protected" ".github/workflows/ci.yml" 10
run_case "workflow-nested-protected" "sub/.github/workflows/release.yaml" 10
run_case "workflow-case-insensitive" ".GITHUB/WORKFLOWS/Deploy.YML" 10
run_case "swarm-config-yml-protected" ".swarm/config.yml" 10
run_case "swarm-config-yaml-nested-protected" "sub/.swarm/config.yaml" 10
run_case "swarm-config-lookalike-clean" "docs/swarm/config.yml" 0
