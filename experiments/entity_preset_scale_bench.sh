#!/usr/bin/env bash
# Entity scaling x {Medium, Large, Big Data} preset benchmark for the
# in-process stateless-vs-poltree comparison (src/bin/core_bench.rs), for
# results-table / paper use ("family of curves": one line per preset,
# x-axis = entity count).
#
# X-axis: |U|+|O| (total entities) over {5K, 20K, 50K, 100K, 200K}, split
# 1:5 subjects:total (matching the existing entity-scaling convention).
# Lines: the Medium/Large/Big Data presets from BENCHMARKING.md, each holding
# its OWN policies/attrs/AV-cardinality/env-size fixed while entities is
# overridden to the swept x-axis value:
#   Medium:  10 policies,  3 attrs, AV=3,  env_size=5
#   Large: 100 policies, 10 attrs, AV=5,  env_size=20
#   Big Data:  100 policies, 30 attrs (overridden from Big Data's own 50 -- see
#           below), AV=32, env_size=1000
# Env attrs=2, env values=2,2, wildcard_prob=0.1 fixed throughout.
#
# Big Data's attrs is deliberately capped at 30 here (not its own preset value
# of 50): the worst point in this sweep is 200K entities x attrs, and
# 200K x 30 = 6,000,000 entity-attribute pairs matches what the
# Entities x Attributes combination experiment already validated as safe;
# 200K x 50 = 10,000,000 pairs was not tested and would roughly double that.
#
# Unlike the three build-only combination experiments, this runs the FULL
# benchmark (real request corpus, both backends' query throughput/latency),
# not just build time, and is repeated across --repeats independent seeds
# (default 3) per (entities, preset) config.
#
# Output: one row per (entities, preset, seed) to
# benchmark/results/entity_preset_scale_bench.csv. Aggregate with
# scripts/aggregate_entity_preset_scale_bench.py for mean/stddev per
# (preset, entities).
set -euo pipefail

# Resolve this repo's root, and the sibling checkouts it needs. Override any
# of these with environment variables or the matching flag.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BENCH="${CORE_BENCH:-$REPO_ROOT/target/release/core_bench}"

# Safety net: cap virtual memory and disable core dumps. Worst case (Big Data
# line, 200K entities x 30 attrs = 6,000,000 entity-attribute pairs) matches
# the already-validated Entities x Attributes combination experiment; 6GB
# gives a bit more headroom than that build-only script since this one also
# builds and holds the full CachedAuthorizer and runs real query loops.
ulimit -v 6000000
ulimit -c 0

ENTITY_TOTALS=(5000 20000 50000 100000 200000)
PRESETS=(medium large bigdata)
REPEATS=3
THREADS=16
ITERATIONS=20000
WARMUP_REQUESTS=10
BUILD_TRIALS=3
REQUESTS=25000
RESULTS_DIR="${RESULTS_DIR:-$REPO_ROOT/results}"
DATA_DIR="bench_data_entpreset_tmp"
ABAC_SAK_DIR="${ABAC_SAK_DIR:-$REPO_ROOT/../ABAC_Sak}"
ABAC_SAK_TMP="abac_sak_entpreset_tmp"
QUICK=0

# Per-preset fixed shape (BENCHMARKING.md), except Big Data's attrs (see
# header comment above). Entities is NOT included here -- it's the x-axis,
# overridden per iteration below.
declare -A POLICIES=( [medium]=10  [large]=100  [bigdata]=100  )
declare -A ATTRS=(    [medium]=3   [large]=10   [bigdata]=30   )
declare -A ATTR_AV=(  [medium]=3   [large]=5    [bigdata]=32   )
declare -A ENV_SIZE=( [medium]=5   [large]=20   [bigdata]=1000 )

ENV_ATTRS=2
ENV_VALUES="2,2"
WILDCARD_PROB=0.1

usage() {
    cat <<'USAGE'
Usage: ./experiments/entity_preset_scale_bench.sh [options]
  --repeats N            independent seeds per (entities, preset) config (default 3)
  --threads N            worker threads passed to core_bench (default 16)
  --iterations N          requests timed per backend per run (default 20000)
  --warmup-requests N     untimed warmup requests per run (default 10)
  --build-trials N         from-scratch PolTree builds timed per run (default 3)
  --requests N             size of the generated request corpus per run (default 25000)
  --results-dir DIR        output directory (default <repo>/results)
  --abac-sak-dir DIR        path to the ABAC_Sak checkout (default ../ABAC_Sak)
  --quick                   2 entity totals x 1 seed smoke test

Sweeps total entities over {5K, 20K, 50K, 100K, 200K} at each of the
Medium/Large/Big Data preset shapes (Big Data's attrs capped at 30 -- see header
comment), repeated across --repeats seeds. Full benchmark mode (build +
query throughput/latency for both backends), not build-only.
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
    ENTITY_TOTALS=(5000 20000)
    REPEATS=1
    ITERATIONS=2000
    REQUESTS=2000
fi

mkdir -p "$RESULTS_DIR"
OUT_CSV="${RESULTS_DIR}/entity_preset_scale_bench.csv"

CORE_BENCH_HEADER=$("$CORE_BENCH" --csv-header)
echo "preset,seed,${CORE_BENCH_HEADER}" > "$OUT_CSV"

for preset in "${PRESETS[@]}"; do
    policies="${POLICIES[$preset]}"
    attrs="${ATTRS[$preset]}"
    attr_av="${ATTR_AV[$preset]}"
    env_size="${ENV_SIZE[$preset]}"

    # attr_av is applied UNIFORMLY to every subject/object attribute.
    sub_values=""
    for (( i = 0; i < attrs; i++ )); do
        if [[ -z "$sub_values" ]]; then
            sub_values="$attr_av"
        else
            sub_values="${sub_values},${attr_av}"
        fi
    done
    obj_values="$sub_values"

    for n_ent in "${ENTITY_TOTALS[@]}"; do
        n_subjects=$(( n_ent / 5 ))
        n_objects=$(( n_ent - n_subjects ))

        for (( seed = 1; seed <= REPEATS; seed++ )); do
            echo "=== preset=${preset} entities=${n_ent} seed=${seed} ==="

            rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
            mkdir -p "$ABAC_SAK_TMP"

            python3 "$REPO_ROOT"/scripts/make_abac_sak_input.py \
                --subject-size "$n_subjects" --object-size "$n_objects" --environment-size "$env_size" \
                --subject-attrs "$attrs" --object-attrs "$attrs" --environment-attrs "$ENV_ATTRS" \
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

            echo "${preset},${seed},${row}" >> "$OUT_CSV"
            echo "  preset=${preset} entities=${n_ent} seed=${seed} -> done"
        done
    done
done

rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
echo ""
echo "Done. Raw results -> ${OUT_CSV}"
