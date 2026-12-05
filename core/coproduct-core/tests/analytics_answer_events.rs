use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::Arc;

use async_trait::async_trait;
use coproduct_core::analytics::answers::{choice_options, is_option_id};
use coproduct_core::client::CoproductClient;
use coproduct_core::config::CoproductConfig;
use coproduct_core::context::AttributeValue;
use coproduct_core::secure_store::{SecureStore, SecureStoreError};
use coproduct_core::transport::{HttpRequest, HttpResponse, Transport, TransportError};
use parking_lot::Mutex;
use tempfile::TempDir;

const KEY: &str = "cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa";

const SNAPSHOT: &str = r#"{ "snapshot": { "schemaVersion": 1, "version": 1, "segments": [],
    "flags": [{ "key": "onboarding-main", "type": "STRING",
        "variations": [{ "key": "v1", "value": "flow_0" }, { "key": "v2", "value": "flow_1" }],
        "fallthroughVariation": "v2", "targetingRules": [] }],
    "onboardingFlows": [{ "flowId": "flow_1", "graph": {}, "version": 2 }] } }"#;

const GOAL_SCREEN: &str = r#"
<h1>What brings you here?</h1>
<form>
  <label><input type="radio" name="goal" value="lose_weight"> Lose weight</label>
  <label><input type='radio' name='goal' value='sleep.better'> Sleep better</label>
  <label><INPUT TYPE="checkbox" name="extras" value="coach" /> A coach</label>
  <select name="level"><option value="beginner">Beginner</option><option value="pro">Pro</option></select>
  <input type="radio" name="tone" value="Very friendly">
  <input type="text" name="nickname" placeholder="Your name">
  <textarea name="why"></textarea>
  <!-- <input type="radio" name="goal" value="commented_out"> -->
</form>
<a href="coproduct-action:answer?pace=slow&amp;style=calm">Slow and calm</a>
"#;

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

async fn client(
    config: CoproductConfig,
) -> (Arc<CoproductClient>, Arc<RecordingTransport>, TempDir) {
    let dir = TempDir::new().unwrap();
    let cache_dir = dir.path().to_string_lossy().into_owned();
    coproduct_core::cache::write_snapshot(&cache_dir, KEY, SNAPSHOT.as_bytes()).unwrap();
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

fn answers(pairs: &[(&str, &[&str])]) -> HashMap<String, Vec<String>> {
    pairs
        .iter()
        .map(|(key, values)| {
            (
                key.to_string(),
                values.iter().map(|v| v.to_string()).collect(),
            )
        })
        .collect()
}

/// Queue a terminal event so the flush is due, send, and return the
/// `answer_selected` events the server received
async fn sent_answers(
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
        .filter(|e| e["event_type"] == "answer_selected")
        .collect()
}

#[test]
fn the_scanner_reads_radio_checkbox_select_and_answer_links_only() {
    let options = choice_options(GOAL_SCREEN);
    let set = |values: &[&str]| {
        values
            .iter()
            .map(|v| v.to_string())
            .collect::<BTreeSet<_>>()
    };
    assert_eq!(options["goal"], set(&["lose_weight", "sleep.better"]));
    assert_eq!(options["extras"], set(&["coach"]));
    assert_eq!(options["level"], set(&["beginner", "pro"]));
    assert_eq!(options["pace"], set(&["slow"]));
    assert_eq!(options["style"], set(&["calm"]));
    assert_eq!(options["tone"], set(&["Very friendly"]));
    assert!(!options.contains_key("nickname"));
    assert!(!options.contains_key("why"));
}

#[test]
fn an_option_id_has_no_spaces_and_fits_the_server_rule() {
    assert!(is_option_id("sleep.better"));
    assert!(is_option_id("a:b-c_d"));
    assert!(!is_option_id("Very friendly"));
    assert!(!is_option_id(""));
    assert!(!is_option_id(&"x".repeat(129)));
    assert!(!is_option_id("caf\u{e9}"));
}

#[tokio::test(flavor = "current_thread")]
async fn choice_answers_send_only_authored_option_ids() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.note_placement_read("onboarding-main");
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[
            ("goal", &["sleep.better", "my own words", "sleep.better"]),
            ("extras", &["coach"]),
            ("level", &["pro"]),
            ("pace", &["slow"]),
        ]),
    );
    let events = sent_answers(&client, &transport).await;
    let sent: Vec<serde_json::Value> = events.iter().map(|e| e["option_ids"].clone()).collect();
    assert_eq!(
        sent,
        [
            serde_json::json!(["coach"]),
            serde_json::json!(["sleep.better"]),
            serde_json::json!(["pro"]),
            serde_json::json!(["slow"]),
        ]
    );
    for event in &events {
        assert_eq!(event["flow_id"], "flow_1");
        assert_eq!(event["flow_version"], 2);
        assert_eq!(event["variation_key"], "v2");
        assert_eq!(event["screen_id"], "goal");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn free_text_input_produces_no_event() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[
            ("nickname", &["Basil"]),
            ("why", &["I want to sleep better"]),
        ]),
    );
    assert!(sent_answers(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn an_option_value_the_server_would_refuse_is_not_sent() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[("tone", &["Very friendly"])]),
    );
    assert!(sent_answers(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn an_answer_carries_no_identity_session_or_device_context() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client
        .identify("user-42".to_string(), HashMap::new(), true)
        .await
        .unwrap();
    client
        .set_auto_populated_attributes(HashMap::from([
            ("platform".to_string(), AttributeValue::String("ios".into())),
            (
                "app_version".to_string(),
                AttributeValue::String("4.5.6".into()),
            ),
        ]))
        .await;
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[("goal", &["lose_weight"])]),
    );
    let events = sent_answers(&client, &transport).await;
    assert_eq!(events.len(), 1);
    let keys: HashSet<&str> = events[0]
        .as_object()
        .unwrap()
        .keys()
        .map(String::as_str)
        .collect();
    assert_eq!(
        keys,
        HashSet::from([
            "event_id",
            "event_type",
            "occurred_at",
            "flow_id",
            "flow_version",
            "variation_key",
            "screen_id",
            "option_ids",
        ])
    );
}

#[tokio::test(flavor = "current_thread")]
async fn the_variation_is_default_when_no_placement_read_served_the_flow() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[("goal", &["lose_weight"])]),
    );
    let events = sent_answers(&client, &transport).await;
    assert_eq!(events[0]["variation_key"], "default");
}

#[tokio::test(flavor = "current_thread")]
async fn answers_for_another_screen_or_an_unknown_flow_send_nothing() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let goal = answers(&[("goal", &["lose_weight"])]);
    client.track_flow_answers("flow_1", "welcome", "<p>Hi</p>", &goal);
    client.track_flow_answers("unknown_flow", "goal", GOAL_SCREEN, &goal);
    assert!(sent_answers(&client, &transport).await.is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn at_most_twenty_option_ids_travel() {
    let (client, transport, _dir) = client(CoproductConfig::default()).await;
    let html: String = (0..25)
        .map(|i| format!(r#"<input type="checkbox" name="topics" value="t{i}">"#))
        .collect();
    let picked: Vec<String> = (0..25).map(|i| format!("t{i}")).collect();
    let picked: Vec<&str> = picked.iter().map(String::as_str).collect();
    client.track_flow_answers(
        "flow_1",
        "topics",
        &html,
        &answers(&[("topics", picked.as_slice())]),
    );
    let events = sent_answers(&client, &transport).await;
    assert_eq!(events[0]["option_ids"].as_array().unwrap().len(), 20);
}

#[tokio::test(flavor = "current_thread")]
async fn collection_off_sends_no_answers() {
    let (client, transport, _dir) = client(CoproductConfig {
        analytics_enabled: false,
        ..CoproductConfig::default()
    })
    .await;
    client.track_flow_answers(
        "flow_1",
        "goal",
        GOAL_SCREEN,
        &answers(&[("goal", &["lose_weight"])]),
    );
    client.set_analytics_enabled(true);
    assert!(sent_answers(&client, &transport).await.is_empty());
}
