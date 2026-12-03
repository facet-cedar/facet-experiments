//! Differential test: Cedar's default evaluator vs FACET's cached evaluator.
//!
//! Generates random small policy sets over a fixed small entity store and
//! sends every possible request (principal x action x resource x context) to
//! both evaluators. For each request it checks that the decisions are equal
//! and that, when FACET allows, its determining policies are a non-empty
//! subset of Cedar's. The generated policies combine `==` and `is` scopes,
//! unconstrained scopes, equality conditions on principal, resource and
//! context attributes, an attribute that one principal does not have, and
//! residual `forbid` and `!=` policies.
//!
//! Usage: drt <num_policy_sets> <seed> [--equality-only] [--is-scopes-only]
//!   --equality-only : permit policies with equality conditions only (no residuals)
//!   --is-scopes-only: principal/resource scopes are `is T` or unconstrained
//!                     (the shape of the benchmark datasets)
//! Exits with status 1 if any request fails a check.

use std::collections::HashSet;
use std::str::FromStr;

use cedar_policy::{
    Authorizer, CachedAuthorizer, Context, Decision, Entities, EntityUid, PolicyId, PolicySet,
    Request,
};

struct Rng(u64);
impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545F4914F6CDD1D)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    fn chance(&mut self, pct: u64) -> bool {
        self.below(100) < pct
    }
    fn pick<'a, T>(&mut self, xs: &'a [T]) -> &'a T {
        &xs[self.below(xs.len() as u64) as usize]
    }
}

// Two Users (dept + role) and one Admin (role only: `dept` is missing).
const PRINCIPALS: &[&str] = &[r#"User::"u0""#, r#"User::"u1""#, r#"Admin::"a0""#];
const RESOURCES: &[&str] = &[r#"Doc::"d0""#, r#"Doc::"d1""#, r#"Doc::"d2""#];
const ACTIONS: &[&str] = &[r#"Action::"read""#, r#"Action::"write""#];

const ENTITIES_JSON: &str = r#"[
  {"uid":{"type":"User","id":"u0"},"attrs":{"dept":"d0","role":"r0"},"parents":[]},
  {"uid":{"type":"User","id":"u1"},"attrs":{"dept":"d1","role":"r0"},"parents":[]},
  {"uid":{"type":"Admin","id":"a0"},"attrs":{"role":"r1"},"parents":[]},
  {"uid":{"type":"Doc","id":"d0"},"attrs":{"level":"l0"},"parents":[]},
  {"uid":{"type":"Doc","id":"d1"},"attrs":{"level":"l1"},"parents":[]},
  {"uid":{"type":"Doc","id":"d2"},"attrs":{"level":"l1"},"parents":[]},
  {"uid":{"type":"Action","id":"read"},"attrs":{},"parents":[]},
  {"uid":{"type":"Action","id":"write"},"attrs":{},"parents":[]}
]"#;

fn gen_policy(rng: &mut Rng, equality_only: bool, is_only: bool) -> String {
    let effect = if !equality_only && rng.chance(15) { "forbid" } else { "permit" };
    let p = if is_only { [0, 2, 3][rng.below(3) as usize] } else { rng.below(4) };
    let principal = match p {
        0 => "principal".to_string(),
        1 => format!("principal == {}", rng.pick(PRINCIPALS)),
        2 => "principal is User".to_string(),
        _ => "principal is Admin".to_string(),
    };
    let action = match rng.below(3) {
        0 => "action".to_string(),
        _ => format!("action == {}", rng.pick(ACTIONS)),
    };
    let r = if is_only { [0, 2][rng.below(2) as usize] } else { rng.below(3) };
    let resource = match r {
        0 => "resource".to_string(),
        1 => format!("resource == {}", rng.pick(RESOURCES)),
        _ => "resource is Doc".to_string(),
    };
    let mut conds: Vec<String> = Vec::new();
    if rng.chance(40) {
        conds.push(format!("principal.dept == \"{}\"", rng.pick(&["d0", "d1"])));
    }
    if rng.chance(40) {
        conds.push(format!("principal.role == \"{}\"", rng.pick(&["r0", "r1"])));
    }
    if rng.chance(40) {
        conds.push(format!("resource.level == \"{}\"", rng.pick(&["l0", "l1"])));
    }
    if rng.chance(25) {
        conds.push(format!("context.mfa == {}", rng.pick(&["true", "false"])));
    }
    if !equality_only && rng.chance(10) {
        conds.push("resource.level != \"l0\"".to_string());
    }
    let when = if conds.is_empty() {
        String::new()
    } else {
        format!(" when {{ {} }}", conds.join(" && "))
    };
    format!("{effect}({principal}, {action}, {resource}){when};")
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let sets: u64 = args.get(1).and_then(|s| s.parse().ok()).unwrap_or(1000);
    let seed: u64 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(1);
    let equality_only = args.iter().any(|a| a == "--equality-only");
    let is_only = args.iter().any(|a| a == "--is-scopes-only");
    let mut rng = Rng(seed.wrapping_mul(0x9E3779B97F4A7C15) | 1);

    let entities = Entities::from_json_str(ENTITIES_JSON, None).expect("entities");
    let authorizer = Authorizer::new();

    let mut requests: Vec<(String, Request)> = Vec::new();
    for p in PRINCIPALS {
        for a in ACTIONS {
            for r in RESOURCES {
                for mfa in [true, false] {
                    let ctx = Context::from_json_str(&format!("{{\"mfa\":{mfa}}}"), None).unwrap();
                    let req = Request::new(
                        EntityUid::from_str(p).unwrap(),
                        EntityUid::from_str(a).unwrap(),
                        EntityUid::from_str(r).unwrap(),
                        ctx,
                        None,
                    )
                    .unwrap();
                    requests.push((format!("{p} {a} {r} mfa={mfa}"), req));
                }
            }
        }
    }

    let (mut checked, mut allows, mut decision_mismatch, mut reason_bad) = (0u64, 0u64, 0u64, 0u64);
    let mut shown = 0;
    for _ in 0..sets {
        let n = 1 + rng.below(5);
        let text: Vec<String> = (0..n).map(|_| gen_policy(&mut rng, equality_only, is_only)).collect();
        let pset = PolicySet::from_str(&text.join("\n")).expect("policy parse");
        let cached = CachedAuthorizer::new(pset.clone(), entities.clone());

        for (label, req) in &requests {
            checked += 1;
            let c = authorizer.is_authorized(req, &pset, &entities);
            let f = cached.is_authorized(req);
            if c.decision() == Decision::Allow {
                allows += 1;
            }
            let c_reason: HashSet<PolicyId> = c.diagnostics().reason().cloned().collect();
            let f_reason: HashSet<PolicyId> = f.diagnostics().reason().cloned().collect();
            let dec_bad = c.decision() != f.decision();
            let rsn_bad = !dec_bad
                && f.decision() == Decision::Allow
                && (f_reason.is_empty() || !f_reason.is_subset(&c_reason));
            decision_mismatch += dec_bad as u64;
            reason_bad += rsn_bad as u64;
            if (dec_bad || rsn_bad) && shown < 1 {
                shown += 1;
                println!("---- {} ----", if dec_bad { "DECISION MISMATCH" } else { "REASON NOT SUBSET" });
                for (i, t) in text.iter().enumerate() {
                    println!("  policy{i}: {t}");
                }
                println!("  request: {label}");
                println!("  cedar: {:?} {:?}", c.decision(), c_reason);
                println!("  facet: {:?} {:?}", f.decision(), f_reason);
            }
        }
    }
    println!(
        "policy_sets={sets} requests_checked={checked} cedar_allow={allows} cedar_deny={} \
         decision_mismatches={decision_mismatch} reason_not_subset={reason_bad}",
        checked - allows
    );
    if decision_mismatch + reason_bad > 0 {
        std::process::exit(1);
    }
}
