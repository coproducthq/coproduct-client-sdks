use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use parking_lot::Mutex;
use serde::Deserialize;

use super::assignment::AssignmentLog;
use super::buffer::EventBuffer;
use super::event::{EVENT_SCHEMA_VERSION, EventBatch, MAX_EVENT_BYTES, SdkEvent, event_type};
use crate::transport::{HttpHeader, HttpMethod, HttpRequest, Transport};

/// Waiting events that make a flush due
pub const FLUSH_THRESHOLD: usize = 20;
/// Age of the oldest waiting event that makes a flush due
pub const FLUSH_AGE: Duration = Duration::from_secs(30);
/// Most events in one request
pub const MAX_BATCH_SIZE: usize = 50;
/// Most serialized event bytes in one request. Keeps the body under the
/// server's 131072 byte limit
pub const MAX_BATCH_BYTES: usize = 100_000;
/// Most requests in one pass of a flush. A flush runs one more pass when a
/// caller asked to flush while it was sending
pub const MAX_BATCHES_PER_FLUSH: usize = 4;
/// How long a note that onboarding asked for a paywall stays valid
pub const PAYWALL_ENTRY_TTL: Duration = Duration::from_secs(600);
/// Pause after a server error or a transport failure
pub const RETRY_BACKOFF: Duration = Duration::from_secs(30);
/// Pause after a `429` that carries no usable `Retry-After`
pub const DEFAULT_RATE_LIMIT_BACKOFF: Duration = Duration::from_secs(60);
/// Longest pause a `Retry-After` can ask for
pub const MAX_RETRY_AFTER: Duration = Duration::from_secs(3600);
/// Pause after the server refuses the SDK key
pub const AUTH_BACKOFF: Duration = Duration::from_secs(15 * 60);

/// Where and how a flush sends
pub struct FlushTarget {
    pub endpoint: String,
    pub sdk_key: String,
    pub user_agent: String,
    pub transport: Arc<dyn Transport>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FlushOutcome {
    /// Collection is off
    Disabled,
    /// Nothing waits
    Idle,
    /// A recent failure or rate limit asked the sender to wait
    BackingOff,
    /// Events wait, but no flush trigger has fired
    NotDue,
    /// Another flush is running
    AlreadyRunning,
    /// The flush finished. `events` counts the events the server accepted
    Sent { events: usize },
    /// The server or the network refused, and the events stay for a later flush
    Retry,
    /// The server refused the SDK key. The batch was dropped
    Rejected,
}

/// Releases the right to send when a flush pass ends, including when the
/// flush future is dropped mid-request
struct InFlight<'a>(&'a AtomicBool);

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::SeqCst);
    }
}

/// What makes waiting events due before the count threshold. One lock covers
/// these and every buffer write that changes them, so a flush that clears them
/// after emptying the buffer cannot erase what a concurrent `track` just set
#[derive(Debug, Default)]
struct DueTrigger {
    send_now: bool,
    oldest_enqueued: Option<Instant>,
}

#[derive(Debug)]
pub struct EventCollector {
    enabled: AtomicBool,
    /// Set when the owning client shuts down. A replacement client opens the
    /// same event file, so a closed collector never writes the buffer again
    closed: AtomicBool,
    buffer: EventBuffer,
    in_flight: AtomicBool,
    /// Set by a flush that found another running, so the running flush checks
    /// the buffer once more before it finishes
    rerun: AtomicBool,
    trigger: Mutex<DueTrigger>,
    backoff_until: Mutex<Option<Instant>>,
    paywall_entries: Mutex<HashMap<String, Instant>>,
    assignments: AssignmentLog,
}

impl EventCollector {
    /// A collector over `buffer`. Events loaded from a previous launch are due at
    /// once. A disabled collector empties the buffer it was given
    pub fn new(enabled: bool, buffer: EventBuffer) -> Self {
        if !enabled {
            buffer.clear();
        }
        let send_now = enabled && !buffer.is_empty();
        Self {
            enabled: AtomicBool::new(enabled),
            closed: AtomicBool::new(false),
            buffer,
            in_flight: AtomicBool::new(false),
            rerun: AtomicBool::new(false),
            trigger: Mutex::new(DueTrigger {
                send_now,
                oldest_enqueued: None,
            }),
            backoff_until: Mutex::new(None),
            paywall_entries: Mutex::new(HashMap::new()),
            assignments: AssignmentLog::in_memory(),
        }
    }

    /// Use `log` for placement flags and sent assignments. A disabled collector
    /// forgets the sent assignments `log` holds, because it emptied the buffer
    /// that held those events
    pub fn with_assignment_log(mut self, log: AssignmentLog) -> Self {
        if !self.is_enabled() {
            log.forget_logged();
        }
        self.assignments = log;
        self
    }

    pub fn assignments(&self) -> &AssignmentLog {
        &self.assignments
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled.load(Ordering::Acquire)
    }

    /// Stop every later write to the buffer and every later flush. Called when
    /// the owning client shuts down
    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
    }

    fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
    }

    /// Turn collection on or off. Off empties the buffer, so nothing waits for a
    /// consent the user has not given. A closed collector ignores this
    pub fn set_enabled(&self, enabled: bool) {
        if self.is_closed() {
            return;
        }
        self.enabled.store(enabled, Ordering::Release);
        if !enabled {
            let mut trigger = self.trigger.lock();
            self.buffer.clear();
            self.assignments.forget_logged();
            *trigger = DueTrigger::default();
            drop(trigger);
            *self.backoff_until.lock() = None;
        }
    }

    /// Queue an event. An event the server would refuse for its size is dropped
    pub fn track(&self, event: SdkEvent) {
        if !self.is_enabled() || self.is_closed() {
            return;
        }
        match serde_json::to_vec(&event) {
            Ok(bytes) if bytes.len() <= MAX_EVENT_BYTES => {}
            _ => {
                tracing::warn!(event_type = %event.event_type, "dropping an analytics event over the size limit");
                return;
            }
        }
        let terminal = event_type::TERMINAL_EVENTS.contains(&event.event_type.as_str());
        let mut trigger = self.trigger.lock();
        self.buffer.push(event);
        trigger.oldest_enqueued.get_or_insert_with(Instant::now);
        if terminal {
            trigger.send_now = true;
        }
    }

    pub fn pending(&self) -> usize {
        self.buffer.len()
    }

    /// Record that onboarding asked the host to show this paywall
    pub fn note_paywall_requested(&self, paywall_id: &str) {
        self.paywall_entries
            .lock()
            .insert(paywall_id.to_string(), Instant::now());
    }

    /// Whether onboarding asked for this paywall recently. The note is consumed
    pub fn take_paywall_entry(&self, paywall_id: &str) -> bool {
        match self.paywall_entries.lock().remove(paywall_id) {
            Some(at) => at.elapsed() <= PAYWALL_ENTRY_TTL,
            None => false,
        }
    }

    fn due(&self) -> bool {
        let trigger = self.trigger.lock();
        trigger.send_now
            || self.buffer.len() >= FLUSH_THRESHOLD
            || trigger
                .oldest_enqueued
                .is_some_and(|at| at.elapsed() >= FLUSH_AGE)
    }

    fn back_off(&self, wait: Duration) {
        *self.backoff_until.lock() = Some(Instant::now() + wait);
    }

    fn backing_off(&self) -> bool {
        let mut until = self.backoff_until.lock();
        match *until {
            Some(at) if Instant::now() < at => true,
            Some(_) => {
                *until = None;
                false
            }
            None => false,
        }
    }

    /// The oldest waiting events, up to `MAX_BATCH_SIZE` events and
    /// `MAX_BATCH_BYTES` serialized bytes. The first event always goes in
    fn next_batch(&self) -> Vec<SdkEvent> {
        let mut bytes = 0usize;
        let mut batch = Vec::new();
        for event in self.buffer.peek(MAX_BATCH_SIZE) {
            let size = serde_json::to_vec(&event).map_or(MAX_EVENT_BYTES, |b| b.len() + 1);
            if !batch.is_empty() && bytes + size > MAX_BATCH_BYTES {
                break;
            }
            bytes += size;
            batch.push(event);
        }
        batch
    }

    /// Send waiting events when a flush is due. A call that finds another flush
    /// running returns `AlreadyRunning` and asks the running flush to check the
    /// buffer once more before it finishes, so what that caller recorded is not
    /// left waiting for a later call
    pub async fn flush(&self, target: &FlushTarget) -> FlushOutcome {
        if let Some(outcome) = self.hold() {
            return outcome;
        }
        // Ask before trying to take the run. A running flush releases the run
        // before it reads the request, so either it sees this request or this
        // call takes the run itself
        self.rerun.store(true, Ordering::SeqCst);
        if self.in_flight.swap(true, Ordering::SeqCst) {
            return FlushOutcome::AlreadyRunning;
        }
        let mut accepted = 0;
        loop {
            // This pass serves every request made so far
            self.rerun.store(false, Ordering::SeqCst);
            let stopped = {
                let _guard = InFlight(&self.in_flight);
                self.send_pass(target, &mut accepted).await
            };
            if let Some(outcome) = stopped {
                return outcome;
            }
            // Another pass runs only for a caller that asked during this one, and
            // only while the buffer is due and no back-off holds, each pass under
            // its own request cap, so the loop cannot spin on its own
            if !self.rerun.load(Ordering::SeqCst) || self.hold().is_some() {
                return FlushOutcome::Sent { events: accepted };
            }
            if self.in_flight.swap(true, Ordering::SeqCst) {
                // A newer flush took the run and serves the request
                return FlushOutcome::Sent { events: accepted };
            }
        }
    }

    /// Why a flush would send nothing, checked in order: collection off,
    /// nothing waiting, a back-off holding, no trigger fired. `None` when a
    /// flush should send
    fn hold(&self) -> Option<FlushOutcome> {
        if !self.is_enabled() || self.is_closed() {
            Some(FlushOutcome::Disabled)
        } else if self.buffer.is_empty() {
            Some(FlushOutcome::Idle)
        } else if self.backing_off() {
            Some(FlushOutcome::BackingOff)
        } else if !self.due() {
            Some(FlushOutcome::NotDue)
        } else {
            None
        }
    }

    /// Send up to `MAX_BATCHES_PER_FLUSH` batches, adding accepted events to
    /// `accepted`. `Some` ends the flush with that outcome
    async fn send_pass(&self, target: &FlushTarget, accepted: &mut usize) -> Option<FlushOutcome> {
        for _ in 0..MAX_BATCHES_PER_FLUSH {
            let batch = self.next_batch();
            if batch.is_empty() {
                break;
            }
            let Some(response) = send_batch(target, &batch).await else {
                self.back_off(RETRY_BACKOFF);
                return Some(FlushOutcome::Retry);
            };
            match response.status {
                200..=299 => {
                    // The server's own verdict per event. A rejected event is
                    // dropped with the rest of the batch and never resent
                    *accepted += batch.len() - rejected_count(&response.body, batch.len());
                    self.remove(&batch);
                }
                // The server will never accept this batch. Dropping it keeps one
                // bad batch from blocking every event behind it
                400 | 413 | 422 => self.remove(&batch),
                401 | 403 => {
                    self.remove(&batch);
                    self.back_off(AUTH_BACKOFF);
                    return Some(FlushOutcome::Rejected);
                }
                429 => {
                    let wait = response
                        .retry_after
                        .unwrap_or(DEFAULT_RATE_LIMIT_BACKOFF)
                        .min(MAX_RETRY_AFTER);
                    self.back_off(wait);
                    return Some(FlushOutcome::Retry);
                }
                _ => {
                    self.back_off(RETRY_BACKOFF);
                    return Some(FlushOutcome::Retry);
                }
            }
        }
        let mut trigger = self.trigger.lock();
        if self.buffer.is_empty() {
            *trigger = DueTrigger::default();
        }
        None
    }

    fn remove(&self, batch: &[SdkEvent]) {
        if self.is_closed() {
            return;
        }
        let ids: HashSet<String> = batch.iter().map(|e| e.event_id.clone()).collect();
        self.buffer.remove(&ids);
    }
}

struct SendResult {
    status: u16,
    retry_after: Option<Duration>,
    body: Vec<u8>,
}

#[derive(Deserialize)]
struct EventsResponse {
    #[serde(default)]
    rejected: Vec<RejectedEvent>,
}

#[derive(Deserialize)]
struct RejectedEvent {
    index: usize,
    #[serde(default)]
    reason: String,
}

/// How many events of the batch the server rejected. A body that does not parse
/// counts as none rejected
fn rejected_count(body: &[u8], batch_len: usize) -> usize {
    let Ok(response) = serde_json::from_slice::<EventsResponse>(body) else {
        return 0;
    };
    let mut seen = HashSet::new();
    for rejected in &response.rejected {
        if rejected.index < batch_len && seen.insert(rejected.index) {
            tracing::warn!(index = rejected.index, reason = %rejected.reason, "the server rejected an analytics event");
        }
    }
    seen.len()
}

/// POST one batch. `None` means the request never completed
async fn send_batch(target: &FlushTarget, events: &[SdkEvent]) -> Option<SendResult> {
    let body = serde_json::to_vec(&EventBatch {
        schema_version: EVENT_SCHEMA_VERSION,
        events,
    })
    .ok()?;
    let request = HttpRequest {
        method: HttpMethod::Post,
        url: format!("{}/v1/collect", target.endpoint.trim_end_matches('/')),
        headers: vec![
            HttpHeader {
                name: "Authorization".to_string(),
                value: format!("Bearer {}", target.sdk_key),
            },
            HttpHeader {
                name: "Content-Type".to_string(),
                value: "application/json".to_string(),
            },
            HttpHeader {
                name: "User-Agent".to_string(),
                value: target.user_agent.clone(),
            },
        ],
        body: Some(body),
    };
    match target.transport.request(request).await {
        Ok(response) => {
            let retry_after = response
                .headers
                .iter()
                .find(|h| h.name.eq_ignore_ascii_case("retry-after"))
                .and_then(|h| h.value.trim().parse::<u64>().ok())
                .map(Duration::from_secs);
            Some(SendResult {
                status: response.status,
                retry_after,
                body: response.body,
            })
        }
        Err(error) => {
            tracing::warn!(%error, "event flush failed");
            None
        }
    }
}
