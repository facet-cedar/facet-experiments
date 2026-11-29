#!/usr/bin/env bash
# Policy scaling benchmark for the in-process stateless-vs-poltree comparison
# (src/bin/core_bench.rs), for results-table / paper use.
#
# Sweeps |P| (policy count) over {10, 30, 100, 300, 1000} -- a log-evenly-
# spaced ("1-3-10") progression, capped at a realistic 1000 policies rather
# than the 100,000-policy extreme core_scale_bench.sh's own policy-scaling
# experiment goes to -- while holding every other dimension fixed at the
# Large preset from BENCHMARKING.md: 500 subjects, 2000 objects, 10
# attributes/entity (cardinality 5 each, applied uniformly), 20 environment
# instances (2 context attributes, cardinality 2 each), wildcard_prob=0.1.
#
# Every (policies) point is repeated across --repeats independent seeds
# (default 3), each with its own freshly-generated ABAC_Sak dataset (see
# scripts/import_abac_sak.py's module docstring for the full mapping).
#
# Output: one row per (policies, seed) to
# benchmark/results/policy_scale_bench.csv. Aggregate with
# scripts/aggregate_scale_bench.py-style grouping (see below) for
# mean/stddev per policy count.
set -euo pipefail

# Resolve this repo's root, and the sibling checkouts it needs. Override any
# of these with environment variables or the matching flag.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BENCH="${CORE_BENCH:-$REPO_ROOT/target/release/core_bench}"

# Safety net: cap virtual memory and disable core dumps for every process
# this script launches. Entity count/attributes stay fixed at Large's small
# scale (2,500 entities, 10 attrs) throughout this sweep, so this is mostly
# a habit carried over from the concurrency script rather than an expected
# necessity here -- but it's a cheap, harmless precaution.
ulimit -v 4000000
ulimit -c 0

POLICY_COUNTS=(10 30 100 300 1000)
REPEATS=3
THREADS=16
ITERATIONS=20000
WARMUP_REQUESTS=10
BUILD_TRIALS=3
REQUESTS=25000
RESULTS_DIR="${RESULTS_DIR:-$REPO_ROOT/results}"
DATA_DIR="bench_data_policy_tmp"
ABAC_SAK_DIR="${ABAC_SAK_DIR:-$REPO_ROOT/../ABAC_Sak}"
ABAC_SAK_TMP="abac_sak_policy_tmp"
QUICK=0

# Large preset baseline (BENCHMARKING.md), held fixed throughout.
SUBJECTS=500
OBJECTS=2000
ATTRS=10
ATTR_AV=5
ENV_SIZE=20
ENV_ATTRS=2
ENV_VALUES="2,2"
WILDCARD_PROB=0.1

usage() {
    cat <<'USAGE'
Usage: ./experiments/policy_scale_bench.sh [options]
  --repeats N            independent seeds per policy count (default 3)
  --threads N            worker threads passed to core_bench (default 16)
  --iterations N          requests timed per backend per run (default 20000)
  --warmup-requests N     untimed warmup requests per run (default 10)
  --build-trials N         from-scratch PolTree builds timed per run (default 3)
  --requests N             size of the generated request corpus per run (default 25000)
  --results-dir DIR        output directory (default <repo>/results)
  --abac-sak-dir DIR        path to the ABAC_Sak checkout (default ../ABAC_Sak)
  --quick                   1 seed / 2 policy counts smoke test

Sweeps |P| over {10, 30, 100, 300, 1000} at the Large preset's fixed
subject/object/attribute/environment shape, repeated across --repeats seeds.
USAGE
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --repeats)          REPEATS="$2";          shift 2 ;;
        --threads)          THREADS="$2";          shift 2 ;;
        --iterations)       ITERATIONS="$2";       shift 2 ;;
        --warmup-requests)  WARMUP_REQUESTS="$2";  shift 2 ;;
        --build-trials)     BUILD_TRIALS="$2";     shift 2 ;;
        --requests)         REQUESTS="$2";         shift 2 ;;
        --results-dir)      RESULTS_DIR="$2";      shift 2 ;;
        --abac-sak-dir)     ABAC_SAK_DIR="$2";      shift 2 ;;
        --quick)            QUICK=1;               shift 1 ;;
        -h|--help)          usage; exit 0 ;;
        *) echo "Unknown flag: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ ! -x "$CORE_BENCH" ]]; then
    echo "ERROR: release binaries not found. Run: cargo build --release" >&2
    exit 1
fi

if [[ ! -d "$ABAC_SAK_DIR" ]]; then
    echo "ERROR: ABAC_Sak checkout not found at $ABAC_SAK_DIR (pass --abac-sak-dir)." >&2
    exit 1
fi

if [[ "$QUICK" -eq 1 ]]; then
    POLICY_COUNTS=(10 100)
    REPEATS=1
    ITERATIONS=2000
    REQUESTS=2000
fi

mkdir -p "$RESULTS_DIR"
OUT_CSV="${RESULTS_DIR}/policy_scale_bench.csv"

CORE_BENCH_HEADER=$("$CORE_BENCH" --csv-header)
echo "seed,${CORE_BENCH_HEADER}" > "$OUT_CSV"

# attr_av is applied UNIFORMLY to every subject/object attribute (matches
# the cited paper's own |AV| methodology).
sub_values=""
for (( i = 0; i < ATTRS; i++ )); do
    if [[ -z "$sub_values" ]]; then
        sub_values="$ATTR_AV"
    else
        sub_values="${sub_values},${ATTR_AV}"
    fi
done
obj_values="$sub_values"

for policies in "${POLICY_COUNTS[@]}"; do
    for (( seed = 1; seed <= REPEATS; seed++ )); do
        echo "=== policies=${policies} seed=${seed} ==="

        rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
        mkdir -p "$ABAC_SAK_TMP"

        python3 "$REPO_ROOT"/scripts/make_abac_sak_input.py \
            --subject-size "$SUBJECTS" --object-size "$OBJECTS" --environment-size "$ENV_SIZE" \
            --subject-attrs "$ATTRS" --object-attrs "$ATTRS" --environment-attrs "$ENV_ATTRS" \
            --subject-values "$sub_values" --object-values "$obj_values" --environment-values "$ENV_VALUES" \
            --permit-rules "$policies" --seed "$seed" \
            --out "${ABAC_SAK_TMP}/input.json"

        (
            cd "$ABAC_SAK_DIR"
            ABAC_INPUT_JSON="$OLDPWD/${ABAC_SAK_TMP}/input.json" \
            ABAC_CONFIG_INI="$OLDPWD/${ABAC_SAK_TMP}/config.ini" \
                uv run python access_control/input.py
            ABAC_CONFIG_INI="$OLDPWD/${ABAC_SAK_TMP}/config.ini" \
            ABAC_OUTPUT_DIR="$OLDPWD/${ABAC_SAK_TMP}/outputs" \
                uv run python access_control/gen.py
        ) > /dev/null

        python3 "$REPO_ROOT"/scripts/import_abac_sak.py \
            --abac-sak-output "${ABAC_SAK_TMP}/outputs/output.json" \
            --out "$DATA_DIR" --requests "$REQUESTS" --seed "$seed" \
            --wildcard-prob "$WILDCARD_PROB" > /dev/null

        row=$("$CORE_BENCH" \
            --data-dir "$DATA_DIR" \
            --threads "$THREADS" --iterations "$ITERATIONS" --warmup-requests "$WARMUP_REQUESTS" \
            --build-trials "$BUILD_TRIALS" --csv)

        echo "${seed},${row}" >> "$OUT_CSV"
        echo "  policies=${policies} seed=${seed} -> done"
    done
done

rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
echo ""
echo "Done. Raw results -> ${OUT_CSV}"
