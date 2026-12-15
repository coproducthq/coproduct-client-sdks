use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use coproduct_core::client::CoproductClient;
use coproduct_core::config::CoproductConfig;
use coproduct_core::secure_store::{SecureStore, SecureStoreError};
use coproduct_core::snapshot::test_support::snapshot_with_flags;
use coproduct_core::snapshot::{
    Condition, Coverage, Flag, FlagType, IndexedSnapshot, Rollout, TargetingRule, Variation,
    VariationValue,
};
use coproduct_core::transport::{HttpRequest, HttpResponse, Transport, TransportError};
use parking_lot::Mutex;
use tempfile::TempDir;

const KEY: &str = "cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa";
const EXPERIMENT: &str = "33333333-4444-4555-9666-777777777777";
const EXPERIMENT_RULE: &str = "55555555-6666-4777-8888-999999999999";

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

/// A client over `dir` and `store`, so a second client can reopen what the
/// first one wrote
async fn client_in(
    dir: &TempDir,
    store: Arc<MemoryStore>,
    config: CoproductConfig,
) -> (Arc<CoproductClient>, Arc<RecordingTransport>) {
    let transport = Arc::new(RecordingTransport::default());
    let client = CoproductClient::initialize(
        KEY.to_string(),
        "coproduct-ios/9.9.9".to_string(),
        config,
        dir.path().to_string_lossy().into_owned(),
        transport.clone(),
        store,
    )
    .await
    .unwrap();
    (client, transport)
}

async fn client(
    config: CoproductConfig,
) -> (Arc<CoproductClient>, Arc<RecordingTransport>, TempDir) {
    let dir = TempDir::new().unwrap();
    let (client, transport) = client_in(&dir, Arc::new(MemoryStore::default()), config).await;
    (client, transport, dir)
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

/// `paywall-main` runs EXPERIMENT, and its experiment rule serves `v2` to every
/// user, so every read is a participant's
fn experiment_flag() -> Flag {
    let experiment = serde_json::json!({ "id": EXPERIMENT, "ruleId": EXPERIMENT_RULE, "armVariationKeys": ["v1", "v2"] });
    let mut flag = string_flag("paywall-main", "v1", Some(experiment));
    flag.targeting_rules = vec![TargetingRule {
        rule_id: EXPERIMENT_RULE.to_string(),
        condition: Condition::Always,
        coverage: Coverage(10_000),
        rollout: Rollout::Variation {
            variation: "v2".to_string(),
        },
        description: None,
        bucket_by: None,
    }];
    flag
}

fn bool_flag(key: &str) -> Flag {
    Flag {
        key: key.to_string(),
        r#type: FlagType::Bool,
        enabled: true,
        is_paused: false,
        variations: vec![
            Variation {
                key: "off".to_string(),
                value: VariationValue::Bool(false),
                name: None,
            },
            Variation {
                key: "on".to_string(),
                value: VariationValue::Bool(true),
                name: None,
            },
        ],
        off_variation: Some("off".to_string()),
        fallthrough_variation: Some("on".to_string()),
        targeting_rules: Vec::new(),
        prerequisites: Vec::new(),
        experiment: None,
    }
}

fn snapshot(version: u64) -> Arc<IndexedSnapshot> {
    let mut snapshot = snapshot_with_flags(vec![
        experiment_flag(),
        string_flag("feature-copy", "v1", None),
        bool_flag("new-checkout"),
    ]);
    snapshot.version = version;
    Arc::new(snapshot)
}

/// Queue a terminal event so the flush is due, send, and return the
/// `assignment` events the server received
async fn sent_assignments(
    client: &CoproductClient,
    transport: &RecordingTransport,
) -> Vec<serde_json::Value> {
    let session = client.begin_flow_session();
    client.track_flow_event("flow_completed", &session, None, None);
    client.flush_events().await;
    transport
        .0
        .lock()
        .iter()
        .filter(|r| r.url.ends_with("/v1/collect"))
        .flat_map(|r| {
            let body: serde_json::Value = serde_json::from_slice(r.body.as_ref().unwrap()).unwrap();
            body["events"].as_array().unwrap().clone()
        })
        .filter(|e| e["event_type"] == "assignment")
        .collect()
}

#[tokio::test(flavor = "current_thread")]
async fn a_placement_read_logs_one_assignment_per_snapshot_version() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;

    client.note_placement_read("paywall-main");
    assert_eq!(
        client.get_string("paywall-main".to_string(), String::new()),
        "pw_b"
    );
    client.get_string_details("paywall-main".to_string(), String::new());
    client
        .identify("user-42".to_string(), HashMap::new(), true)
        .await
        .unwrap();
    client.get_string("paywall-main".to_string(), String::new());

    client.swap_snapshot_for_test(snapshot(2)).await;
    client.get_string("paywall-main".to_string(), String::new());
    client.get_string("paywall-main".to_string(), String::new());

    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 2);
    assert_eq!(events[0]["placement_flag"], "paywall-main");
    assert_eq!(events[0]["variation_key"], "v2");
    assert_eq!(events[0]["experiment_id"], EXPERIMENT);
    assert!(events[0]["anonymous_id"].as_str().unwrap().len() >= 32);
    assert!(events[0].get("session_id").is_none());
    assert!(events[0].get("presentation_id").is_none());
    assert_eq!(events[1]["user_id"], "user-42");
    assert_eq!(events[1]["anonymous_id"], events[0]["anonymous_id"]);
}

#[tokio::test(flavor = "current_thread")]
async fn a_plain_flag_read_logs_its_assignment_once() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.get_string("feature-copy".to_string(), String::new());
    client.get_string("feature-copy".to_string(), String::new());
    client.get_string_details("feature-copy".to_string(), String::new());
    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["placement_flag"], "feature-copy");
    assert_eq!(events[0]["variation_key"], "v1");
    assert!(events[0].get("experiment_id").is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn a_plain_read_served_by_the_experiments_rule_carries_the_experiment_id() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.get_string("paywall-main".to_string(), String::new());
    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["placement_flag"], "paywall-main");
    assert_eq!(events[0]["variation_key"], "v2");
    assert_eq!(events[0]["experiment_id"], EXPERIMENT);
}

#[tokio::test(flavor = "current_thread")]
async fn a_bool_flag_read_logs_its_assignment() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    assert!(client.get_bool("new-checkout".to_string(), false));
    client.get_bool_details("new-checkout".to_string(), false);
    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["placement_flag"], "new-checkout");
    assert_eq!(events[0]["variation_key"], "on");
}

#[tokio::test(flavor = "current_thread")]
async fn a_plain_read_that_serves_the_default_logs_nothing() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    // No such flag, and a getter whose type the flag's value does not match
    client.get_string("no-such-flag".to_string(), String::new());
    client.get_bool("feature-copy".to_string(), false);
    assert!(sent_assignments(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn a_placement_flag_that_does_not_resolve_logs_default() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.note_placement_read("no-such-flag");
    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["placement_flag"], "no-such-flag");
    assert_eq!(events[0]["variation_key"], "default");
    assert!(events[0].get("experiment_id").is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn an_assignment_outside_the_experiments_rule_carries_no_experiment_id() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let mut flag = experiment_flag();
    // Everyone reaches the fallthrough, the control paywall, so nobody is in the test
    flag.targeting_rules.clear();
    let mut snapshot = snapshot_with_flags(vec![flag]);
    snapshot.version = 1;
    client.swap_snapshot_for_test(Arc::new(snapshot)).await;
    client.note_placement_read("paywall-main");
    let events = sent_assignments(&client, &transport).await;
    assert_eq!(events.len(), 1);
    assert_eq!(events[0]["variation_key"], "v1");
    assert!(events[0].get("experiment_id").is_none());
}

#[tokio::test(flavor = "current_thread")]
async fn a_paywall_presentation_logs_the_assignment_before_the_impression() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.begin_paywall_presentation("pw_b", 1, Some("paywall-main"));
    client.get_string("paywall-main".to_string(), String::new());

    let session = client.begin_flow_session();
    client.track_flow_event("flow_completed", &session, None, None);
    client.flush_events().await;
    let kinds: Vec<String> = transport
        .0
        .lock()
        .iter()
        .filter(|r| r.url.ends_with("/v1/collect"))
        .flat_map(|r| {
            let body: serde_json::Value = serde_json::from_slice(r.body.as_ref().unwrap()).unwrap();
            body["events"].as_array().unwrap().clone()
        })
        .map(|e| e["event_type"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        kinds,
        ["assignment", "paywall_impression", "flow_completed"]
    );
}

#[tokio::test(flavor = "current_thread")]
async fn nothing_is_logged_before_a_snapshot_is_held() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.note_placement_read("paywall-main");
    assert!(sent_assignments(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn collection_off_logs_nothing_and_turning_it_on_logs_the_next_read() {
    let (client, transport, _dir) = client(CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    })
    .await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.note_placement_read("paywall-main");
    client.set_analytics_enabled(true);
    client.get_string("paywall-main".to_string(), String::new());
    assert_eq!(sent_assignments(&client, &transport).await.len(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn turning_collection_off_forgets_what_was_sent() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.note_placement_read("paywall-main");
    client.set_analytics_enabled(false);
    client.set_analytics_enabled(true);
    client.get_string("paywall-main".to_string(), String::new());
    assert_eq!(sent_assignments(&client, &transport).await.len(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn observer_reads_log_nothing() {
    let (client, transport, _dir) = client(CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    })
    .await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.note_placement_read("paywall-main");
    client.set_analytics_enabled(true);
    let values = client.current_flag_values(vec!["paywall-main".to_string()]);
    assert_eq!(values.len(), 1);
    assert!(sent_assignments(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn placement_flags_and_sent_assignments_survive_a_restart() {
    let dir = TempDir::new().unwrap();
    let store = Arc::new(MemoryStore::default());

    let (first, first_transport) = client_in(&dir, store.clone(), CoproductConfig::default()).await;
    first.swap_snapshot_for_test(snapshot(1)).await;
    first.note_placement_read("paywall-main");
    assert_eq!(sent_assignments(&first, &first_transport).await.len(), 1);
    first.wait_identity_idle_for_test().await;
    first.shutdown().await;
    drop(first);

    let (second, second_transport) = client_in(&dir, store, CoproductConfig::default()).await;
    second.swap_snapshot_for_test(snapshot(1)).await;
    second.get_string("paywall-main".to_string(), String::new());
    second.swap_snapshot_for_test(snapshot(2)).await;
    second.get_string("paywall-main".to_string(), String::new());
    let events = sent_assignments(&second, &second_transport).await;
    assert_eq!(
        events.len(),
        1,
        "the version 1 read was already sent, the version 2 read is new"
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_presentation_while_collection_is_off_still_remembers_the_placement_flag() {
    let (client, transport, _dir) = client(CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    })
    .await;
    client.swap_snapshot_for_test(snapshot(1)).await;
    client.begin_paywall_presentation("pw_b", 1, Some("paywall-main"));
    client.set_analytics_enabled(true);
    client.get_string("paywall-main".to_string(), String::new());
    assert_eq!(sent_assignments(&client, &transport).await.len(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn a_placement_flag_noted_while_collection_is_off_survives_a_restart() {
    let dir = TempDir::new().unwrap();
    let store = Arc::new(MemoryStore::default());
    let off = CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    };

    let (first, _) = client_in(&dir, store.clone(), off).await;
    first.swap_snapshot_for_test(snapshot(1)).await;
    first.begin_paywall_presentation("pw_b", 1, Some("paywall-main"));
    first.wait_identity_idle_for_test().await;
    first.shutdown().await;
    drop(first);

    let (second, transport) = client_in(&dir, store, CoproductConfig::default()).await;
    second.swap_snapshot_for_test(snapshot(1)).await;
    second.get_string("paywall-main".to_string(), String::new());
    assert_eq!(sent_assignments(&second, &transport).await.len(), 1);
}
