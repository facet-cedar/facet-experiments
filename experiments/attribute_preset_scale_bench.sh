#!/usr/bin/env bash
# Attribute-count scaling x {Medium, Large, Big Data} preset benchmark for the
# in-process default-evaluator-vs-FACET comparison (src/bin/core_bench.rs),
# for results-table / paper use ("family of curves": one panel per preset,
# x-axis = attributes per subject/object entity).
#
# X-axis: |A| over {10, 20, 30, 40, 50} -- the same range as the existing
# Large-only attribute_scale_bench.sh, so the Large panel here is directly
# comparable with that experiment.
# Panels: the Medium/Large/Big Data presets from BENCHMARKING.md, each held at
# its OWN fixed entity count/shape. |A| is the x-axis and therefore OVERRIDES
# each preset's own attribute count (Medium's 3, Large's 10, Big Data's 50):
#   Medium:  250 entities (50+200),      10 policies,  AV=3,  env_size=5
#   Large: 2,500 entities (500+2000),  100 policies, AV=5,  env_size=20
#   Big Data:  100,000 entities (20K+80K), 100 policies, AV=32, env_size=1000
# Env attrs=2, env values=2,2, wildcard_prob=0.1 fixed throughout.
#
# attr_av is applied UNIFORMLY to every subject/object attribute regardless
# of how many attributes there are (matches the cited paper's own |AV|
# methodology, and matches attribute_scale_bench.sh).
#
# Every (preset, attrs) point is repeated across --repeats independent seeds
# (default 3), each with its own freshly-generated ABAC_Sak dataset.
#
# Output: one row per (preset, attrs, seed) to
# benchmark/results/attribute_preset_scale_bench.csv. Aggregate with
# scripts/aggregate_attribute_preset_scale_bench.py.
set -euo pipefail

# Resolve this repo's root, and the sibling checkouts it needs. Override any
# of these with environment variables or the matching flag.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BENCH="${CORE_BENCH:-$REPO_ROOT/target/release/core_bench}"

# Safety net: cap virtual memory and disable core dumps. Worst case (Big Data
# panel, 100K entities x 50 attrs = 5,000,000 entity-attribute pairs) is
# exactly the already-validated Big Data preset config -- 4GB is generous.
ulimit -v 4000000
ulimit -c 0

ATTR_COUNTS=(10 20 30 40 50)
PRESETS=(medium large bigdata)
REPEATS=3
THREADS=16
ITERATIONS=20000
WARMUP_REQUESTS=10
BUILD_TRIALS=3
REQUESTS=25000
RESULTS_DIR="${RESULTS_DIR:-$REPO_ROOT/results}"
DATA_DIR="bench_data_attrpreset_tmp"
ABAC_SAK_DIR="${ABAC_SAK_DIR:-$REPO_ROOT/../ABAC_Sak}"
ABAC_SAK_TMP="abac_sak_attrpreset_tmp"
QUICK=0

# Per-preset fixed shape (BENCHMARKING.md). ATTRS is NOT included here --
# it is the x-axis, overridden per iteration below.
declare -A SUBJECTS=( [medium]=50    [large]=500  [bigdata]=20000  )
declare -A OBJECTS=(  [medium]=200   [large]=2000 [bigdata]=80000  )
declare -A POLICIES=( [medium]=10    [large]=100  [bigdata]=100    )
declare -A ATTR_AV=(  [medium]=3     [large]=5    [bigdata]=32     )
declare -A ENV_SIZE=( [medium]=5     [large]=20   [bigdata]=1000   )

ENV_ATTRS=2
ENV_VALUES="2,2"
WILDCARD_PROB=0.1

usage() {
    cat <<'USAGE'
Usage: ./experiments/attribute_preset_scale_bench.sh [options]
  --repeats N            independent seeds per (preset, attrs) config (default 3)
  --threads N            worker threads passed to core_bench (default 16)
  --iterations N          requests timed per backend per run (default 20000)
  --warmup-requests N     untimed warmup requests per run (default 10)
  --build-trials N         from-scratch PolTree builds timed per run (default 3)
  --requests N             size of the generated request corpus per run (default 25000)
  --results-dir DIR        output directory (default <repo>/results)
  --abac-sak-dir DIR        path to the ABAC_Sak checkout (default ../ABAC_Sak)
  --presets "a b c"        subset of presets to run (default "medium large bigdata")
  --quick                   2 attr counts x 1 seed x small preset smoke test

Sweeps |A| over {10, 20, 30, 40, 50} at each of the Medium/Large/Big Data preset
shapes (each held at its own fixed entity count), repeated across --repeats
seeds. Full benchmark mode (build + query throughput/latency for both backends).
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
        --presets)          read -r -a PRESETS <<< "$2"; shift 2 ;;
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
    ATTR_COUNTS=(10 30)
    PRESETS=(medium)
    REPEATS=1
    ITERATIONS=2000
    REQUESTS=2000
fi

mkdir -p "$RESULTS_DIR"
OUT_CSV="${RESULTS_DIR}/attribute_preset_scale_bench.csv"

CORE_BENCH_HEADER=$("$CORE_BENCH" --csv-header)
echo "preset,attrs,seed,${CORE_BENCH_HEADER}" > "$OUT_CSV"

for preset in "${PRESETS[@]}"; do
  for attrs in "${ATTR_COUNTS[@]}"; do
    av="${ATTR_AV[$preset]}"
    sub_values=""
    for (( i = 0; i < attrs; i++ )); do
        if [[ -z "$sub_values" ]]; then sub_values="$av"; else sub_values="${sub_values},${av}"; fi
    done
    obj_values="$sub_values"

    for (( seed = 1; seed <= REPEATS; seed++ )); do
        echo "=== preset=${preset} attrs=${attrs} seed=${seed} ==="

        rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
        mkdir -p "$ABAC_SAK_TMP"

        python3 "$REPO_ROOT"/scripts/make_abac_sak_input.py \
            --subject-size "${SUBJECTS[$preset]}" --object-size "${OBJECTS[$preset]}" \
            --environment-size "${ENV_SIZE[$preset]}" \
            --subject-attrs "$attrs" --object-attrs "$attrs" --environment-attrs "$ENV_ATTRS" \
            --subject-values "$sub_values" --object-values "$obj_values" \
            --environment-values "$ENV_VALUES" \
            --permit-rules "${POLICIES[$preset]}" --seed "$seed" \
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

        echo "${preset},${attrs},${seed},${row}" >> "$OUT_CSV"
        echo "  preset=${preset} attrs=${attrs} seed=${seed} -> done"
    done
  done
done

rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
echo ""
echo "Done. Raw results -> ${OUT_CSV}"
