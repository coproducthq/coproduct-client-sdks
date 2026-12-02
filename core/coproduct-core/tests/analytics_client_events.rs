use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use coproduct_core::analytics::buffer::EventBuffer;
use coproduct_core::analytics::collector::FlushOutcome;
use coproduct_core::client::{CoproductClient, PaywallEventDetail};
use coproduct_core::config::CoproductConfig;
use coproduct_core::context::AttributeValue;
use coproduct_core::secure_store::{SecureStore, SecureStoreError};
use coproduct_core::snapshot::test_support::snapshot_with_flags;
use coproduct_core::snapshot::{
    Condition, Coverage, Flag, FlagType, Rollout, TargetingRule, Variation, VariationValue,
};
use coproduct_core::transport::{HttpRequest, HttpResponse, Transport, TransportError};
use parking_lot::Mutex;
use tempfile::TempDir;

const KEY: &str = "cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa";

#[derive(Debug, Default)]
struct MemoryStore(Mutex<HashMap<String, String>>);

#[async_trait]
impl SecureStore for MemoryStore {
    async fn read(&self, key: String) -> Result<Option<String>, SecureStoreError> {
        Ok(self.0.lock().get(&key).cloned())
    }
    async fn write(&self, key: String, value: String) -> Result<(), SecureStoreError> {
        self.0.lock().insert(key, value);
        Ok(())
    }
}

#[derive(Debug, Default)]
struct RecordingTransport(Mutex<Vec<HttpRequest>>);

#[async_trait]
impl Transport for RecordingTransport {
    async fn request(&self, req: HttpRequest) -> Result<HttpResponse, TransportError> {
        self.0.lock().push(req);
        Ok(HttpResponse {
            status: 202,
            body: Vec::new(),
            headers: Vec::new(),
        })
    }
}

/// A client over a temp cache directory. `cached_snapshot` is the envelope body
/// `initialize` hydrates from the cache, so a test can hold a snapshot with
/// analytics on and a real transport
async fn client_with_cache(
    config: CoproductConfig,
    cached_snapshot: Option<&str>,
) -> (Arc<CoproductClient>, Arc<RecordingTransport>, TempDir) {
    let dir = TempDir::new().unwrap();
    let cache_dir = dir.path().to_string_lossy().into_owned();
    if let Some(body) = cached_snapshot {
        coproduct_core::cache::write_snapshot(&cache_dir, KEY, body.as_bytes()).unwrap();
    }
    let transport = Arc::new(RecordingTransport::default());
    let client = CoproductClient::initialize(
        KEY.to_string(),
        "coproduct-ios/9.9.9".to_string(),
        config,
        cache_dir,
        transport.clone(),
        Arc::new(MemoryStore::default()),
    )
    .await
    .unwrap();
    (client, transport, dir)
}

async fn client(
    config: CoproductConfig,
) -> (Arc<CoproductClient>, Arc<RecordingTransport>, TempDir) {
    client_with_cache(config, None).await
}

fn sent_events(transport: &RecordingTransport) -> Vec<serde_json::Value> {
    transport
        .0
        .lock()
        .iter()
        .filter(|r| r.url.ends_with("/v1/collect"))
        .flat_map(|r| {
            let body: serde_json::Value = serde_json::from_slice(r.body.as_ref().unwrap()).unwrap();
            body["events"].as_array().unwrap().clone()
        })
        .collect()
}

fn string_flag(key: &str, served: &str, experiment: Option<serde_json::Value>) -> Flag {
    Flag {
        key: key.to_string(),
        r#type: FlagType::String,
        enabled: true,
        is_paused: false,
        variations: vec![
            Variation {
                key: "v1".to_string(),
                value: VariationValue::String("pw_a".to_string()),
                name: None,
            },
            Variation {
                key: "v2".to_string(),
                value: VariationValue::String("pw_b".to_string()),
                name: None,
            },
        ],
        off_variation: Some("v1".to_string()),
        fallthrough_variation: Some(served.to_string()),
        targeting_rules: Vec::new(),
        prerequisites: Vec::new(),
        experiment,
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_paywall_view_tags_the_presentation_and_queues_an_impression() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let presentation = client.begin_paywall_presentation("pw_1", 3, None);
    assert_eq!(presentation.paywall_id, "pw_1");
    assert_eq!(presentation.paywall_version, 3);
    assert_eq!(presentation.variation_key, "default");
    assert_eq!(presentation.entry_source, "placement");
    assert_eq!(presentation.experiment_id, None);
    client.track_paywall_event(
        &presentation,
        "paywall_closed",
        &PaywallEventDetail {
            duration_ms: Some(4200),
            ..Default::default()
        },
    );
    assert!(matches!(
        client.flush_events().await,
        FlushOutcome::Sent { events: 2 }
    ));
    let events = sent_events(&transport);
    assert_eq!(events[0]["event_type"], "paywall_impression");
    assert_eq!(events[0]["presentation_id"], presentation.presentation_id);
    assert_eq!(events[0]["paywall_version"], 3);
    assert_eq!(events[0]["sdk_version"], "9.9.9");
    assert!(events[0].get("country").is_none());
    assert_eq!(events[1]["event_type"], "paywall_closed");
    assert_eq!(events[1]["properties"]["duration_ms"], 4200);
}

/// Track one paywall event with `detail` on a fresh presentation and return the
/// event the server would receive for it, which follows the impression
async fn tracked_paywall_event(event_type: &str, detail: PaywallEventDetail) -> serde_json::Value {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let presentation = client.begin_paywall_presentation("pw_1", 1, None);
    client.track_paywall_event(&presentation, event_type, &detail);
    // A closing event makes the flush due, so the event under test leaves too
    client.track_paywall_event(&presentation, "paywall_closed", &Default::default());
    client.flush_events().await;
    sent_events(&transport).remove(1)
}

fn purchase_detail() -> PaywallEventDetail {
    PaywallEventDetail {
        product_id: Some("prod_1".into()),
        transaction_id: Some("txn_1".into()),
        purchase_result: Some("success".into()),
        ..Default::default()
    }
}

#[tokio::test(flavor = "current_thread")]
async fn product_and_transaction_ids_go_only_on_purchase_results() {
    let impression = tracked_paywall_event("paywall_impression", purchase_detail()).await;
    for field in ["product_id", "transaction_id", "purchase_result"] {
        assert!(impression.get(field).is_none(), "{field} on an impression");
    }
    let purchase = tracked_paywall_event("purchase_result", purchase_detail()).await;
    assert_eq!(purchase["product_id"], "prod_1");
    assert_eq!(purchase["transaction_id"], "txn_1");
    assert_eq!(purchase["purchase_result"], "success");
}

#[tokio::test(flavor = "current_thread")]
async fn a_purchase_result_outside_the_allowed_set_is_omitted() {
    let bad = tracked_paywall_event(
        "purchase_result",
        PaywallEventDetail {
            purchase_result: Some("Network error: timeout".into()),
            ..Default::default()
        },
    )
    .await;
    assert_eq!(bad["event_type"], "purchase_result");
    assert!(bad.get("purchase_result").is_none());
    let good = tracked_paywall_event("purchase_result", purchase_detail()).await;
    assert_eq!(good["purchase_result"], "success");
}

#[tokio::test(flavor = "current_thread")]
async fn an_action_id_outside_the_allowed_set_is_omitted() {
    let detail = |id: &str| PaywallEventDetail {
        action_id: Some(id.into()),
        ..Default::default()
    };
    let bad = tracked_paywall_event("paywall_action_tapped", detail("buy-now")).await;
    assert_eq!(bad["event_type"], "paywall_action_tapped");
    assert!(bad.get("action_id").is_none());
    let good = tracked_paywall_event("paywall_action_tapped", detail("restore")).await;
    assert_eq!(good["action_id"], "restore");
    let elsewhere = tracked_paywall_event("paywall_closed", detail("restore")).await;
    assert!(elsewhere.get("action_id").is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn duration_goes_only_on_paywall_closed() {
    let detail = PaywallEventDetail {
        duration_ms: Some(900),
        ..Default::default()
    };
    let tapped = tracked_paywall_event("paywall_action_tapped", detail.clone()).await;
    assert!(tapped.get("properties").is_none());
    let closed = tracked_paywall_event("paywall_closed", detail).await;
    assert_eq!(closed["properties"]["duration_ms"], 900);
}

#[tokio::test(flavor = "current_thread")]
async fn product_and_transaction_ids_allow_256_characters() {
    let detail = |len: usize| PaywallEventDetail {
        product_id: Some("p".repeat(len)),
        transaction_id: Some("t".repeat(len)),
        ..Default::default()
    };
    let long = tracked_paywall_event("purchase_result", detail(200)).await;
    assert_eq!(long["transaction_id"].as_str().unwrap().len(), 200);
    assert_eq!(long["product_id"].as_str().unwrap().len(), 200);
    let edge = tracked_paywall_event("purchase_result", detail(256)).await;
    assert_eq!(edge["transaction_id"].as_str().unwrap().len(), 256);
    let over = tracked_paywall_event("purchase_result", detail(257)).await;
    assert!(over.get("transaction_id").is_none());
    assert!(over.get("product_id").is_none());
}

const EXPERIMENT: &str = "33333333-4444-4555-9666-777777777777";
const EXPERIMENT_RULE: &str = "55555555-6666-4777-8888-999999999999";
const OTHER_RULE: &str = "66666666-7777-4888-9999-aaaaaaaaaaaa";

/// The snapshot's experiment object, as the platform publishes it
fn experiment(id: &str, rule_id: &str, arms: &[&str]) -> serde_json::Value {
    serde_json::json!({ "id": id, "ruleId": rule_id, "armVariationKeys": arms })
}

/// A STRING placement flag whose one always-matching rule serves `served` to
/// every user, with `v1` as the fallthrough
fn ruled_flag(
    key: &str,
    rule_id: &str,
    served: &str,
    experiment: Option<serde_json::Value>,
) -> Flag {
    let mut flag = string_flag(key, "v1", experiment);
    flag.targeting_rules = vec![TargetingRule {
        rule_id: rule_id.to_string(),
        condition: Condition::Always,
        coverage: Coverage(10_000),
        rollout: Rollout::Variation {
            variation: served.to_string(),
        },
        description: None,
        bucket_by: None,
    }];
    flag
}

#[tokio::test(flavor = "current_thread")]
async fn a_presentation_carries_the_experiment_only_for_a_participant() {
    let arms = ["v1", "v2"];
    let client = CoproductClient::test_instance_with_snapshot(snapshot_with_flags(vec![
        // The experiment's rule served an arm: a participant
        ruled_flag(
            "paywall-main",
            EXPERIMENT_RULE,
            "v2",
            Some(experiment(EXPERIMENT, EXPERIMENT_RULE, &arms)),
        ),
        // The fallthrough served the control paywall: a user outside the test
        string_flag(
            "paywall-outside",
            "v1",
            Some(experiment(EXPERIMENT, EXPERIMENT_RULE, &arms)),
        ),
        // Another rule served an arm's variation
        ruled_flag(
            "paywall-other-rule",
            OTHER_RULE,
            "v2",
            Some(experiment(EXPERIMENT, EXPERIMENT_RULE, &arms)),
        ),
        // The experiment's rule served a variation that is not an arm
        ruled_flag(
            "paywall-not-arm",
            EXPERIMENT_RULE,
            "v2",
            Some(experiment(EXPERIMENT, EXPERIMENT_RULE, &["v1"])),
        ),
        // An id that is not a UUID, and an object with only an id
        ruled_flag(
            "paywall-bad",
            EXPERIMENT_RULE,
            "v2",
            Some(experiment("not-a-uuid", EXPERIMENT_RULE, &arms)),
        ),
        ruled_flag(
            "paywall-id-only",
            EXPERIMENT_RULE,
            "v2",
            Some(serde_json::json!({ "id": EXPERIMENT })),
        ),
        string_flag("paywall-plain", "v1", None),
    ]))
    .await;

    let tested = client.begin_paywall_presentation("pw_b", 1, Some("paywall-main"));
    assert_eq!(tested.variation_key, "v2");
    assert_eq!(tested.placement_flag.as_deref(), Some("paywall-main"));
    assert_eq!(tested.experiment_id.as_deref(), Some(EXPERIMENT));

    let outside = client.begin_paywall_presentation("pw_a", 1, Some("paywall-outside"));
    assert_eq!(
        (
            outside.variation_key.as_str(),
            outside.experiment_id.clone()
        ),
        ("v1", None)
    );

    for flag in [
        "paywall-other-rule",
        "paywall-not-arm",
        "paywall-bad",
        "paywall-id-only",
    ] {
        let p = client.begin_paywall_presentation("pw_b", 1, Some(flag));
        assert_eq!(p.variation_key, "v2", "{flag}");
        assert_eq!(p.experiment_id, None, "{flag}");
    }

    let plain = client.begin_paywall_presentation("pw_a", 1, Some("paywall-plain"));
    assert_eq!(
        (plain.variation_key.as_str(), plain.experiment_id.clone()),
        ("v1", None)
    );

    let missing = client.begin_paywall_presentation("pw_a", 1, Some("no-such-flag"));
    assert_eq!(missing.variation_key, "default");
    assert_eq!(missing.experiment_id, None);
}

#[tokio::test(flavor = "current_thread")]
async fn the_evaluation_event_names_the_matched_rule() {
    let client = CoproductClient::test_instance_with_snapshot(snapshot_with_flags(vec![
        ruled_flag("paywall-main", EXPERIMENT_RULE, "v2", None),
        string_flag("paywall-plain", "v1", None),
    ]))
    .await;
    let seen = Arc::new(Mutex::new(Vec::new()));
    client.set_evaluation_listener(Arc::new(RuleIds(seen.clone())));
    client.get_string("paywall-main".to_string(), String::new());
    client.get_string("paywall-plain".to_string(), String::new());
    assert_eq!(*seen.lock(), vec![Some(EXPERIMENT_RULE.to_string()), None]);
}

#[derive(Debug)]
struct RuleIds(Arc<Mutex<Vec<Option<String>>>>);

impl coproduct_core::evaluation_event::EvaluationListener for RuleIds {
    fn on_evaluation(&self, event: &coproduct_core::evaluation_event::EvaluationEvent) {
        self.0.lock().push(event.rule_id.clone());
    }
}

#[tokio::test(flavor = "current_thread")]
async fn onboarding_entry_is_recorded_for_the_requested_paywall() {
    let (client, _t, _dir) = client(CoproductConfig::default()).await;
    client.note_paywall_requested("pw_1");
    assert_eq!(
        client
            .begin_paywall_presentation("pw_1", 1, None)
            .entry_source,
        "onboarding"
    );
    assert_eq!(
        client
            .begin_paywall_presentation("pw_1", 1, None)
            .entry_source,
        "placement"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn tags_are_returned_while_collection_is_off() {
    let (client, transport, _dir) = client(CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    })
    .await;
    let presentation = client.begin_paywall_presentation("pw_1", 2, None);
    assert!(!presentation.presentation_id.is_empty());
    client.track_paywall_event(
        &presentation,
        "purchase_result",
        &PaywallEventDetail {
            purchase_result: Some("success".into()),
            ..Default::default()
        },
    );
    assert_eq!(client.flush_events().await, FlushOutcome::Disabled);
    assert!(sent_events(&transport).is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn identify_queues_an_identify_event_with_both_ids() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client
        .identify("user-42".to_string(), HashMap::new(), true)
        .await
        .unwrap();
    client
        .set_context("other".to_string(), HashMap::new())
        .await
        .unwrap();
    client.sign_out().await;
    let session = client.begin_flow_session();
    client.track_flow_event("flow_completed", &session, Some("flow_1"), Some("s9"));
    client.flush_events().await;
    let events = sent_events(&transport);
    let identify: Vec<_> = events
        .iter()
        .filter(|e| e["event_type"] == "identify")
        .collect();
    assert_eq!(identify.len(), 1);
    assert_eq!(identify[0]["user_id"], "user-42");
    assert!(identify[0]["anonymous_id"].as_str().unwrap().len() >= 32);
}

#[tokio::test(flavor = "current_thread")]
async fn flow_events_carry_the_flow_and_never_answers() {
    let snapshot = r#"{ "snapshot": { "schemaVersion": 1, "version": 1, "flags": [], "segments": [],
        "onboardingFlows": [{ "flowId": "flow_1", "graph": {}, "version": 2 }] } }"#;
    let (client, transport, _dir) =
        client_with_cache(CoproductConfig::default(), Some(snapshot)).await;
    let session = client.begin_flow_session();
    client.track_flow_event("flow_started", &session, Some("flow_1"), None);
    client.track_flow_event("screen_viewed", &session, Some("flow_1"), Some("s1"));
    client.track_flow_event("not_an_event", &session, Some("flow_1"), None);
    client.track_flow_event("flow_dismissed", &session, Some("flow_1"), Some("s1"));
    client.track_flow_event("screen_viewed", &session, Some("unknown_flow"), Some("s1"));
    client.flush_events().await;
    let events = sent_events(&transport);
    let kinds: Vec<&str> = events
        .iter()
        .map(|e| e["event_type"].as_str().unwrap())
        .collect();
    assert_eq!(
        kinds,
        [
            "flow_started",
            "screen_viewed",
            "flow_dismissed",
            "screen_viewed"
        ]
    );
    assert_eq!(events[1]["session_id"], session.as_str());
    assert_eq!(events[1]["flow_version"], 2);
    assert!(events[3].get("flow_version").is_none());
    assert!(events.iter().all(|e| e.get("answers").is_none()));
}

#[tokio::test(flavor = "current_thread")]
async fn device_context_comes_from_sdk_layers_only() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client
        .set_auto_populated_attributes(HashMap::from([
            ("platform".to_string(), AttributeValue::String("ios".into())),
            (
                "app_version".to_string(),
                AttributeValue::String("4.5.6".into()),
            ),
            ("app_build".to_string(), AttributeValue::Number(77.0)),
            (
                "device_type".to_string(),
                AttributeValue::String("phone".into()),
            ),
        ]))
        .await;
    client
        .update_attributes(HashMap::from([(
            "locale".to_string(),
            AttributeValue::String("secret".into()),
        )]))
        .await;
    let presentation = client.begin_paywall_presentation("pw_1", 1, None);
    client.track_paywall_event(
        &presentation,
        "paywall_closed",
        &PaywallEventDetail::default(),
    );
    client.flush_events().await;
    let events = sent_events(&transport);
    assert_eq!(events[0]["platform"], "ios");
    assert_eq!(events[0]["app_version"], "4.5.6");
    assert_eq!(events[0]["app_build"], "77");
    assert_eq!(events[0]["device_type"], "phone");
    assert!(events[0].get("locale").is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn a_value_the_server_would_refuse_is_left_out() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client
        .set_auto_populated_attributes(HashMap::from([
            (
                "device_type".to_string(),
                AttributeValue::String("watch".into()),
            ),
            (
                "platform".to_string(),
                AttributeValue::String("x".repeat(129)),
            ),
        ]))
        .await;
    let presentation =
        client.begin_paywall_presentation("pw_1", -4, Some("f".repeat(129).as_str()));
    assert_eq!(presentation.paywall_version, 0);
    client.track_paywall_event(
        &presentation,
        "paywall_closed",
        &PaywallEventDetail::default(),
    );
    client.flush_events().await;
    let events = sent_events(&transport);
    assert!(events[0].get("device_type").is_none());
    assert!(events[0].get("platform").is_none());
    assert!(events[0].get("placement_flag").is_none());
    assert_eq!(events[0]["paywall_version"], 0);
}

#[tokio::test(flavor = "current_thread")]
async fn a_paywall_event_type_outside_the_four_is_ignored() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let presentation = client.begin_paywall_presentation("pw_1", 1, None);
    client.track_paywall_event(&presentation, "identify", &PaywallEventDetail::default());
    client.track_paywall_event(
        &presentation,
        "paywall_closed",
        &PaywallEventDetail::default(),
    );
    client.flush_events().await;
    assert_eq!(sent_events(&transport).len(), 2);
}

async fn client_in(dir: &TempDir) -> Arc<CoproductClient> {
    CoproductClient::initialize(
        KEY.to_string(),
        "coproduct-ios/9.9.9".to_string(),
        CoproductConfig::default(),
        dir.path().to_string_lossy().into_owned(),
        Arc::new(RecordingTransport::default()),
        Arc::new(MemoryStore::default()),
    )
    .await
    .unwrap()
}

#[tokio::test(flavor = "current_thread")]
async fn a_shut_down_client_leaves_the_events_of_the_client_that_replaced_it() {
    let dir = TempDir::new().unwrap();
    let old = client_in(&dir).await;
    old.shutdown().await;
    // The replacement shares the old client's event file
    let file = dir
        .path()
        .join("coproduct")
        .join(coproduct_core::cache::key_scope(KEY))
        .join("events.ndjson");
    let new = client_in(&dir).await;
    let session = new.begin_flow_session();
    new.track_flow_event("flow_started", &session, Some("flow_1"), None);
    new.track_flow_event("screen_viewed", &session, Some("flow_1"), Some("s1"));
    assert_eq!(EventBuffer::open(file.clone(), 1_000).len(), 2);

    old.set_analytics_enabled(false);

    assert_eq!(EventBuffer::open(file, 1_000).len(), 2);
    new.shutdown().await;
}

/// The URL of every event batch the transport received
fn event_urls(transport: &RecordingTransport) -> Vec<String> {
    transport
        .0
        .lock()
        .iter()
        .filter(|r| r.url.ends_with("/v1/collect"))
        .map(|r| r.url.clone())
        .collect()
}

async fn sent_paywall_batch(config: CoproductConfig) -> Vec<String> {
    let (client, transport, _dir) = client(config).await;
    let presentation = client.begin_paywall_presentation("pw_1", 1, None);
    client.track_paywall_event(&presentation, "paywall_closed", &Default::default());
    client.flush_events().await;
    event_urls(&transport)
}

#[tokio::test(flavor = "current_thread")]
async fn events_go_to_the_events_host_by_default() {
    let urls = sent_paywall_batch(CoproductConfig::default()).await;
    assert_eq!(urls, vec!["https://events.coproduct.app/v1/collect"]);
}

#[tokio::test(flavor = "current_thread")]
async fn events_follow_an_endpoint_the_host_sets() {
    let urls = sent_paywall_batch(CoproductConfig {
        endpoint: Some("http://127.0.0.1:8788".to_string()),
        ..CoproductConfig::default()
    })
    .await;
    assert_eq!(urls, vec!["http://127.0.0.1:8788/v1/collect"]);
}
