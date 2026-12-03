#!/usr/bin/env bash
# Differential test of FACET's cached evaluator against Cedar's default
# evaluator (src/bin/drt.rs). Each run generates random small policy sets and
# sends every possible request to both evaluators; a run fails if any decision
# differs, or if FACET allows with determining policies that are not a
# non-empty subset of Cedar's.
#
# Four policy shapes, each over several seeds:
#   1. == and is scopes mixed, equality conditions only
#   2. == and is scopes mixed, with residual forbid and != policies
#   3. is scopes only, equality conditions only (shape of the benchmark data)
#   4. is scopes only, with residual forbid and != policies
#
# Exits with status 1 if any run fails a check.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DRT="${DRT:-$REPO_ROOT/target/release/drt}"

SETS=5000
SEEDS=5

usage() {
  cat <<USAGE
Usage: $0 [--sets N] [--seeds N] [--quick]
  --sets N    policy sets per run (default $SETS)
  --seeds N   seeds per policy shape (default $SEEDS)
  --quick     200 policy sets x 1 seed per shape, as a smoke test
Every policy set is checked on all 36 possible requests.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sets)  SETS="$2"; shift 2 ;;
    --seeds) SEEDS="$2"; shift 2 ;;
    --quick) SETS=200; SEEDS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
done

if [[ ! -x "$DRT" ]]; then
  echo "ERROR: $DRT not found; run 'cargo build --release' first, or set DRT" >&2
  exit 1
fi

ulimit -v 4000000

total_sets=0; total_requests=0; total_mismatch=0; total_reason=0; failed=0
run_shape() {
  local label="$1" base="$2"; shift 2
  echo "== $label"
  for ((i = 0; i < SEEDS; i++)); do
    local seed=$((base + i))
    local out rc=0
    out=$("$DRT" "$SETS" "$seed" "$@") || rc=$?
    echo "$out" | tail -1
    [[ $rc -ne 0 ]] && { failed=1; echo "$out" | head -n -1; }
    local line; line=$(echo "$out" | tail -1)
    total_sets=$((total_sets + $(grep -oP 'policy_sets=\K[0-9]+' <<<"$line")))
    total_requests=$((total_requests + $(grep -oP 'requests_checked=\K[0-9]+' <<<"$line")))
    total_mismatch=$((total_mismatch + $(grep -oP 'decision_mismatches=\K[0-9]+' <<<"$line")))
    total_reason=$((total_reason + $(grep -oP 'reason_not_subset=\K[0-9]+' <<<"$line")))
  done
}

run_shape "== and is scopes, equality only"          1000 --equality-only
run_shape "== and is scopes, with residual policies"  2000
run_shape "is scopes only, equality only"             3000 --equality-only --is-scopes-only
run_shape "is scopes only, with residual policies"    4000 --is-scopes-only

echo
echo "TOTAL policy_sets=$total_sets requests_checked=$total_requests decision_mismatches=$total_mismatch reason_not_subset=$total_reason"
exit $failed
