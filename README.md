# FACET - experiment scripts

Scripts to reproduce the experiments in **"FACET: Fast ABAC in Cedar with Cached
Evaluation Trees."**

FACET compiles a Cedar policy set into a policy tree keyed on the
attribute-equality constraints in the policies, splitting at each node on the
attribute that best discriminates among the entities in the deployment, so that
policies which cannot apply to a request are never examined. This repository
holds only the measurement harness; the implementation lives in the two repos
below.

## Repositories

| Repo | Role |
|---|---|
| [`facet-cedar/cedar`](https://github.com/facet-cedar/cedar) (branch `poltree`) | Cedar fork with the policy tree and cached evaluator |
| [`facet-cedar/ABAC_Sak`](https://github.com/facet-cedar/ABAC_Sak) | MuSimA, the synthetic ABAC dataset generator |
| this repo | The `core_bench` benchmark binary, experiment scripts, aggregators, and the CSVs behind the figures |

Cargo fetches the Cedar fork automatically, so only this repo and MuSimA need
to be cloned.

## Layout

The scripts expect MuSimA as a sibling checkout:

```
parent/
├── facet-experiments/   # this repo, builds core_bench
└── ABAC_Sak/            # MuSimA generator
```

Any other layout works via environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `CORE_BENCH` | `./target/release/core_bench` | benchmark binary |
| `ABAC_SAK_DIR` | `../ABAC_Sak` | MuSimA checkout (also `--abac-sak-dir`) |
| `RESULTS_DIR` | `./results` | where CSVs are written (also `--results-dir`) |

## Prerequisites

| Tool | Version | Notes |
|---|---|---|
| Rust | 1.92+ | `rustup` recommended; Cargo fetches the Cedar fork automatically |
| Python | 3.10+ | for the dataset converter and the aggregators |
| [`uv`](https://docs.astral.sh/uv/) | any | used to run MuSimA |
| `git` | any | |

No Python packages need installing on this side - the converter and
aggregators use only the standard library.

## Setup

**1. Clone this repo and MuSimA as siblings.**

```bash
git clone https://github.com/facet-cedar/facet-experiments.git
git clone https://github.com/facet-cedar/ABAC_Sak.git
```

You do *not* need to clone the Cedar fork. It is a Cargo git dependency and is
fetched during the build.

**2. Build the benchmark binary.**

```bash
cd facet-experiments
cargo build --release
```

This produces `target/release/core_bench`, the binary that builds the policy
tree and times both evaluators. The first build pulls the `poltree` branch of
the Cedar fork and takes a few minutes; later builds are seconds.

**3. Sync MuSimA's dependencies.**

```bash
cd ../ABAC_Sak
uv sync
cd ../facet-experiments
```

**4. Verify the pipeline end to end.**

```bash
./run_paper_experiments.sh --quick
```

This runs every experiment at a reduced size in a couple of minutes. The
numbers it produces are meaningless - it only confirms that dataset
generation, conversion, the binary and the aggregators all work.

> `--quick` writes to the same CSVs as a real run and each script truncates
> its output on start, so send it elsewhere if you already have results you
> care about:
> `RESULTS_DIR=/tmp/smoke ./run_paper_experiments.sh --quick`

## Running

**Everything, in figure order:**

```bash
./run_paper_experiments.sh
```

Each sweep runs and is aggregated in turn. Expect this to take a while: every
point is repeated over 3 seeds with a freshly generated dataset, and the Large
configuration (100,000 entities) dominates the total - a single build there
takes seconds and is repeated 3 times per point.

**A subset:**

```bash
./run_paper_experiments.sh --list                     # policy attribute build entity concurrency
./run_paper_experiments.sh --only attribute
./run_paper_experiments.sh --only policy,concurrency
```

**One experiment at a time,** if you want to run a sweep and aggregate it
yourself:

```bash
# Figure 3 - policy scaling
./experiments/policy_scale_bench.sh
python3 scripts/aggregate_policy_scale_bench.py results/policy_scale_bench.csv

# Figures 4 and 5 - attribute scaling, all three configurations
./experiments/attribute_preset_scale_bench.sh
python3 scripts/aggregate_attribute_preset_scale_bench.py results/attribute_preset_scale_bench.csv

# Figure 6 - build cost (three sweeps, no aggregator; read the raw CSVs)
./experiments/entity_policy_combo_bench.sh
./experiments/entity_attribute_combo_bench.sh
./experiments/entity_av_combo_bench.sh

# Figure 7 - entity scaling
./experiments/entity_preset_scale_bench.sh
python3 scripts/aggregate_entity_preset_scale_bench.py results/entity_preset_scale_bench.csv

# Figure 8 - concurrency scaling
./experiments/concurrency_scale_bench.sh
python3 scripts/aggregate_concurrency_bench.py results/concurrency_scale_bench.csv
```

Every script takes `--quick` for a smoke test and `--help` for its full flag
list, including `--repeats` (seeds per point), `--threads`, `--iterations`
and `--results-dir`.

**Decision check.** Before it times anything, `core_bench` sends every request
in the corpus to both Cedar's default evaluator and FACET, in parallel over
`--threads`, and compares the results. The run stops with an error if a
decision differs, or if FACET allows a request but its determining policies
are empty or not a subset of Cedar's. FACET's walk stops at the first leaf that
allows, so its set can be smaller than Cedar's, but never larger. The counts
(requests checked, Cedar Allow and Deny, failures) are printed with the
report; in `--csv` mode they go to stderr, so the CSV row is unchanged.

To run only this check on a dataset, without the build timing and the
benchmark loops:

```bash
./target/release/core_bench --data-dir bench_data --verify-only
./target/release/core_bench --data-dir bench_data --verify-only --csv-header
./target/release/core_bench --data-dir bench_data --verify-only --csv
```

With `--verify-only`, the exit status is 1 if any request fails the check.

**Differential test.** `drt` checks FACET against Cedar on random policy sets
instead of the benchmark data. Each policy set has one to five policies over
a small entity store, and every possible request (36 per policy set) is sent
to both evaluators with the same two checks as above. The policies combine
`==` and `is` scopes, unconstrained scopes, equality conditions on principal,
resource and context attributes, an attribute that one principal does not
have, and residual `forbid` and `!=` policies. The script runs four policy
shapes over several seeds and prints the totals:

```bash
./experiments/differential_test.sh            # 4 shapes x 5 seeds x 5,000 policy sets
./experiments/differential_test.sh --quick    # smoke test
./target/release/drt 5000 1 --equality-only   # one run
```

It exits with status 1 if any request fails a check.

**Running from anywhere.** The scripts resolve their own location, so they
work from any working directory:

```bash
RESULTS_DIR=~/out ~/facet-experiments/experiments/policy_scale_bench.sh
```

## Troubleshooting

| Symptom | Cause |
|---|---|
| `ERROR: release binaries not found` | `cargo build --release` not run, or set `CORE_BENCH` to the binary |
| `ERROR: ABAC_Sak checkout not found` | MuSimA is not a sibling directory; pass `--abac-sak-dir /path/to/ABAC_Sak` |
| `uv: command not found` | install `uv`, or run MuSimA's scripts with your own Python environment |
| A sweep is killed partway | the Large configuration needs a few GB; the scripts set `ulimit -v` as a guard |

## Experiments

| Figure | Experiment | Script |
|---|---|---|
| 3 | Policy scaling | `policy_scale_bench.sh` |
| 4, 5 | Attribute scaling | `attribute_preset_scale_bench.sh` |
| 6a | Build cost vs policy count | `entity_policy_combo_bench.sh` |
| 6b | Build cost vs attribute count | `entity_attribute_combo_bench.sh` |
| 6c | Build cost vs value cardinality | `entity_av_combo_bench.sh` |
| 7 | Entity scaling | `entity_preset_scale_bench.sh` |
| 8 | Concurrency scaling | `concurrency_scale_bench.sh` |

Figures 4 and 5 come from one sweep. Each point is repeated over 3 independent
seeds, each with a freshly generated dataset; reported values are means.

### Configurations

Three fixed configurations of increasing size, used by the attribute, entity
and concurrency sweeps. The policy-scaling and entity-combination sweeps hold
`medium` fixed. The names match Table I of the paper and are the keys used in
the `preset` / `size` column of the result CSVs.

| Parameter | `small` | `medium` | `large` |
|---|---|---|---|
| Subjects | 50 | 500 | 20,000 |
| Objects | 200 | 2,000 | 80,000 |
| Total entities | 250 | 2,500 | 100,000 |
| Policies | 10 | 100 | 100 |
| Attributes per entity | 3 | 10 | 50 |
| Attribute-value cardinality | 3 | 5 | 32 |
| Environment instances | 5 | 20 | 1,000 |
| Environment attributes | 2 | 2 | 2 |
| Environment attribute-value cardinality | 2 | 2 | 2 |
| Wildcard probability | 0.1 | 0.1 | 0.1 |

Where a sweep varies one of these parameters, it overrides that configuration's
own value and holds the rest fixed.

## Results

`results/` holds the CSVs behind the figures in the paper. Each sweep writes a
raw per-seed CSV there; the matching aggregator in `scripts/` produces a
`.aggregated.csv` alongside it with per-point mean and sample standard
deviation. The numbers reported in the paper are those means.

Measurements in the paper were taken on an Intel Core Ultra 5 125H (14 cores,
18 logical processors) with 16 GB RAM, Linux Mint 22 (kernel 6.8), Rust 1.92.0,
using 16 threads and 20,000 timed requests per evaluator over a
25,000-request corpus, with every point repeated over 3 independent seeds.

## Citation

```bibtex
@inproceedings{facet,
  author    = {Anonymous},
  title     = {{FACET}: Fast {ABAC} in Cedar with Cached Evaluation Trees},
  booktitle = {TODO},
  year      = {2026}
}
```
