#!/usr/bin/env python3
"""
scripts/import_abac_sak.py
───────────────────────────
Converts an ABAC_Sak-generated dataset (outputs/output.json from
https://github.com/.../ABAC_Sak's access_control/gen.py) into cedar-agent's
bench_data/ format (entities.json, policies.json, requests.jsonl,
metadata.json), so ABAC_Sak's synthetic ABAC generator can be used in place
of src/bench_dataset.rs's own generator.

Mapping (see ABAC_Sak's own NIST-ABAC formalism vs. Cedar's request model):
  S_i (subjects)      -> Cedar `Subject` entities, attrs SA_1..SA_n
  O_j (objects)       -> Cedar `Object` entities, attrs OA_1..OA_m
  E_k (environments)  -> NOT entities. Cedar has no persistent, addressable
                         "environment" entity type -- its equivalent is the
                         per-request `context` record. Each sampled request
                         picks one E_k and copies its EA_1..EA_p attributes
                         into that request's context.
  permit_rules        -> one Cedar `permit` policy per rule, ANDing together
                         `principal.SA_i == "<val>"` / `resource.OA_i == "<val>"`
                         / `context.EA_i == "<val>"` for every non-wildcard
                         ('*') attribute in the rule. This is exactly the
                         equality-conjunction subset PolTree's indexer
                         supports (see cedar-policy-core::poltree).

                         Optionally, --wildcard-prob additionally drops each
                         attribute-clause independently with that probability
                         at conversion time (using the seeded RNG, so it's
                         reproducible) -- this is separate from and in
                         addition to ABAC_Sak's own '*' tokens, and gives
                         continuous control (any value in [0.0, 0.5]) that
                         ABAC_Sak's own `global_stars` mechanism can't, since
                         `global_stars` only ever yields discrete
                         probabilities of global_stars / (1 + global_stars)
                         -- 0%, 50%, 66.7%, ... -- with no way to land
                         between 0% and 50%.
  deny_rules          -> SKIPPED. ABAC_Sak's ACM computes
                         `permit AND NOT deny` (deny-overrides), which maps
                         faithfully to Cedar's `forbid` -- but PolTree treats
                         every `forbid` policy as unindexable (`residual`),
                         so including them would force real-Cedar-evaluator
                         fallback on every request and defeat the point of
                         this benchmark. If `deny_rules` is non-empty in the
                         source file, this script warns and drops them.
  action              -> ABAC_Sak has no operation/action dimension at all.
                         Every policy and request here uses a single fixed
                         action, Action::"access".

Usage:
  python3 scripts/import_abac_sak.py \
      --abac-sak-output ../ABAC_Sak/outputs/output.json \
      --out bench_data \
      --requests 25000 \
      --seed 42
"""

import argparse
import json
import random
import sys
from pathlib import Path


def parse_rule(rule_str: str):
    """
    Parse one ABAC_Sak rule string, e.g.
      "SA_1 = SA_1_2, SA_2 = *, OA_1 = OA_1_4, EA_1 = EA_1_1"
    into three dicts of {attr_key: value_token}, skipping '*' entries.
    """
    principal_attrs, resource_attrs, context_attrs = {}, {}, {}
    for part in rule_str.split(","):
        part = part.strip()
        if not part:
            continue
        key, _, value = part.partition("=")
        key = key.strip()
        value = value.strip()
        if value == "*":
            continue
        if key.startswith("SA_"):
            principal_attrs[key] = value
        elif key.startswith("OA_"):
            resource_attrs[key] = value
        elif key.startswith("EA_"):
            context_attrs[key] = value
        else:
            raise ValueError(f"unrecognized attribute key {key!r} in rule {rule_str!r}")
    return principal_attrs, resource_attrs, context_attrs


def rule_to_policy(
    rule_id: str,
    rule_str: str,
    rng: random.Random = None,
    wildcard_prob: float = 0.0,
) -> dict:
    principal_attrs, resource_attrs, context_attrs = parse_rule(rule_str)

    if wildcard_prob > 0.0:
        principal_attrs = {k: v for k, v in principal_attrs.items() if rng.random() >= wildcard_prob}
        resource_attrs = {k: v for k, v in resource_attrs.items() if rng.random() >= wildcard_prob}
        context_attrs = {k: v for k, v in context_attrs.items() if rng.random() >= wildcard_prob}

    conditions = []
    for key, value in principal_attrs.items():
        conditions.append(f'principal.{key} == "{value}"')
    for key, value in resource_attrs.items():
        conditions.append(f'resource.{key} == "{value}"')
    for key, value in context_attrs.items():
        conditions.append(f'context.{key} == "{value}"')

    scope = 'permit(principal is Subject, action == Action::"access", resource is Object)'
    if conditions:
        content = f"{scope} when {{ {' && '.join(conditions)} }};"
    else:
        # Every attribute in this rule was '*': an unconditional permit.
        content = f"{scope};"

    return {"id": rule_id, "content": content}


def build_entities(data: dict) -> list:
    entities = [
        {"uid": {"type": "Action", "id": "access"}, "attrs": {}, "parents": []},
    ]
    for subject_id in data["S"]:
        attrs = {}
        for token in data["SV"][subject_id]:
            # token looks like "SA_1_3" -> attribute key "SA_1", value "SA_1_3"
            parts = token.split("_")
            attr_key = f"{parts[0]}_{parts[1]}"
            attrs[attr_key] = token
        entities.append(
            {"uid": {"type": "Subject", "id": subject_id}, "attrs": attrs, "parents": []}
        )
    for object_id in data["O"]:
        attrs = {}
        for token in data["OV"][object_id]:
            parts = token.split("_")
            attr_key = f"{parts[0]}_{parts[1]}"
            attrs[attr_key] = token
        entities.append(
            {"uid": {"type": "Object", "id": object_id}, "attrs": attrs, "parents": []}
        )
    return entities


def build_context(data: dict, env_id: str) -> dict:
    context = {}
    for token in data["EV"][env_id]:
        parts = token.split("_")
        attr_key = f"{parts[0]}_{parts[1]}"
        context[attr_key] = token
    return context


def rule_matches(rule_str: str, subject_id: str, object_id: str, env_id: str, data: dict) -> bool:
    principal_attrs, resource_attrs, context_attrs = parse_rule(rule_str)
    sv = set(data["SV"][subject_id])
    ov = set(data["OV"][object_id])
    ev = set(data["EV"][env_id])
    return (
        all(v in sv for v in principal_attrs.values())
        and all(v in ov for v in resource_attrs.values())
        and all(v in ev for v in context_attrs.values())
    )


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--abac-sak-output", required=True, help="Path to ABAC_Sak's outputs/output.json")
    ap.add_argument("--out", default="bench_data", help="cedar-agent bench_data output directory")
    ap.add_argument("--requests", type=int, default=25_000, help="Number of requests to sample")
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument(
        "--wildcard-prob", type=float, default=0.0,
        help="Probability (0.0-0.5) of independently dropping each attribute "
             "clause from a converted policy, on top of ABAC_Sak's own '*' "
             "tokens. Default 0.0 (off) reproduces prior behavior exactly.",
    )
    args = ap.parse_args()

    if not (0.0 <= args.wildcard_prob <= 0.5):
        sys.exit(f"ERROR: --wildcard-prob must be between 0.0 and 0.5, got {args.wildcard_prob}")

    src_path = Path(args.abac_sak_output)
    data = json.loads(src_path.read_text())

    for key in ("S", "O", "E", "SV", "OV", "EV", "permit_rules"):
        if key not in data:
            sys.exit(f"ERROR: {src_path} is missing required key {key!r} -- "
                      f"was it generated by the current access_control/gen.py?")

    deny_rules = data.get("deny_rules", [])
    if deny_rules:
        print(
            f"WARNING: source dataset has {len(deny_rules)} deny_rules; skipping them. "
            "PolTree has no notion of forbid overriding permit, so converting these to "
            "Cedar `forbid` policies would make every request fall back to real-Cedar "
            "evaluation (residual), understating PolTree's indexed-lookup performance. "
            "Pass a dataset generated with deny_rules_count=0 to avoid this warning.",
            file=sys.stderr,
        )

    rng = random.Random(args.seed)

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    # entities.json
    entities = build_entities(data)
    (out_dir / "entities.json").write_text(json.dumps(entities, indent=2))
    print(f"  wrote {out_dir / 'entities.json'} ({len(entities)} entities)")

    # policies.json
    permit_rules = data["permit_rules"]
    policies = [
        rule_to_policy(f"abac-sak-permit-{i}", rule, rng, args.wildcard_prob)
        for i, rule in enumerate(permit_rules)
    ]
    (out_dir / "policies.json").write_text(json.dumps(policies, indent=2))
    print(f"  wrote {out_dir / 'policies.json'} ({len(policies)} policies)")

    # requests.jsonl
    subjects, objects, envs = data["S"], data["O"], data["E"]

    # The empirical allow_ratio below is a purely informational stat for
    # metadata.json (never read by core_bench or any experiment script) --
    # computing it exactly costs O(requests * len(permit_rules)) rule checks.
    # At high policy counts (e.g. the Large preset's 5000 policies) that
    # product becomes tens to hundreds of millions of Python-level checks,
    # which is prohibitively slow just to produce a diagnostic number.
    # Cap the number of requests actually checked so the total (checked
    # requests * rules) stays bounded, and report the resulting sample size
    # in metadata.json so it's clear when this is an estimate rather than
    # an exact count over the full generated corpus.
    ALLOW_RATIO_CHECK_BUDGET = 500_000
    allow_ratio_sample_size = (
        args.requests if not permit_rules
        else max(1, min(args.requests, ALLOW_RATIO_CHECK_BUDGET // len(permit_rules)))
    )

    # Parse every rule exactly once -- rule_matches() used to re-parse the
    # rule string on every single (request, rule) pair, which dominated the
    # cost above even before the sampling cap.
    parsed_rules = [parse_rule(rule) for rule in permit_rules]

    n_allow = 0
    n_checked = 0
    lines = []
    for _ in range(args.requests):
        subject_id = rng.choice(subjects)
        object_id = rng.choice(objects)
        env_id = rng.choice(envs)
        context = build_context(data, env_id)

        if n_checked < allow_ratio_sample_size:
            # sv/ov/ev depend only on this request, not on which rule is
            # being checked -- compute once per request, not once per
            # (request, rule) pair.
            sv = set(data["SV"][subject_id])
            ov = set(data["OV"][object_id])
            ev = set(data["EV"][env_id])
            matched = any(
                all(v in sv for v in principal_attrs.values())
                and all(v in ov for v in resource_attrs.values())
                and all(v in ev for v in context_attrs.values())
                for (principal_attrs, resource_attrs, context_attrs) in parsed_rules
            )
            if matched:
                n_allow += 1
            n_checked += 1

        lines.append(json.dumps({
            "principal": f'Subject::"{subject_id}"',
            "action": 'Action::"access"',
            "resource": f'Object::"{object_id}"',
            "context": context,
        }))
    (out_dir / "requests.jsonl").write_text("\n".join(lines) + "\n")
    print(f"  wrote {out_dir / 'requests.jsonl'} ({len(lines)} requests)")

    allow_ratio = n_allow / n_checked if n_checked else 0.0

    # metadata.json
    metadata = {
        "source": "ABAC_Sak",
        "source_file": str(src_path),
        "subjects": len(subjects),
        "objects": len(objects),
        "environments": len(envs),
        "subject_attributes": len(data.get("SA", [])),
        "object_attributes": len(data.get("OA", [])),
        "environment_attributes": len(data.get("EA", [])),
        "permit_rules": len(permit_rules),
        "deny_rules_skipped": len(deny_rules),
        "requests": args.requests,
        "allow_ratio": allow_ratio,
        "allow_ratio_sample_size": n_checked,
        "wildcard_prob": args.wildcard_prob,
        "seed": args.seed,
        "note": (
            "Single fixed action (Action::\"access\") used throughout -- "
            "ABAC_Sak has no operation/action dimension. Environment "
            "instances (E) are not represented as entities; their "
            "attributes are copied into each sampled request's context."
        ),
    }
    (out_dir / "metadata.json").write_text(json.dumps(metadata, indent=2))
    print(f"  wrote {out_dir / 'metadata.json'}")
    print(f"\nempirical allow ratio: {allow_ratio:.4f}")


if __name__ == "__main__":
    main()
