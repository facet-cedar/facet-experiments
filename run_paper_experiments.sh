#!/usr/bin/env bash
# Runs the experiments reported in the FACET paper, in figure order, and
# aggregates each one.
#
#   Figure 3     Policy scaling        policy_scale_bench.sh
#   Figures 4,5  Attribute scaling     attribute_preset_scale_bench.sh
#   Figure 6     Build cost            entity_{policy,attribute,av}_combo_bench.sh
#   Figure 7     Entity scaling        entity_preset_scale_bench.sh
#   Figure 8     Concurrency scaling   concurrency_scale_bench.sh
#
# See README.md for setup and for the environment variables that locate the
# core_bench binary and the ABAC_Sak checkout.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

QUICK=""; ONLY=""
usage() { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
    case $1 in
        --quick) QUICK="--quick"; shift ;;
        --only)  ONLY="$2"; shift 2 ;;
        --list)  printf '%s\n' policy attribute build entity concurrency; exit 0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown flag: $1" >&2; usage; exit 1 ;;
    esac
done

wanted() { [[ -z "$ONLY" ]] && return 0; [[ ",$ONLY," == *",$1,"* ]]; }

run() {  # run <label> <script> <aggregator|-> <raw-csv>
    echo ""; echo "=============================================================="
    echo "=== $1"; echo "=============================================================="
    "./experiments/$2" $QUICK
    [[ "$3" != "-" ]] && python3 "scripts/$3" "${RESULTS_DIR:-results}/$4"
    return 0
}

START=$SECONDS

wanted policy && run "Figure 3 - Policy scaling" \
    policy_scale_bench.sh aggregate_policy_scale_bench.py policy_scale_bench.csv

wanted attribute && run "Figures 4 and 5 - Attribute scaling" \
    attribute_preset_scale_bench.sh aggregate_attribute_preset_scale_bench.py \
    attribute_preset_scale_bench.csv

if wanted build; then
    run "Figure 6a - Build cost vs policy count"      entity_policy_combo_bench.sh    - -
    run "Figure 6b - Build cost vs attribute count"   entity_attribute_combo_bench.sh - -
    run "Figure 6c - Build cost vs value cardinality" entity_av_combo_bench.sh        - -
fi

wanted entity && run "Figure 7 - Entity scaling" \
    entity_preset_scale_bench.sh aggregate_entity_preset_scale_bench.py \
    entity_preset_scale_bench.csv

wanted concurrency && run "Figure 8 - Concurrency scaling" \
    concurrency_scale_bench.sh aggregate_concurrency_bench.py concurrency_scale_bench.csv

echo ""
echo "Finished in $(( (SECONDS-START)/60 ))m $(( (SECONDS-START)%60 ))s. Results in ${RESULTS_DIR:-results}/."
