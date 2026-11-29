#!/usr/bin/env bash
# Entities x Policies combination benchmark for the in-process
# default-evaluator-vs-FACET comparison (src/main.rs), for
# results-table / paper use ("family of curves": one line per policy
# count, x-axis = entity count).
#
# X-axis: |U|+|O| (total entities) over {5K, 20K, 50K, 100K, 200K}, split
# 1:5 subjects:total (matching the existing entity-scaling convention).
# Lines: |P| (policy count) in {10, 30, 100} -- the first three points of
# the policy-scaling sweep (low, mid, and the Medium baseline itself).
# Everything else held at the Medium preset (README.md, Configurations): 10
# attributes/entity (cardinality 5, applied uniformly), 20 environment
# instances (2 context attributes, cardinality 2 each), wildcard_prob=0.1.
#
# This experiment only cares about PolTree build cost (build_mean_ms etc),
# not query throughput/latency -- so core_bench runs with --build-only,
# which skips constructing the default evaluator, the backend-parity
# check, and both query benchmark loops entirely. The generated request
# corpus is shrunk to a nominal size since core_bench never reads it in
# this mode.
#
# Unlike the single-dimension sweeps, this is 1 seed per (entities,
# policies) config -- the "lines" dimension substitutes for seed-averaging
# here, matching how this family-of-curves plot will actually be read.
#
# Output: one row per (entities, policies) to
# benchmark/results/entity_policy_combo_bench.csv. No aggregation step --
# with 1 seed per config, each row already IS the final data point for that
# (entities, policies) pair.
set -euo pipefail

# Resolve this repo's root, and the sibling checkouts it needs. Override any
# of these with environment variables or the matching flag.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BENCH="${CORE_BENCH:-$REPO_ROOT/target/release/core_bench}"

# Safety net: cap virtual memory and disable core dumps. Worst case here is
# 200K entities x 10 attrs = 2,000,000 entity-attribute pairs, well under
# the already-validated Large preset's 5,000,000-pair / 1.91GB peak -- 4GB
# is generous headroom.
ulimit -v 4000000
ulimit -c 0

ENTITY_TOTALS=(5000 20000 50000 100000 200000)
POLICY_LINES=(10 30 100)
BUILD_TRIALS=3
REQUESTS=10
RESULTS_DIR="${RESULTS_DIR:-$REPO_ROOT/results}"
DATA_DIR="bench_data_entpol_tmp"
ABAC_SAK_DIR="${ABAC_SAK_DIR:-$REPO_ROOT/../ABAC_Sak}"
ABAC_SAK_TMP="abac_sak_entpol_tmp"
QUICK=0
SEED=1

# Medium preset baseline (README.md, Configurations), held fixed throughout.
ATTRS=10
ATTR_AV=5
ENV_SIZE=20
ENV_ATTRS=2
ENV_VALUES="2,2"
WILDCARD_PROB=0.1

usage() {
    cat <<'USAGE'
Usage: ./experiments/entity_policy_combo_bench.sh [options]
  --build-trials N         from-scratch PolTree builds timed per run (default 3)
  --results-dir DIR        output directory (default <repo>/results)
  --abac-sak-dir DIR        path to the ABAC_Sak checkout (default ../ABAC_Sak)
  --quick                   2 entity totals x 2 policy lines smoke test

Sweeps total entities over {5K, 20K, 50K, 100K, 200K} at each of 3 fixed
policy counts {10, 30, 100} (one curve per policy count), 1 seed per
config. Build-time only -- no query benchmarking (see header comment).
USAGE
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --build-trials)     BUILD_TRIALS="$2";     shift 2 ;;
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
    ENTITY_TOTALS=(5000 20000)
    POLICY_LINES=(10 100)
fi

mkdir -p "$RESULTS_DIR"
OUT_CSV="${RESULTS_DIR}/entity_policy_combo_bench.csv"

CORE_BENCH_HEADER=$("$CORE_BENCH" --build-only --csv-header)
echo "${CORE_BENCH_HEADER}" > "$OUT_CSV"

# attr_av is applied UNIFORMLY to every subject/object attribute.
sub_values=""
for (( i = 0; i < ATTRS; i++ )); do
    if [[ -z "$sub_values" ]]; then
        sub_values="$ATTR_AV"
    else
        sub_values="${sub_values},${ATTR_AV}"
    fi
done
obj_values="$sub_values"

for n_ent in "${ENTITY_TOTALS[@]}"; do
    n_subjects=$(( n_ent / 5 ))
    n_objects=$(( n_ent - n_subjects ))

    for policies in "${POLICY_LINES[@]}"; do
        echo "=== entities=${n_ent} policies=${policies} ==="

        rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
        mkdir -p "$ABAC_SAK_TMP"

        python3 "$REPO_ROOT"/scripts/make_abac_sak_input.py \
            --subject-size "$n_subjects" --object-size "$n_objects" --environment-size "$ENV_SIZE" \
            --subject-attrs "$ATTRS" --object-attrs "$ATTRS" --environment-attrs "$ENV_ATTRS" \
            --subject-values "$sub_values" --object-values "$obj_values" --environment-values "$ENV_VALUES" \
            --permit-rules "$policies" --seed "$SEED" \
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
            --out "$DATA_DIR" --requests "$REQUESTS" --seed "$SEED" \
            --wildcard-prob "$WILDCARD_PROB" > /dev/null

        row=$("$CORE_BENCH" \
            --data-dir "$DATA_DIR" --build-only --build-trials "$BUILD_TRIALS" --csv)

        echo "${row}" >> "$OUT_CSV"
        echo "  entities=${n_ent} policies=${policies} -> done"
    done
done

rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
echo ""
echo "Done. Raw results -> ${OUT_CSV}"
