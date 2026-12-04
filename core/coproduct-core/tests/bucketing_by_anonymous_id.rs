use std::collections::{HashMap, HashSet};

use coproduct_core::client::CoproductClient;
use coproduct_core::context::EvaluationContext;
use coproduct_core::pipeline::{EvaluationReason, RequestedType, evaluate};
use coproduct_core::snapshot::test_support::{bool_flag_with_prereqs, snapshot_with_flags};
use coproduct_core::snapshot::{
    BucketBy, Condition, Coverage, IndexedSnapshot, Rollout, TargetingRule, WeightedVariation,
};

fn split_rule(bucket_by: Option<BucketBy>) -> TargetingRule {
    TargetingRule {
        rule_id: "44444444-4444-4444-4444-444444444444".to_string(),
        condition: Condition::Always,
        coverage: Coverage(10_000),
        rollout: Rollout::Weights {
            weights: vec![
                WeightedVariation {
                    variation_key: "on".to_string(),
                    percentage: 50,
                },
                WeightedVariation {
                    variation_key: "off".to_string(),
                    percentage: 50,
                },
            ],
        },
        description: None,
        bucket_by,
    }
}

fn snapshot_with(bucket_by: Option<BucketBy>) -> IndexedSnapshot {
    let mut flag = bool_flag_with_prereqs("exp", &[]);
    flag.targeting_rules = vec![split_rule(bucket_by)];
    snapshot_with_flags(vec![flag])
}

fn served(snapshot: &IndexedSnapshot, ctx: &EvaluationContext) -> Option<String> {
    evaluate(Some(snapshot), "exp", RequestedType::Bool, ctx).variation_key
}

#[test]
fn anonymous_id_rule_ignores_the_targeting_key() {
    let snapshot = snapshot_with(Some(BucketBy::AnonymousId));
    let first = served(
        &snapshot,
        &EvaluationContext::with_targeting_key("user-0").with_anonymous_id("install-a"),
    );
    for n in 1..200 {
        let ctx = EvaluationContext::with_targeting_key(&format!("user-{n}"))
            .with_anonymous_id("install-a");
        assert_eq!(
            served(&snapshot, &ctx),
            first,
            "targeting key user-{n} moved the arm"
        );
    }
}

#[test]
fn targeting_key_rule_follows_the_targeting_key() {
    for bucket_by in [None, Some(BucketBy::TargetingKey)] {
        let snapshot = snapshot_with(bucket_by);
        let arms: HashSet<Option<String>> = (0..200)
            .map(|n| {
                let ctx = EvaluationContext::with_targeting_key(&format!("user-{n}"))
                    .with_anonymous_id("install-a");
                served(&snapshot, &ctx)
            })
            .collect();
        assert_eq!(
            arms.len(),
            2,
            "a 50/50 rule keyed on the targeting key serves both arms"
        );
    }
}

#[test]
fn different_installs_spread_across_both_arms() {
    let snapshot = snapshot_with(Some(BucketBy::AnonymousId));
    let arms: HashSet<Option<String>> = (0..200)
        .map(|n| {
            let ctx = EvaluationContext::with_targeting_key("same-user")
                .with_anonymous_id(&format!("install-{n}"));
            served(&snapshot, &ctx)
        })
        .collect();
    assert_eq!(arms.len(), 2);
}

#[test]
fn a_context_without_an_anonymous_id_buckets_by_the_targeting_key() {
    let ctx = EvaluationContext::with_targeting_key("user-7");
    assert_eq!(ctx.anonymous_id(), "user-7");
}

#[test]
fn unknown_bucket_by_skips_the_rule() {
    let wire = r#"{
        "rule_id": "55555555-5555-4555-8555-555555555555",
        "condition": { "type": "always" },
        "coverage": 10000,
        "rollout": { "type": "variation", "variation": "on" },
        "bucket_by": "device"
    }"#;
    let rule: TargetingRule = serde_json::from_str(wire).unwrap();
    assert_eq!(rule.bucket_by, Some(BucketBy::Unknown));
    let mut flag = bool_flag_with_prereqs("exp", &[]);
    flag.targeting_rules = vec![rule];
    let snapshot = snapshot_with_flags(vec![flag]);
    let outcome = evaluate(
        Some(&snapshot),
        "exp",
        RequestedType::Bool,
        &EvaluationContext::with_targeting_key("user-1").with_anonymous_id("install-a"),
    );
    assert_eq!(outcome.reason, EvaluationReason::Fallthrough);
}

#[tokio::test(flavor = "current_thread")]
async fn identify_does_not_move_a_user_between_arms() {
    let client =
        CoproductClient::test_instance_with_snapshot(snapshot_with(Some(BucketBy::AnonymousId)))
            .await;
    let before = client.get_bool("exp".to_string(), false);
    for n in 0..20 {
        client
            .identify(format!("user-{n}"), HashMap::new(), true)
            .await
            .unwrap();
        assert_eq!(client.get_bool("exp".to_string(), false), before);
    }
    client.sign_out().await;
    assert_eq!(client.get_bool("exp".to_string(), false), before);
}
