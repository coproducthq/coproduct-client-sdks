use std::collections::HashMap;
use std::sync::Arc;

use async_trait::async_trait;
use coproduct_core::client::CoproductClient;
use coproduct_core::config::CoproductConfig;
use coproduct_core::secure_store::{SecureStore, SecureStoreError};
use coproduct_core::transport::{HttpRequest, HttpResponse, Transport, TransportError};
use parking_lot::Mutex;
use tempfile::TempDir;

const KEY: &str = "cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa";

/// The shape the production snapshot endpoint serves: no onboarding flows
const SNAPSHOT_WITHOUT_FLOWS: &str =
    r#"{ "snapshot": { "schemaVersion": 1, "version": 1, "segments": [], "flags": [] } }"#;

const SNAPSHOT_WITH_FLOW: &str = r#"{ "snapshot": { "schemaVersion": 1, "version": 1,
    "segments": [], "flags": [],
    "onboardingFlows": [{ "flowId": "f1", "graph": {}, "version": 2 }] } }"#;

const SCREEN: &str = r#"<input type="radio" name="goal" value="sleep">"#;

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

async fn client(snapshot: &str) -> (Arc<CoproductClient>, Arc<RecordingTransport>, TempDir) {
    let dir = TempDir::new().unwrap();
    let cache_dir = dir.path().to_string_lossy().into_owned();
    coproduct_core::cache::write_snapshot(&cache_dir, KEY, snapshot.as_bytes()).unwrap();
    let transport = Arc::new(RecordingTransport::default());
    let client = CoproductClient::initialize(
        KEY.to_string(),
        "coproduct-flutter/9.9.9".to_string(),
        CoproductConfig::default(),
        cache_dir,
        transport.clone(),
        Arc::new(MemoryStore::default()),
    )
    .await
    .unwrap();
    (client, transport, dir)
}

fn goal_answer() -> HashMap<String, Vec<String>> {
    HashMap::from([("goal".to_string(), vec!["sleep".to_string()])])
}

/// Report a run through f1 with one answer, flush, and return every flow and
/// answer event the server received
async fn sent_flow_events(
    client: &CoproductClient,
    transport: &RecordingTransport,
) -> Vec<serde_json::Value> {
    let session = client.begin_flow_session();
    client.track_flow_event("flow_started", &session, Some("f1"), None);
    client.track_flow_answers("f1", "goal", SCREEN, &goal_answer());
    client.track_flow_event("flow_completed", &session, Some("f1"), None);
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
        .filter(|e| {
            matches!(
                e["event_type"].as_str(),
                Some("flow_started" | "flow_completed" | "answer_selected")
            )
        })
        .collect()
}

fn types(events: &[serde_json::Value]) -> Vec<&str> {
    events
        .iter()
        .map(|e| e["event_type"].as_str().unwrap())
        .collect()
}

#[tokio::test(flavor = "current_thread")]
async fn a_noted_flow_version_reaches_flow_and_answer_events() {
    let (client, transport, _dir) = client(SNAPSHOT_WITHOUT_FLOWS).await;
    client.note_flow_version("f1", 8);
    let events = sent_flow_events(&client, &transport).await;
    assert_eq!(
        types(&events),
        ["flow_started", "answer_selected", "flow_completed"]
    );
    for event in &events {
        assert_eq!(event["flow_version"], 8, "{event}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn without_a_known_version_answers_are_not_sent() {
    let (client, transport, _dir) = client(SNAPSHOT_WITHOUT_FLOWS).await;
    let events = sent_flow_events(&client, &transport).await;
    assert_eq!(types(&events), ["flow_started", "flow_completed"]);
    for event in &events {
        assert!(event.get("flow_version").is_none(), "{event}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn the_snapshot_version_wins_over_a_noted_version() {
    let (client, transport, _dir) = client(SNAPSHOT_WITH_FLOW).await;
    client.note_flow_version("f1", 8);
    let events = sent_flow_events(&client, &transport).await;
    assert_eq!(events.len(), 3);
    for event in &events {
        assert_eq!(event["flow_version"], 2, "{event}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_negative_version_is_ignored() {
    let (client, transport, _dir) = client(SNAPSHOT_WITHOUT_FLOWS).await;
    client.note_flow_version("f1", 8);
    client.note_flow_version("f1", -1);
    let events = sent_flow_events(&client, &transport).await;
    assert_eq!(events.len(), 3);
    for event in &events {
        assert_eq!(event["flow_version"], 8, "{event}");
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_later_note_replaces_the_earlier_version() {
    let (client, transport, _dir) = client(SNAPSHOT_WITHOUT_FLOWS).await;
    client.note_flow_version("f1", 8);
    client.note_flow_version("f1", 9);
    let events = sent_flow_events(&client, &transport).await;
    assert_eq!(events.len(), 3);
    for event in &events {
        assert_eq!(event["flow_version"], 9, "{event}");
    }
}
