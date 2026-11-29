#!/usr/bin/env python3
"""
scripts/make_abac_sak_input.py
────────────────────────────────
Writes an ABAC_Sak `input.json` (the file access_control/input.py consumes)
from plain CLI flags, so shell scripts (see core_scale_bench.sh) don't have
to hand-build JSON arrays in bash. Every attribute uses a uniform ("U")
value distribution and zero wildcard stars (global_stars=0) -- deterministic,
fully-concrete rules -- and deny_rules_count is always 0, since PolTree
treats `forbid` policies as unindexable residuals (see
scripts/import_abac_sak.py's module docstring for why).

Also sets skip_acm=true by default, so gen.py exits right after writing
output.json instead of also computing the full O(subject_size * object_size
* environment_size * rule_count) ACM/access_data.txt -- which
scripts/import_abac_sak.py never reads anyway. Pass --no-skip-acm if you
specifically want those files too.

Usage:
  python3 scripts/make_abac_sak_input.py \
      --subject-size 500 --object-size 2000 --environment-size 5 \
      --subject-attrs 3 --object-attrs 3 --environment-attrs 2 \
      --subject-values 8,5,5 --object-values 8,5,5 --environment-values 2,2 \
      --permit-rules 100 --seed 42 --out input.json
"""

import argparse
import json


def csv_ints(s: str):
    return [int(x) for x in s.split(",") if x.strip()]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--subject-size", type=int, required=True)
    ap.add_argument("--object-size", type=int, required=True)
    ap.add_argument("--environment-size", type=int, required=True)
    ap.add_argument("--subject-attrs", type=int, required=True)
    ap.add_argument("--object-attrs", type=int, required=True)
    ap.add_argument("--environment-attrs", type=int, required=True)
    ap.add_argument("--subject-values", required=True, help="comma-separated value counts, one per subject attribute")
    ap.add_argument("--object-values", required=True, help="comma-separated value counts, one per object attribute")
    ap.add_argument("--environment-values", required=True, help="comma-separated value counts, one per environment attribute")
    ap.add_argument("--permit-rules", type=int, required=True)
    ap.add_argument("--seed", type=int, required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--skip-acm", action=argparse.BooleanOptionalAction, default=True,
                     help="skip gen.py's ACM/access_data.txt computation (default: on)")
    args = ap.parse_args()

    subject_values = csv_ints(args.subject_values)
    object_values = csv_ints(args.object_values)
    environment_values = csv_ints(args.environment_values)

    if len(subject_values) != args.subject_attrs:
        raise SystemExit(f"--subject-values has {len(subject_values)} entries, expected {args.subject_attrs}")
    if len(object_values) != args.object_attrs:
        raise SystemExit(f"--object-values has {len(object_values)} entries, expected {args.object_attrs}")
    if len(environment_values) != args.environment_attrs:
        raise SystemExit(f"--environment-values has {len(environment_values)} entries, expected {args.environment_attrs}")

    data = {
        "subject_size": args.subject_size,
        "object_size": args.object_size,
        "environment_size": args.environment_size,
        "subject_attributes_count": args.subject_attrs,
        "object_attributes_count": args.object_attrs,
        "environment_attributes_count": args.environment_attrs,
        "subject_attributes_values": subject_values,
        "object_attributes_values": object_values,
        "environment_attributes_values": environment_values,
        "subject_distributions": [{"distribution": "U"} for _ in range(args.subject_attrs)],
        "object_distributions": [{"distribution": "U"} for _ in range(args.object_attrs)],
        "environment_distributions": [{"distribution": "U"} for _ in range(args.environment_attrs)],
        "global_stars": 0,
        "permit_rules_count": args.permit_rules,
        "deny_rules_count": 0,
        "seed": args.seed,
        "skip_acm": bool(args.skip_acm),
    }

    with open(args.out, "w") as f:
        json.dump(data, f, indent=2)


if __name__ == "__main__":
    main()
