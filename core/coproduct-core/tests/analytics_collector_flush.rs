use std::sync::Arc;

use async_trait::async_trait;
use coproduct_core::analytics::buffer::EventBuffer;
use coproduct_core::analytics::collector::{
    EventCollector, FlushOutcome, FlushTarget, MAX_BATCH_BYTES,
};
use coproduct_core::analytics::event::{SdkEvent, event_type};
use coproduct_core::transport::{
    HttpHeader, HttpMethod, HttpRequest, HttpResponse, Transport, TransportError,
};
use parking_lot::Mutex;
use tempfile::TempDir;

#[derive(Debug)]
struct RecordingTransport {
    status: u16,
    body: Vec<u8>,
    headers: Vec<HttpHeader>,
    unreachable: bool,
    requests: Mutex<Vec<HttpRequest>>,
}

impl RecordingTransport {
    fn build(status: u16, body: &str, headers: Vec<HttpHeader>, unreachable: bool) -> Arc<Self> {
        Arc::new(Self {
            status,
            body: body.as_bytes().to_vec(),
            headers,
            unreachable,
            requests: Mutex::new(Vec::new()),
        })
    }

    fn new(status: u16) -> Arc<Self> {
        Self::build(status, "", Vec::new(), false)
    }

    fn replying(status: u16, body: &str) -> Arc<Self> {
        Self::build(status, body, Vec::new(), false)
    }

    fn with_header(status: u16, name: &str, value: &str) -> Arc<Self> {
        let header = HttpHeader {
            name: name.to_string(),
            value: value.to_string(),
        };
        Self::build(status, "", vec![header], false)
    }

    fn unreachable() -> Arc<Self> {
        Self::build(0, "", Vec::new(), true)
    }
}

#[async_trait]
impl Transport for RecordingTransport {
    async fn request(&self, req: HttpRequest) -> Result<HttpResponse, TransportError> {
        self.requests.lock().push(req);
        if self.unreachable {
            return Err(TransportError::NetworkUnreachable);
        }
        Ok(HttpResponse {
            status: self.status,
            body: self.body.clone(),
            headers: self.headers.clone(),
        })
    }
}

fn target(transport: Arc<RecordingTransport>) -> FlushTarget {
    FlushTarget {
        endpoint: "https://sdk.example.test/".to_string(),
        sdk_key: "cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa".to_string(),
        user_agent: "coproduct-ios/1.2.3".to_string(),
        transport,
    }
}

fn collector() -> EventCollector {
    EventCollector::new(true, EventBuffer::in_memory(1_000))
}

fn event(kind: &str) -> SdkEvent {
    SdkEvent::new(kind, "anon-1")
}

/// An event whose serialized form is exactly `bytes` long
fn event_of_size(bytes: usize) -> SdkEvent {
    let mut e = event(event_type::SCREEN_VIEWED);
    e.properties = Some(serde_json::json!({ "p": "" }));
    let base = serde_json::to_vec(&e).unwrap().len();
    e.properties = Some(serde_json::json!({ "p": "x".repeat(bytes - base) }));
    e
}

#[tokio::test(flavor = "current_thread")]
async fn a_terminal_event_makes_the_flush_send_one_request() {
    let c = collector();
    c.track(event(event_type::PAYWALL_IMPRESSION));
    c.track(event(event_type::PAYWALL_CLOSED));
    let transport = RecordingTransport::replying(202, r#"{"accepted":2,"rejected":[]}"#);
    assert_eq!(
        c.flush(&target(transport.clone())).await,
        FlushOutcome::Sent { events: 2 }
    );
    let requests = transport.requests.lock();
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(request.method, HttpMethod::Post);
    assert_eq!(request.url, "https://sdk.example.test/v1/events");
    let header = |name: &str| {
        request
            .headers
            .iter()
            .find(|h| h.name == name)
            .map(|h| h.value.clone())
    };
    assert_eq!(
        header("Authorization").as_deref(),
        Some("Bearer cpk_mob_rsttestaaaaaaaaaaaaaaaaaaaaaaaaa")
    );
    assert_eq!(header("Content-Type").as_deref(), Some("application/json"));
    assert_eq!(header("User-Agent").as_deref(), Some("coproduct-ios/1.2.3"));
    let body: serde_json::Value = serde_json::from_slice(request.body.as_ref().unwrap()).unwrap();
    assert_eq!(body["schema_version"], 1);
    assert_eq!(body["events"].as_array().unwrap().len(), 2);
    assert_eq!(c.pending(), 0);
}

#[tokio::test(flavor = "current_thread")]
async fn rejected_events_are_dropped_and_never_resent() {
    let c = collector();
    c.track(event(event_type::PAYWALL_IMPRESSION));
    c.track(event(event_type::PAYWALL_CLOSED));
    let reply = r#"{"accepted":1,"rejected":[{"index":1,"reason":"invalid_event"}]}"#;
    let outcome = c
        .flush(&target(RecordingTransport::replying(202, reply)))
        .await;
    assert_eq!(outcome, FlushOutcome::Sent { events: 1 });
    assert_eq!(c.pending(), 0);
}

#[tokio::test(flavor = "current_thread")]
async fn an_empty_success_body_counts_every_event_as_accepted() {
    let c = collector();
    c.track(event(event_type::PAYWALL_IMPRESSION));
    c.track(event(event_type::PAYWALL_CLOSED));
    assert_eq!(
        c.flush(&target(RecordingTransport::new(202))).await,
        FlushOutcome::Sent { events: 2 }
    );
    assert_eq!(c.pending(), 0);
}

#[tokio::test(flavor = "current_thread")]
async fn a_lone_non_terminal_event_is_not_due() {
    let c = collector();
    c.track(event(event_type::SCREEN_VIEWED));
    let transport = RecordingTransport::new(202);
    assert_eq!(
        c.flush(&target(transport.clone())).await,
        FlushOutcome::NotDue
    );
    assert!(transport.requests.lock().is_empty());
    assert_eq!(c.pending(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn twenty_waiting_events_are_due() {
    let c = collector();
    for _ in 0..20 {
        c.track(event(event_type::SCREEN_VIEWED));
    }
    assert_eq!(
        c.flush(&target(RecordingTransport::new(200))).await,
        FlushOutcome::Sent { events: 20 }
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_server_error_keeps_the_events_and_backs_off() {
    for failing in [
        RecordingTransport::new(503),
        RecordingTransport::new(500),
        RecordingTransport::unreachable(),
    ] {
        let c = collector();
        c.track(event(event_type::PURCHASE_RESULT));
        assert_eq!(c.flush(&target(failing)).await, FlushOutcome::Retry);
        assert_eq!(c.pending(), 1);
        let next = RecordingTransport::new(202);
        assert_eq!(
            c.flush(&target(next.clone())).await,
            FlushOutcome::BackingOff
        );
        assert!(next.requests.lock().is_empty());
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_rate_limit_keeps_the_events_and_honors_retry_after() {
    let c = collector();
    c.track(event(event_type::PURCHASE_RESULT));
    let limited = RecordingTransport::with_header(429, "Retry-After", "3600");
    assert_eq!(c.flush(&target(limited)).await, FlushOutcome::Retry);
    assert_eq!(c.pending(), 1);
    assert_eq!(
        c.flush(&target(RecordingTransport::new(202))).await,
        FlushOutcome::BackingOff
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_zero_retry_after_allows_the_next_flush_at_once() {
    let c = collector();
    c.track(event(event_type::PURCHASE_RESULT));
    let limited = RecordingTransport::with_header(429, "retry-after", "0");
    assert_eq!(c.flush(&target(limited)).await, FlushOutcome::Retry);
    assert_eq!(
        c.flush(&target(RecordingTransport::new(202))).await,
        FlushOutcome::Sent { events: 1 }
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_rate_limit_without_retry_after_still_backs_off() {
    let c = collector();
    c.track(event(event_type::PURCHASE_RESULT));
    assert_eq!(
        c.flush(&target(RecordingTransport::new(429))).await,
        FlushOutcome::Retry
    );
    assert_eq!(
        c.flush(&target(RecordingTransport::new(202))).await,
        FlushOutcome::BackingOff
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_rejected_batch_is_dropped_so_it_cannot_block_later_events() {
    for status in [400, 413, 422] {
        let c = collector();
        c.track(event(event_type::PURCHASE_RESULT));
        assert_eq!(
            c.flush(&target(RecordingTransport::new(status))).await,
            FlushOutcome::Sent { events: 0 }
        );
        assert_eq!(c.pending(), 0, "status {status}");
        c.track(event(event_type::PURCHASE_RESULT));
        assert_eq!(
            c.flush(&target(RecordingTransport::new(202))).await,
            FlushOutcome::Sent { events: 1 }
        );
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_refused_key_drops_the_batch_and_backs_off() {
    for status in [401, 403] {
        let c = collector();
        c.track(event(event_type::PURCHASE_RESULT));
        assert_eq!(
            c.flush(&target(RecordingTransport::new(status))).await,
            FlushOutcome::Rejected
        );
        assert_eq!(c.pending(), 0, "status {status}");
        c.track(event(event_type::PURCHASE_RESULT));
        let next = RecordingTransport::new(202);
        assert_eq!(
            c.flush(&target(next.clone())).await,
            FlushOutcome::BackingOff
        );
        assert!(next.requests.lock().is_empty());
        assert_eq!(c.pending(), 1);
    }
}

#[tokio::test(flavor = "current_thread")]
async fn a_batch_stops_at_the_byte_cap() {
    let c = collector();
    for _ in 0..50 {
        c.track(event_of_size(2040));
    }
    let transport = RecordingTransport::new(202);
    assert_eq!(
        c.flush(&target(transport.clone())).await,
        FlushOutcome::Sent { events: 50 }
    );
    let requests = transport.requests.lock();
    assert_eq!(
        requests.len(),
        2,
        "50 events of 2040 bytes do not fit one 100,000 byte batch"
    );
    for request in requests.iter() {
        assert!(request.body.as_ref().unwrap().len() <= MAX_BATCH_BYTES + 100);
    }
}

#[tokio::test(flavor = "current_thread")]
async fn an_event_over_the_size_limit_is_dropped_when_recorded() {
    let c = collector();
    c.track(event_of_size(2049));
    assert_eq!(c.pending(), 0);
    c.track(event_of_size(2048));
    assert_eq!(c.pending(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn a_disabled_collector_buffers_and_sends_nothing() {
    let c = EventCollector::new(false, EventBuffer::in_memory(1_000));
    c.track(event(event_type::PURCHASE_RESULT));
    let transport = RecordingTransport::new(200);
    assert_eq!(
        c.flush(&target(transport.clone())).await,
        FlushOutcome::Disabled
    );
    assert_eq!(c.pending(), 0);
    assert!(transport.requests.lock().is_empty());
}

#[tokio::test(flavor = "current_thread")]
async fn turning_collection_off_purges_what_was_waiting() {
    let c = collector();
    c.track(event(event_type::PURCHASE_RESULT));
    c.set_enabled(false);
    assert_eq!(c.pending(), 0);
    c.set_enabled(true);
    c.track(event(event_type::PURCHASE_RESULT));
    assert_eq!(c.pending(), 1);
}

#[tokio::test(flavor = "current_thread")]
async fn events_left_by_a_previous_launch_are_due_at_once() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let first = EventCollector::new(true, EventBuffer::open(path.clone(), 1_000));
    first.track(event(event_type::SCREEN_VIEWED));
    drop(first);
    let second = EventCollector::new(true, EventBuffer::open(path, 1_000));
    assert_eq!(
        second.flush(&target(RecordingTransport::new(200))).await,
        FlushOutcome::Sent { events: 1 }
    );
}

#[tokio::test(flavor = "current_thread")]
async fn a_paywall_requested_by_onboarding_is_consumed_once() {
    let c = collector();
    c.note_paywall_requested("pw_1");
    assert!(c.take_paywall_entry("pw_1"));
    assert!(!c.take_paywall_entry("pw_1"));
    assert!(!c.take_paywall_entry("pw_2"));
}

#[tokio::test(flavor = "current_thread")]
async fn an_empty_buffer_is_idle() {
    let c = collector();
    assert_eq!(
        c.flush(&target(RecordingTransport::new(200))).await,
        FlushOutcome::Idle
    );
}
