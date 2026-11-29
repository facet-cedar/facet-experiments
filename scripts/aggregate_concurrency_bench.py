#!/usr/bin/env python3
"""
scripts/aggregate_concurrency_bench.py
─────────────────────────────────────────
Aggregates experiments/concurrency_scale_bench.sh's raw per-seed CSV (one
row per (size, threads) point per seed) into one row per (size, threads),
reporting mean and sample standard deviation for every numeric result
column. The `seed` column itself is dropped in the output and replaced with
`n_seeds`, the number of repetitions actually aggregated.

Usage:
  python3 scripts/aggregate_concurrency_bench.py benchmark/results/concurrency_scale_bench.csv
  # writes benchmark/results/concurrency_scale_bench.aggregated.csv
"""

import csv
import statistics
import sys
from pathlib import Path

# Columns that identify a configuration (grouped on), never aggregated.
# `threads` comes from core_bench's own CSV header, already present in the
# raw file -- not redeclared here.
GROUP_COLUMNS = ["size", "threads"]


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

    # Stable, readable ordering: group columns first, then n_seeds, then
    # each numeric column's mean/std pair in the order it first appeared.
    fieldnames = GROUP_COLUMNS + ["n_seeds"]
    for col in numeric_columns:
        fieldnames += [f"{col}_mean", f"{col}_std"]

    out_path = in_path.with_suffix("").with_suffix(".aggregated.csv")
    with out_path.open("w", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=fieldnames)
        writer.writeheader()
        writer.writerows(out_rows)

    print(f"Aggregated {len(rows)} raw rows into {len(out_rows)} (size, threads) points -> {out_path}")


if __name__ == "__main__":
    main()
