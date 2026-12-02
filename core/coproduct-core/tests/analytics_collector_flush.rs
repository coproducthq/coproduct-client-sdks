use std::collections::HashSet;
use std::sync::{Arc, Barrier};
use std::time::Duration;

use async_trait::async_trait;
use coproduct_core::analytics::buffer::EventBuffer;
use coproduct_core::analytics::collector::{
    EventCollector, FlushOutcome, FlushTarget, MAX_BATCH_BYTES,
};
use coproduct_core::analytics::event::{SdkEvent, event_type};
use coproduct_core::transport::{
    HttpHeader, HttpMethod, HttpRequest, HttpResponse, Transport, TransportError,
};
use futures::channel::oneshot;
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

/// A transport that holds every request open until the test releases it, so a
/// test can act while a flush is waiting on the server
#[derive(Default)]
struct GatedTransport {
    requests: Mutex<Vec<HttpRequest>>,
    gates: Mutex<Vec<Option<oneshot::Sender<()>>>>,
}

impl std::fmt::Debug for GatedTransport {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GatedTransport").finish_non_exhaustive()
    }
}

impl GatedTransport {
    fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Wait until `count` requests have reached the server
    async fn wait_for_requests(&self, count: usize) {
        let reached = async {
            while self.requests.lock().len() < count {
                tokio::task::yield_now().await;
            }
        };
        tokio::time::timeout(Duration::from_secs(5), reached)
            .await
            .unwrap_or_else(|_| panic!("request {count} never reached the server"));
    }

    /// Let the request at `index` complete with `202`
    fn release(&self, index: usize) {
        if let Some(gate) = self.gates.lock()[index].take() {
            let _ = gate.send(());
        }
    }

    /// The ids of every event sent, in request order
    fn sent_ids(&self) -> Vec<String> {
        sent_ids(&self.requests.lock())
    }
}

#[async_trait]
impl Transport for GatedTransport {
    async fn request(&self, req: HttpRequest) -> Result<HttpResponse, TransportError> {
        let (release, released) = oneshot::channel();
        self.gates.lock().push(Some(release));
        self.requests.lock().push(req);
        let _ = released.await;
        Ok(HttpResponse {
            status: 202,
            body: Vec::new(),
            headers: Vec::new(),
        })
    }
}

fn sent_ids(requests: &[HttpRequest]) -> Vec<String> {
    requests
        .iter()
        .flat_map(|request| {
            let body: serde_json::Value =
                serde_json::from_slice(request.body.as_ref().unwrap()).unwrap();
            body["events"]
                .as_array()
                .unwrap()
                .iter()
                .map(|e| e["event_id"].as_str().unwrap().to_string())
                .collect::<Vec<_>>()
        })
        .collect()
}

fn target(transport: Arc<dyn Transport>) -> FlushTarget {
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
    assert_eq!(request.url, "https://sdk.example.test/v1/collect");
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

#[tokio::test(flavor = "current_thread")]
async fn a_flush_that_finds_another_running_has_its_events_sent_by_the_running_flush() {
    let c = collector();
    // Four full batches, so the running flush reaches its request cap
    for _ in 0..200 {
        c.track(event(event_type::SCREEN_VIEWED));
    }
    let transport = GatedTransport::new();
    let flush_target = target(transport.clone());
    let late = event(event_type::PAYWALL_CLOSED);
    let late_id = late.event_id.clone();
    let driver = async {
        for index in 0..3 {
            transport.wait_for_requests(index + 1).await;
            transport.release(index);
        }
        transport.wait_for_requests(4).await;
        // While the last request under the cap is out, another caller records
        // an event and asks for a flush
        c.track(late);
        assert_eq!(c.flush(&flush_target).await, FlushOutcome::AlreadyRunning);
        transport.release(3);
        transport.wait_for_requests(5).await;
        transport.release(4);
    };
    let (outcome, ()) = tokio::join!(c.flush(&flush_target), driver);
    assert_eq!(outcome, FlushOutcome::Sent { events: 201 });
    assert_eq!(c.pending(), 0);
    assert_eq!(transport.sent_ids().last(), Some(&late_id));
}

#[tokio::test(flavor = "current_thread")]
async fn an_event_tracked_during_the_final_post_is_sent_without_any_further_call() {
    let c = collector();
    c.track(event(event_type::PAYWALL_CLOSED));
    let transport = GatedTransport::new();
    let flush_target = target(transport.clone());
    let late = event(event_type::SCREEN_VIEWED);
    let late_id = late.event_id.clone();
    let driver = async {
        transport.wait_for_requests(1).await;
        c.track(late);
        transport.release(0);
        transport.wait_for_requests(2).await;
        transport.release(1);
    };
    let (outcome, ()) = tokio::join!(c.flush(&flush_target), driver);
    assert_eq!(outcome, FlushOutcome::Sent { events: 2 });
    assert_eq!(c.pending(), 0);
    assert_eq!(transport.sent_ids().last(), Some(&late_id));
}

#[tokio::test(flavor = "current_thread")]
async fn a_terminal_event_tracked_during_a_flush_keeps_its_send_now_trigger() {
    let c = collector();
    // Due by count, not by a terminal event, and enough to reach the request cap
    for _ in 0..200 {
        c.track(event(event_type::SCREEN_VIEWED));
    }
    let transport = GatedTransport::new();
    let flush_target = target(transport.clone());
    let driver = async {
        for index in 0..3 {
            transport.wait_for_requests(index + 1).await;
            transport.release(index);
        }
        transport.wait_for_requests(4).await;
        c.track(event(event_type::PAYWALL_CLOSED));
        transport.release(3);
    };
    let (outcome, ()) = tokio::join!(c.flush(&flush_target), driver);
    assert_eq!(outcome, FlushOutcome::Sent { events: 200 });
    assert_eq!(c.pending(), 1);
    // The terminal event alone still makes the next flush due
    assert_eq!(
        c.flush(&target(RecordingTransport::new(202))).await,
        FlushOutcome::Sent { events: 1 }
    );
}

#[tokio::test(flavor = "current_thread")]
async fn two_concurrent_flushes_never_send_the_same_event_twice() {
    let c = collector();
    c.track(event(event_type::PAYWALL_CLOSED));
    let transport = GatedTransport::new();
    let flush_target = target(transport.clone());
    let driver = async {
        transport.wait_for_requests(1).await;
        c.track(event(event_type::PURCHASE_RESULT));
        assert_eq!(c.flush(&flush_target).await, FlushOutcome::AlreadyRunning);
        transport.release(0);
        transport.wait_for_requests(2).await;
        transport.release(1);
    };
    let (outcome, ()) = tokio::join!(c.flush(&flush_target), driver);
    assert_eq!(outcome, FlushOutcome::Sent { events: 2 });
    let ids = transport.sent_ids();
    assert_eq!(ids.len(), 2);
    assert_eq!(ids.iter().collect::<HashSet<_>>().len(), 2);
}

/// Races a terminal event and its flush against a flush that is finishing, on
/// two threads, many times. Whichever side wins, every event is sent exactly
/// once and nothing waits once both calls return
#[test]
fn an_event_tracked_as_a_flush_finishes_is_sent_exactly_once() {
    for round in 0..5_000 {
        let c = collector();
        c.track(event(event_type::PAYWALL_CLOSED));
        let transport = RecordingTransport::new(202);
        let flush_target = target(transport.clone());
        let start = Barrier::new(2);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                start.wait();
                futures::executor::block_on(c.flush(&flush_target));
            });
            scope.spawn(|| {
                start.wait();
                for _ in 0..(round % 200) {
                    std::hint::spin_loop();
                }
                c.track(event(event_type::PAYWALL_CLOSED));
                futures::executor::block_on(c.flush(&flush_target));
            });
        });
        let ids = sent_ids(&transport.requests.lock());
        assert_eq!(c.pending(), 0, "round {round} left an event waiting");
        assert_eq!(ids.len(), 2, "round {round}");
        assert_eq!(ids.iter().collect::<HashSet<_>>().len(), 2, "round {round}");
    }
}
