#!/usr/bin/env bash
# Concurrency scaling benchmark for the in-process stateless-vs-poltree
# comparison (src/bin/core_bench.rs), for results-table / paper use.
#
# Unlike core_scale_bench.sh (which varies dataset shape at a fixed thread
# count), this script fixes THREE dataset presets -- Medium, Large, Big Data,
# taken verbatim from the table in BENCHMARKING.md -- and, for each, sweeps
# --threads over {1, 2, 4, 8, 16} while holding the dataset fixed. Every
# (size, thread) point is repeated across --repeats independent seeds
# (default 3), regenerating the dataset once per (size, seed) pair and
# reusing it across all 5 thread values, rather than regenerating per
# thread point -- the dataset doesn't change, only core_bench's --threads
# flag does.
#
# Dataset generation is the same ABAC_Sak -> scripts/import_abac_sak.py
# pipeline used by core_scale_bench.sh; see that script's header comment
# and scripts/import_abac_sak.py's module docstring for the full mapping
# and design rationale (uniform attribute-value cardinality, no deny
# rules, wildcard_prob applied via --wildcard-prob, etc).
#
# We deliberately do NOT try to skip core_bench's from-scratch PolTree
# build-timing loop (--build-trials stays at its normal minimum of 1) --
# build cost is already fully separate from, and excluded from, the
# authorization/query timing and speedup columns this experiment cares
# about, so paying it once per invocation is a wall-clock cost to running
# this script, not a correctness or measurement concern. The disk-backed
# poltree cache (target/.cedar/poltree-cache, keyed by a hash of the
# dataset's policy/entity content) still means the *actual* benchmarked
# CachedAuthorizer only builds its query-time tree once per (size, seed) --
# the other 4 of the 5 per-thread invocations against that same dataset
# deserialize it instead of rebuilding.
#
# Output: one row per (size, thread, seed) to
# benchmark/results/concurrency_scale_bench.csv. Aggregate with
# scripts/aggregate_concurrency_bench.py for mean/stddev per (size, thread).
set -euo pipefail

# Resolve this repo's root, and the sibling checkouts it needs. Override any
# of these with environment variables or the matching flag.
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE_BENCH="${CORE_BENCH:-$REPO_ROOT/target/release/core_bench}"

# Safety net: cap virtual memory and disable core dumps for every process
# this script launches (Python generation steps and core_bench alike --
# ulimit is inherited by child processes). 6GB is generous headroom above
# the Big Data preset's measured ~1.9GB peak, but low enough that a runaway
# allocation aborts cleanly instead of exhausting system RAM/swap and
# crashing the whole machine (see BENCHMARKING.md's Big Data preset sizing --
# it was cut from 500K to 100K entities after exactly that happened during
# development). Core dumps are disabled so a crash doesn't also fill disk
# with multi-GB dump files.
ulimit -v 6000000
ulimit -c 0

THREADS_LIST=(1 2 4 8 16)
REPEATS=3
ITERATIONS=20000
WARMUP_REQUESTS=10
BUILD_TRIALS=1
REQUESTS=25000
RESULTS_DIR="${RESULTS_DIR:-$REPO_ROOT/results}"
DATA_DIR="bench_data_concurrency_tmp"
ABAC_SAK_DIR="${ABAC_SAK_DIR:-$REPO_ROOT/../ABAC_Sak}"
ABAC_SAK_TMP="abac_sak_concurrency_tmp"
QUICK=0

# Medium / Large / Big Data presets, matching the table in BENCHMARKING.md.
# Columns: subjects objects policies attrs attr_values env_size
SIZE_NAMES=(medium large bigdata)
declare -A SUBJECTS=( [medium]=50    [large]=500  [bigdata]=20000  )
declare -A OBJECTS=(  [medium]=200   [large]=2000 [bigdata]=80000  )
declare -A POLICIES=( [medium]=10    [large]=100  [bigdata]=100    )
declare -A ATTRS=(    [medium]=3     [large]=10   [bigdata]=50     )
declare -A ATTR_AV=(  [medium]=3     [large]=5    [bigdata]=32     )
declare -A ENV_SIZE=( [medium]=5     [large]=20   [bigdata]=1000   )

# Context dimension: fixed across every size (never swept here).
ENV_ATTRS=2
ENV_VALUES="2,2"
WILDCARD_PROB=0.1

usage() {
    cat <<'USAGE'
Usage: ./experiments/concurrency_scale_bench.sh [options]
  --threads-list "1,2,4,8,16"  comma-separated thread counts to sweep (default 1,2,4,8,16)
  --repeats N                   independent seeds per (size, threads) point (default 3)
  --iterations N                 requests timed per backend per run (default 20000)
  --warmup-requests N            untimed warmup requests per run (default 10)
  --build-trials N                from-scratch PolTree builds timed per run (default 1)
  --requests N                    size of the generated request corpus per (size, seed) (default 25000)
  --results-dir DIR               output directory (default <repo>/results)
  --abac-sak-dir DIR               path to the ABAC_Sak checkout (default ../ABAC_Sak)
  --quick                          small/1-seed/2-thread-value smoke test

Sweeps --threads over {1,2,4,8,16} at three fixed dataset presets (Medium,
Large, Big Data -- see BENCHMARKING.md), repeated across --repeats seeds.
USAGE
}

while [[ $# -gt 0 ]]; do
    case $1 in
        --threads-list)     IFS=',' read -ra THREADS_LIST <<< "$2"; shift 2 ;;
        --repeats)          REPEATS="$2";          shift 2 ;;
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
    SIZE_NAMES=(medium)
    THREADS_LIST=(1 4)
    REPEATS=1
    ITERATIONS=2000
    REQUESTS=2000
fi

mkdir -p "$RESULTS_DIR"
OUT_CSV="${RESULTS_DIR}/concurrency_scale_bench.csv"

CORE_BENCH_HEADER=$("$CORE_BENCH" --csv-header)
echo "size,seed,${CORE_BENCH_HEADER}" > "$OUT_CSV"

for size in "${SIZE_NAMES[@]}"; do
    subjects="${SUBJECTS[$size]}"
    objects="${OBJECTS[$size]}"
    policies="${POLICIES[$size]}"
    attrs="${ATTRS[$size]}"
    attr_av="${ATTR_AV[$size]}"
    env_size="${ENV_SIZE[$size]}"

    sub_values=""
    for (( i = 0; i < attrs; i++ )); do
        if [[ -z "$sub_values" ]]; then
            sub_values="$attr_av"
        else
            sub_values="${sub_values},${attr_av}"
        fi
    done
    obj_values="$sub_values"

    for (( seed = 1; seed <= REPEATS; seed++ )); do
        echo "=== ${size} seed=${seed} ==="

        rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
        mkdir -p "$ABAC_SAK_TMP"

        python3 "$REPO_ROOT"/scripts/make_abac_sak_input.py \
            --subject-size "$subjects" --object-size "$objects" --environment-size "$env_size" \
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

        for t in "${THREADS_LIST[@]}"; do
            row=$("$CORE_BENCH" \
                --data-dir "$DATA_DIR" \
                --threads "$t" --iterations "$ITERATIONS" --warmup-requests "$WARMUP_REQUESTS" \
                --build-trials "$BUILD_TRIALS" --csv)

            echo "${size},${seed},${row}" >> "$OUT_CSV"
            echo "  [${size}] seed=${seed} threads=${t} -> done"
        done
    done
done

rm -rf "$DATA_DIR" "$ABAC_SAK_TMP"
echo ""
echo "Done. Raw results -> ${OUT_CSV}"
echo "Aggregate with: python3 "$REPO_ROOT"/scripts/aggregate_concurrency_bench.py ${OUT_CSV}"
