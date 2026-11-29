#!/usr/bin/env python3
"""
scripts/aggregate_entity_preset_scale_bench.py
──────────────────────────────────────────────────
Aggregates experiments/entity_preset_scale_bench.sh's raw per-seed CSV (one
row per (preset, entities) per seed) into one row per (preset, entities),
reporting mean and sample standard deviation for every numeric result
column. The `seed` column itself is dropped in the output and replaced with
`n_seeds`.

Usage:
  python3 scripts/aggregate_entity_preset_scale_bench.py benchmark/results/entity_preset_scale_bench.csv
  # writes benchmark/results/entity_preset_scale_bench.aggregated.csv
"""

import csv
import statistics
import sys
from pathlib import Path

# `entities` comes from core_bench's own CSV header, already present in the
# raw file -- not redeclared here.
GROUP_COLUMNS = ["preset", "entities"]
PRESET_ORDER = {"medium": 0, "large": 1, "bigdata": 2}


def main():
    if len(sys.argv) != 2:
        sys.exit(f"Usage: {sys.argv[0]} <raw_csv_path>")

    in_path = Path(sys.argv[1])
    rows = list(csv.DictReader(in_path.open()))
    if not rows:
        sys.exit(f"ERROR: {in_path} has no data rows")

    numeric_columns = [
        c for c in rows[0].keys()
        if c not in GROUP_COLUMNS and c != "seed"
    ]

    groups: dict = {}
    for row in rows:
        key = tuple(row[c] for c in GROUP_COLUMNS)
        groups.setdefault(key, []).append(row)

    out_rows = []
    for key, group_rows in groups.items():
        out = dict(zip(GROUP_COLUMNS, key))
        out["n_seeds"] = len(group_rows)
        for col in numeric_columns:
            values = [float(r[col]) for r in group_rows]
            out[f"{col}_mean"] = f"{statistics.mean(values):.6g}"
            out[f"{col}_std"] = (
                f"{statistics.stdev(values):.6g}" if len(values) > 1 else "0"
            )
        out_rows.append(out)

    out_rows.sort(key=lambda r: (PRESET_ORDER.get(r["preset"], 99), int(r["entities"])))

    fieldnames = GROUP_COLUMNS + ["n_seeds"]
    for col in numeric_columns:
        fieldnames += [f"{col}_mean", f"{col}_std"]

    out_path = in_path.with_suffix("").with_suffix(".aggregated.csv")
    with out_path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(out_rows)

    print(f"Aggregated {len(rows)} raw rows into {len(out_rows)} (preset, entities) points -> {out_path}")


if __name__ == "__main__":
    main()
