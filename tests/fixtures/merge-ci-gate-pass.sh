#!/usr/bin/env bash
# Test fixture: stands in for scripts/merge-ci-gate.sh (failed-check gate) in
# suites whose gh stub doesn't model statusCheckRollup. Callers honour it only
# with SWARM_MERGE_TEST_HOOKS=1. The gate itself is covered by test-merge-ci-gate.sh.
echo "merge-ci-gate: result=pass head=stub"
exit 0
