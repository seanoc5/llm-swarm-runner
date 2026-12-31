#!/usr/bin/env bash
# test-dockerfile-go-version.sh — #1356: the Go version baked into the worker
# image (Dockerfile ARG GO_VERSION) must equal the `go` line in go.mod, else a
# worker's `go test` runs a different toolchain than the module declares.
# DOCKERFILE / GOMOD env vars override the paths (used to test the test).
set -euo pipefail
green() { printf '\033[32m✓ %s\033[0m\n' "$*"; }
red()   { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DF="${DOCKERFILE:-$ROOT/Dockerfile}"; GM="${GOMOD:-$ROOT/go.mod}"
mod="$(awk '$1=="go"{print $2; exit}' "$GM")"
img="$(sed -n 's/^ARG GO_VERSION=\(.*\)$/\1/p' "$DF")"
[ -n "$mod" ] || red "go.mod has no go line"
[ -n "$img" ] || red "Dockerfile has no ARG GO_VERSION="
[ "$mod" = "$img" ] && green "Dockerfile GO_VERSION ($img) matches go.mod ($mod)" \
    || red "Dockerfile GO_VERSION ($img) differs from go.mod ($mod)"
sha="$(sed -n 's/^ARG GO_SHA256=\(.*\)$/\1/p' "$DF")"
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] && green "GO_SHA256 is a 64-hex checksum" || red "GO_SHA256 missing or malformed: [$sha]"
