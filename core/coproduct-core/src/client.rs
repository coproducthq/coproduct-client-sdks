use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use parking_lot::Mutex;
use time::OffsetDateTime;

use crate::analytics::answers::{MAX_OPTION_IDS, choice_options, is_option_id};
use crate::analytics::assignment::AssignmentLog;
use crate::analytics::buffer::{EventBuffer, MAX_BUFFERED_EVENTS};
use crate::analytics::collector::{EventCollector, FlushOutcome, FlushTarget};
use crate::analytics::event::{
    PAYWALL_ACTIONS, PURCHASE_RESULTS, SdkEvent, bounded, bounded_purchase_id, event_type,
};
use crate::config::{CoproductConfig, validate_config};
use crate::context::{AttributeValue, EvaluationContext};
use crate::details::{FlagEvaluationDetails, Reason, build_details};
use crate::error::{EvaluationErrorCode, IdentityError, InitError};
use crate::evaluation_event::{
    EvaluationEvent, EvaluationEventDispatcher, EvaluationListener, EvaluationReason as EventReason,
};
use crate::events::{EventRegistry, HandlerHandle, LifecycleEvent, LifecycleHandler};
use crate::fanout::EvaluationPoint;
use crate::hooks::{
    EvaluationHook, EvaluationStage, FlagType, HookContext, HookHandle, HookRegistry,
};
use crate::identity::{cold_start_anonymous_id, generate_anonymous_id};
use crate::identity_state::{IdentityKind, IdentityState};
use crate::identity_writer::IdentityWriter;
use crate::observer::{
    CapturedDelivery, FlagValue, ObserverRegistry, ObserverSession, Subscription, TypedFlagObserver,
};
use crate::pipeline::{EvaluationReason, RequestedType, evaluate};
use crate::polling::{PollContext, SnapshotSwapHook, poll_now};
use crate::revision::TransitionCoordinator;
use crate::secure_store::{SecureStore, SecureStoreError};
pub use crate::snapshot::SnapshotView;
use crate::snapshot::{IndexedSnapshot, Snapshot, VariationValue};
use crate::state::{ProviderState, ProviderStateCell};
use crate::transport::Transport;

/// In-memory secure store that backs identity for snapshot-only test clients
/// which never exercise persistence
#[derive(Debug)]
struct NoopSecureStore;

#[async_trait::async_trait]
impl SecureStore for NoopSecureStore {
    async fn read(&self, _key: String) -> Result<Option<String>, SecureStoreError> {
        Ok(None)
    }
    async fn write(&self, _key: String, _value: String) -> Result<(), SecureStoreError> {
        Ok(())
    }
}

/// Transport that always fails for the snapshot-only test constructors. Those
/// clients are built around a fixed in-memory snapshot and never poll, so the
/// transport is never exercised
#[derive(Debug)]
struct NoopTransport;

#[async_trait::async_trait]
impl Transport for NoopTransport {
    async fn request(
        &self,
        _req: crate::transport::HttpRequest,
    ) -> Result<crate::transport::HttpResponse, crate::transport::TransportError> {
        Err(crate::transport::TransportError::NetworkUnreachable)
    }
}

const KEY_PREFIX: &str = "cpk_mob_";
const KEY_BODY_LEN: usize = 32;
const KEY_TOTAL_LEN: usize = KEY_PREFIX.len() + KEY_BODY_LEN;
/// The only value `InitError::InvalidKeyType` ever carries as its prefix. A
/// rejected key may be a secret pasted by mistake, so no part of it is echoed
/// into an error where it could reach logs
const REDACTED_KEY_PREFIX: &str = "(redacted)";
const DEFAULT_ENDPOINT: &str = "https://sdk.coproduct.app";
/// Where analytics events go when the host sets no endpoint. A host that sets
/// its own endpoint receives events there too
const DEFAULT_EVENTS_ENDPOINT: &str = "https://events.coproduct.app";
/// Consecutive poll failures before the provider moves from Retrying to Stale
const RETRY_BUDGET: u32 = 5;
/// How many flows' noted versions the client remembers. The oldest note goes
/// first when a new flow arrives at the limit
const MAX_NOTED_FLOW_VERSIONS: usize = 32;

/// Validate one SDK key body character against the platform's Crockford base32
/// alphabet. The platform's edge worker validates the body against
/// `[0-9a-z&&[^ilou]]{32}`. Crockford base32 excludes `i`, `l`, `o`, `u` to
/// avoid visual ambiguity with `1` and `0` and to leave digit room. The
/// platform uses the lowercase form on the wire, so uppercase input is rejected
/// rather than normalized to surface copy-paste mangling at the source
fn is_crockford_lower(c: char) -> bool {
    if c.is_ascii_digit() {
        return true;
    }
    if !c.is_ascii_lowercase() {
        return false;
    }
    !matches!(c, 'i' | 'l' | 'o' | 'u')
}

pub struct CoproductClient {
    observers: Arc<ObserverRegistry>,
    /// Serializes every accepted transition with observer registration, so a
    /// commit, its revision, and its captured evaluation points are one step
    coordinator: Arc<TransitionCoordinator>,
    events: Arc<EventRegistry>,
    snapshot: Arc<Mutex<Option<Arc<IndexedSnapshot>>>>,
    hooks: Arc<HookRegistry>,
    /// Single host-registered sink for per-evaluation analytics events
    evaluation_events: Arc<EvaluationEventDispatcher>,
    /// Server-derived SDK context layer merged into every evaluation context
    sdk_context: Arc<Mutex<HashMap<String, AttributeValue>>>,
    /// Held identity, including the targeting key and developer attribute layer
    identity: Mutex<IdentityState>,
    /// Single-writer persistence queue for the auto-anonymous identifier
    identity_writer: Arc<IdentityWriter>,
    /// Credentials and polling inputs shared with each `poll_now` invocation
    sdk_key: String,
    endpoint: String,
    /// Base URL analytics batches are posted to
    events_endpoint: String,
    user_agent: String,
    cache_dir: String,
    transport: Arc<dyn Transport>,
    state: Arc<ProviderStateCell>,
    in_flight: Arc<Mutex<bool>>,
    consecutive_failures: Arc<Mutex<u32>>,
    retry_budget: u32,
    /// Records analytics events and sends them in batches
    analytics: Arc<EventCollector>,
    /// Flow versions the host read from each flow's own document, most
    /// recently noted last, for flows the held snapshot does not carry
    noted_flow_versions: Mutex<Vec<(String, i64)>>,
    /// Latched once `shutdown` runs so getters and the host poll loop can
    /// observe the terminal state. Repeated `shutdown` calls are no-ops. Shared
    /// into `PollContext` so an in-flight poll can re-check it after the network
    /// returns and refuse to write a torn-down client's snapshot to disk
    shutdown: Arc<AtomicBool>,
}

impl std::fmt::Debug for CoproductClient {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        // The SDK key is a secret and is deliberately omitted
        f.debug_struct("CoproductClient")
            .field("state", &self.state.get())
            .field("endpoint", &self.endpoint)
            .finish_non_exhaustive()
    }
}

impl CoproductClient {
    /// Internal initialize entry point invoked by each platform binding's public
    /// `initialize` wrapper. The binding owns the `user_agent` string because the
    /// platform identifier (`coproduct-ios`, `coproduct-android`, and so on) and
    /// the wrapper version live in the binding layer, not the core.
    ///
    /// No network poll is awaited. `initialize` resolves once the client is
    /// constructed from cache, so launch is never blocked by a slow or
    /// unreachable network. The host drives the first poll immediately after
    /// initialize and bounds how long it waits for readiness with its own
    /// `startup_timeout`, which the core validates but does not otherwise use
    pub async fn initialize(
        sdk_key: String,
        user_agent: String,
        config: CoproductConfig,
        cache_dir: String,
        transport: Arc<dyn Transport>,
        secure_store: Arc<dyn SecureStore>,
    ) -> Result<Arc<CoproductClient>, InitError> {
        if sdk_key.is_empty() {
            return Err(InitError::MissingSdkKey);
        }
        if !sdk_key.starts_with(KEY_PREFIX) {
            return Err(InitError::InvalidKeyType {
                prefix: REDACTED_KEY_PREFIX.to_string(),
            });
        }
        // Beyond the prefix, the platform validates a Crockford base32 lowercase
        // body of exactly 32 chars (40 total). Catching typos and length errors
        // at init time fails fast with a clear error rather than after a network
        // round trip and a 401. Length is counted in characters, so a multibyte
        // character counts once and reaches the character check below
        let key_chars = sdk_key.chars().count();
        if key_chars != KEY_TOTAL_LEN {
            return Err(InitError::MalformedSdkKey {
                reason: format!("expected {KEY_TOTAL_LEN} characters total, got {key_chars}"),
            });
        }
        // Report only the position. The character itself is part of the key and
        // may be a control character that would forge or corrupt a log line.
        // Slicing at the prefix length cannot split a character, because the key
        // starts with the ASCII prefix
        if let Some((index, _)) = sdk_key[KEY_PREFIX.len()..]
            .chars()
            .enumerate()
            .find(|(_, c)| !is_crockford_lower(*c))
        {
            return Err(InitError::MalformedSdkKey {
                reason: format!(
                    "invalid character at position {}, expected lowercase Crockford base32",
                    KEY_PREFIX.len() + index
                ),
            });
        }

        validate_config(&config)?;

        // Cold-start identity sequence. Yields the resolved anonymous id used to
        // seed identity state plus the persistence writer that serializes
        // attribute updates back to SecureStore. `cold_start_anonymous_id` is
        // infallible: SecureStore unavailability folds into the session-only
        // branch at the identity layer, so transient SecureStore failures at
        // initialize never become an `InitError`
        let cold = cold_start_anonymous_id(secure_store.clone(), config.anonymous_id.clone()).await;
        let identity = Mutex::new(IdentityState::new_anonymous(cold.anonymous_id));
        let identity_writer = Arc::new(IdentityWriter::new(secure_store.clone()));

        // Pre-warm in-memory state from disk if present. The cache holds raw
        // bytes from a prior 200 swap. Run them through the same version fence
        // the 200 handler uses before attempting the v1 parse: a future schema
        // bump that adds a required field would fail the v1 parse with a
        // confusing missing-field error if these ran in the other order. On any
        // mismatch or parse failure the cache is ignored and the next successful
        // poll fills the slot. The sdkContext sibling is parsed the same way and
        // a malformed block surfaces as an empty map.
        //
        // A cache read failure is treated as a cache miss, not an `InitError`:
        // transient I/O failures at initialize fold into no-prior-snapshot, the
        // provider starts NotReady, and the first poll fills the slot. The error
        // is logged so a real disk-permission issue stays visible without
        // failing init
        let cached_bytes = match crate::cache::read_snapshot(&cache_dir, &sdk_key) {
            Ok(opt) => opt,
            Err(error) => {
                tracing::warn!(%error, "snapshot cache read failed, proceeding as cache miss");
                None
            }
        };
        let (initial_snapshot, initial_sdk_context): (
            Option<Arc<IndexedSnapshot>>,
            HashMap<String, AttributeValue>,
        ) = match cached_bytes {
            Some(bytes) => std::str::from_utf8(&bytes)
                .ok()
                .and_then(|raw| {
                    // Version fence first. Any error, including an unsupported
                    // schema version, drops the cache. The fence returns the
                    // snapshot body's `RawValue`, but the envelope is re-parsed
                    // to recover `sdkContext`
                    let body = crate::snapshot::check_envelope_schema_version(raw).ok()?;
                    let envelope =
                        serde_json::from_str::<crate::snapshot::SnapshotEnvelope>(raw).ok()?;
                    let wire = serde_json::from_str::<Snapshot>(body.get()).ok()?;
                    let snap = Arc::new(IndexedSnapshot::from(wire));
                    let sdk_ctx = envelope
                        .sdk_context
                        .and_then(|raw| {
                            serde_json::from_str::<crate::snapshot::SdkContext>(raw.get()).ok()
                        })
                        .map(crate::context::sdk_context_to_attribute_map)
                        .unwrap_or_default();
                    Some((Some(snap), sdk_ctx))
                })
                .unwrap_or((None, HashMap::new())),
            None => (None, HashMap::new()),
        };

        let snapshot_cell = Arc::new(Mutex::new(initial_snapshot.clone()));
        let sdk_context_cell = Arc::new(Mutex::new(initial_sdk_context));
        let initial_state = if initial_snapshot.is_some() {
            ProviderState::Ready
        } else {
            ProviderState::NotReady
        };

        let endpoint = config
            .endpoint
            .clone()
            .unwrap_or_else(|| DEFAULT_ENDPOINT.to_string());
        let events_endpoint = config
            .endpoint
            .clone()
            .unwrap_or_else(|| DEFAULT_EVENTS_ENDPOINT.to_string());
        let state = Arc::new(ProviderStateCell::new(initial_state));
        let in_flight = Arc::new(Mutex::new(false));
        let failures = Arc::new(Mutex::new(0));
        let retry_budget = RETRY_BUDGET;

        // Return the client without a first network poll. The host drives all
        // polling, including the first poll which it triggers immediately after
        // initialize, so a slow or unreachable network cannot block launch. The
        // provider starts Ready when a cached snapshot pre-warmed the slot and
        // NotReady otherwise, and reads serve the cache or developer defaults
        // until the first successful poll lands and transitions the state
        let analytics_dir = (!cache_dir.is_empty()).then(|| {
            std::path::PathBuf::from(&cache_dir)
                .join("coproduct")
                .join(crate::cache::key_scope(&sdk_key))
        });
        let analytics_buffer = match &analytics_dir {
            Some(dir) => EventBuffer::open(dir.join("events.ndjson"), MAX_BUFFERED_EVENTS),
            None => EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
        };
        let assignment_log = match &analytics_dir {
            Some(dir) => AssignmentLog::open(dir.join("assignments.json")),
            None => AssignmentLog::in_memory(),
        };
        let analytics = Arc::new(
            EventCollector::new(config.analytics_enabled, analytics_buffer)
                .with_assignment_log(assignment_log),
        );
        Ok(Arc::new(CoproductClient {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: snapshot_cell,
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: sdk_context_cell,
            identity,
            identity_writer,
            sdk_key,
            endpoint,
            events_endpoint,
            user_agent,
            cache_dir,
            transport,
            state,
            in_flight,
            consecutive_failures: failures,
            retry_budget,
            analytics,
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        }))
    }

    /// Current provider lifecycle state. After `shutdown` this returns the last
    /// state the cell held rather than a distinct terminal value, so a host
    /// gating on teardown checks `is_shutdown` rather than this
    pub fn state(&self) -> ProviderState {
        self.state.get()
    }

    /// Flat read-only view of the held snapshot for host wrappers. Returns a
    /// zero/empty view when no snapshot is loaded so the host can render a
    /// not-ready state without a separate optionality check. This is a pure sync
    /// read that takes and releases the snapshot lock without crossing an await
    pub fn snapshot_view(&self) -> SnapshotView {
        let snap = self.snapshot.lock().clone();
        match snap {
            Some(snap) => SnapshotView {
                version: snap.version,
                flag_count: snap.flags.len() as u32,
                environment: snap.environment.slug.clone(),
            },
            None => SnapshotView::default(),
        }
    }

    /// The interval the host timer waits before its next normal poll. The host
    /// owns the configured interval and passes it in, and the core shortens it
    /// to `NON_PRODUCTION_POLL_INTERVAL` while the held snapshot belongs to a
    /// development or staging environment. Hosts read it after every poll, so
    /// the cadence follows the environment the latest snapshot names
    pub fn effective_poll_interval(&self, configured: std::time::Duration) -> std::time::Duration {
        let snap = self.snapshot.lock().clone();
        match snap {
            Some(snap) => {
                crate::polling::poll_interval_for_environment(configured, &snap.environment.slug)
            }
            None => configured,
        }
    }

    /// Host-driven poll trigger. The platform loop calls this on its timer and
    /// on foreground events. Returns when the poll completes or is deduped
    pub async fn poll_now(self: &Arc<Self>) -> crate::polling::PollOutcome {
        if self.is_shutdown() {
            return crate::polling::PollOutcome::DedupedSkipped;
        }
        let ctx = PollContext {
            sdk_key: self.sdk_key.clone(),
            endpoint: self.endpoint.clone(),
            user_agent: self.user_agent.clone(),
            cache_dir: self.cache_dir.clone(),
            transport: self.transport.clone(),
            state: self.state.clone(),
            in_flight: self.in_flight.clone(),
            snapshot: self.snapshot.clone(),
            sdk_context: self.sdk_context.clone(),
            consecutive_failures: self.consecutive_failures.clone(),
            retry_budget: self.retry_budget,
            shutdown: self.shutdown.clone(),
            on_snapshot_swapped: Some(self.clone() as Arc<dyn SnapshotSwapHook + Send + Sync>),
            // The polling layer fires lifecycle events at the transition itself,
            // keyed on the state cell, so exactly one event fires per real change
            // regardless of how many callers poll concurrently
            events: Some(self.events.clone()),
        };
        poll_now(ctx).await
    }

    pub fn observe_key(
        self: &Arc<Self>,
        key: String,
        observer: Arc<dyn TypedFlagObserver>,
    ) -> ObserverSession {
        self.observe_keys(vec![key], observer)
    }

    /// Register an observation and return its subscription together with the seed
    /// evaluated for every requested key. The shutdown check runs inside the
    /// coordinator gate, so a registration is ordered either before shutdown (a
    /// live subscription) or after it (a cancelled subscription seeding
    /// unavailable for every key, which the host resolves to its own defaults)
    pub fn observe_keys(
        self: &Arc<Self>,
        keys: Vec<String>,
        observer: Arc<dyn TypedFlagObserver>,
    ) -> ObserverSession {
        let registry = self.observers.clone();
        self.coordinator.register(|revision| {
            if self.is_shutdown() {
                return ObserverSession {
                    seed: keys.iter().map(|key| (key.clone(), None)).collect(),
                    subscription: Arc::new(Subscription::cancelled_stub(keys)),
                };
            }
            let seed = crate::fanout::project_state(&self.evaluation_point(), &keys);
            let subscription = registry.register(keys, observer, revision);
            ObserverSession { subscription, seed }
        })
    }

    /// Evaluate the current value of each key against the loaded snapshot and
    /// context, the same way the typed getters and the observer fanout do (all
    /// three go through `context_with_sdk_layer`). Hosts use this to seed a
    /// multi-key observation so it is populated at subscription rather than only
    /// after a key next changes. Keys with no flag in the snapshot are omitted,
    /// with no snapshot the result is empty, and once shut down it is empty
    pub fn current_flag_values(&self, keys: Vec<String>) -> HashMap<String, FlagValue> {
        if self.is_shutdown() {
            return HashMap::new();
        }
        let Some(snapshot) = self.current_snapshot() else {
            return HashMap::new();
        };
        let ctx = self.build_evaluation_context();
        let mut values = HashMap::with_capacity(keys.len());
        for key in keys {
            if let Some(value) = crate::eval::evaluate_for_observer(snapshot.as_ref(), &key, &ctx) {
                values.insert(key, value);
            }
        }
        values
    }

    #[doc(hidden)]
    pub fn observer_count_for_test(&self, key: &str) -> usize {
        self.observers.count_for(key)
    }

    /// Register a lifecycle handler for one event type. The returned handle
    /// unregisters the handler when cancelled or dropped.
    ///
    /// Keep handlers fast. `EventRegistry::fire` awaits handlers serially, and the
    /// identity mutators await their lifecycle events inline, so a slow handler
    /// stalls every later identity operation. A handler that needs to do heavy or
    /// blocking work should hand it off rather than block in `on_event`
    pub fn add_handler(
        self: &Arc<Self>,
        event: LifecycleEvent,
        handler: Arc<dyn LifecycleHandler>,
    ) -> Arc<HandlerHandle> {
        if self.is_shutdown() {
            return Arc::new(HandlerHandle::cancelled_stub());
        }
        self.events.register(event, handler)
    }

    /// Register an evaluation hook fired synchronously around every typed-getter
    /// call. The returned handle unregisters the hook when cancelled or dropped
    pub fn add_evaluation_hook(&self, hook: Arc<dyn EvaluationHook>) -> Arc<HookHandle> {
        if self.is_shutdown() {
            return Arc::new(HookHandle::cancelled_stub());
        }
        self.hooks.register(hook)
    }

    /// Install the host-supplied evaluation listener. Every typed-getter emits an
    /// evaluation event to this listener after the value resolves
    pub fn set_evaluation_listener(&self, listener: Arc<dyn EvaluationListener>) {
        if self.is_shutdown() {
            return;
        }
        self.evaluation_events.set(listener);
    }

    #[doc(hidden)]
    pub async fn set_evaluation_listener_for_test(&self, listener: Arc<dyn EvaluationListener>) {
        self.evaluation_events.set(listener);
    }

    #[doc(hidden)]
    pub async fn fire_event_for_test(self: &Arc<Self>, event: LifecycleEvent) {
        self.events.fire(event).await
    }

    /// Apply a provider-state move and fire the matching lifecycle event on a
    /// real change. `transition()` returns `None` for an idempotent move or once
    /// the provider has reached the terminal `Fatal` state, so an event fires
    /// only when the state actually changes and a fatal provider never leaves
    /// `Fatal`
    pub(crate) async fn set_state(self: &Arc<Self>, next: ProviderState) {
        crate::events::transition_and_fire(&self.state, &self.events, next).await;
    }

    #[doc(hidden)]
    pub async fn transition_state_for_test(self: &Arc<Self>, next: ProviderState) {
        self.set_state(next).await;
    }

    #[doc(hidden)]
    pub async fn test_instance() -> Arc<Self> {
        Self::empty_for_test()
    }

    /// Terminate the client. Latches the shutdown flag and drains the observer,
    /// lifecycle, hook, and evaluation-event registries so dropped handles no
    /// longer reference the client. The on-disk cache is left as the last
    /// successful poll wrote it. Repeated calls are no-ops
    pub async fn shutdown(self: &Arc<Self>) {
        // Latch and take every entry inside the coordinator gate. A registration
        // is therefore ordered either entirely before shutdown or entirely after
        // it, never half-inserted into a registry that is being torn down, and
        // taking the entry is what claims the right to end it, so a concurrent
        // cancel either took it first or finds it gone and leaves it to this
        let committed = self.coordinator.commit(|| {
            if self.shutdown.swap(true, Ordering::AcqRel) {
                // A repeated shutdown is a no-op and allocates no revision
                return None;
            }
            // A replacement client opens the same event file, so this client
            // stops writing it
            self.analytics.close();
            Some(self.observers.take_all())
        });
        let Some((_revision, ended)) = committed else {
            return;
        };
        // End each subscription only after the coordinator gate and the registry
        // lock are released, so quiescing a lane, completing a host stream, or
        // releasing a drain loop never happens under a core lock. Dropping the
        // entries here is the last reference for an adapter the host has already
        // released
        for entry in ended {
            entry.end();
        }
        // Drain the remaining registries so dropped handler and hook handles no
        // longer reference the client
        self.events.drain();
        self.hooks.drain();
        self.evaluation_events.clear();
    }

    /// Whether `shutdown` has run
    pub fn is_shutdown(&self) -> bool {
        self.shutdown.load(Ordering::Acquire)
    }

    #[doc(hidden)]
    pub fn is_shutdown_for_test(&self) -> bool {
        self.is_shutdown()
    }

    #[doc(hidden)]
    pub fn coordinator_gate_is_held_for_test(&self) -> bool {
        self.coordinator.gate_is_held()
    }
}

impl CoproductClient {
    /// Construct a client by running the cold-start sequence against the supplied
    /// store without any transport calls
    pub async fn for_test_with_store(store: Arc<dyn SecureStore>) -> Arc<CoproductClient> {
        let cold = cold_start_anonymous_id(store.clone(), None).await;
        Arc::new(CoproductClient {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: Arc::new(Mutex::new(None)),
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: Arc::new(Mutex::new(HashMap::new())),
            identity: Mutex::new(IdentityState::new_anonymous(cold.anonymous_id)),
            identity_writer: Arc::new(IdentityWriter::new(store)),
            sdk_key: String::new(),
            endpoint: DEFAULT_ENDPOINT.to_string(),
            events_endpoint: DEFAULT_EVENTS_ENDPOINT.to_string(),
            user_agent: String::new(),
            cache_dir: String::new(),
            transport: Arc::new(NoopTransport),
            state: Arc::new(ProviderStateCell::new(ProviderState::NotReady)),
            in_flight: Arc::new(Mutex::new(false)),
            consecutive_failures: Arc::new(Mutex::new(0)),
            retry_budget: RETRY_BUDGET,
            analytics: Arc::new(EventCollector::new(
                false,
                EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
            )),
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    pub async fn identify(
        self: &Arc<Self>,
        user_id: String,
        attributes: HashMap<String, AttributeValue>,
        link_anonymous: bool,
    ) -> Result<(), IdentityError> {
        // The identifier is deliberately not persisted: the stored anonymous-id
        // slot is reserved for the auto-anonymous identity and persists across
        // cold starts, so writing a caller-supplied id there would surface it as a
        // prior anonymous id on the next start. Identified state is rebuilt by
        // the application calling identify again after a restart
        //
        // The shutdown check, the mutation, and the prior and next captures are
        // one linearized step, so a mutation cannot land after teardown and the
        // Reconciling callback below cannot run between the identity change and
        // the capture of the state it produced. A rejected mutation returns before
        // any lifecycle event fires
        let Some((revision, result, prev, next)) = self.commit_identity(|| {
            let mut guard = self.identity.lock();
            guard.identify(user_id, attributes, link_anonymous)
        }) else {
            // Shut down: the post-shutdown contract is a silent success
            return Ok(());
        };
        result?;
        let identified = self.stamped(event_type::IDENTIFY);
        if identified.user_id.is_some() {
            self.analytics.track(identified);
        }
        // Reconciling is a lifecycle event, not a provider state. The state cell is
        // deliberately left alone here and in the other identity mutators: a
        // return-to-Ready afterward would clobber a Retrying / Stale a concurrent
        // poll set and would fire a spurious Ready, so state() never surfaces the
        // reconcile window
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        self.events.fire(LifecycleEvent::ContextChanged).await;
        Ok(())
    }

    pub async fn sign_out(self: &Arc<Self>) {
        let Some((revision, anonymous_id, prev, next)) = self.commit_identity(|| {
            let mut guard = self.identity.lock();
            guard.sign_out();
            guard.original_anonymous_id().to_string()
        }) else {
            return;
        };
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        // Re-assert the anonymous id in the persisted slot. This is the only
        // normal write after cold start, so the supersession queue mainly absorbs
        // concurrent sign-outs
        self.identity_writer.enqueue(anonymous_id).await;
        self.events.fire(LifecycleEvent::ContextChanged).await;
    }

    pub async fn set_context(
        self: &Arc<Self>,
        targeting_key: String,
        attributes: HashMap<String, AttributeValue>,
    ) -> Result<(), IdentityError> {
        // The targeting key here is caller-supplied and must not be written to
        // the anonymous-id slot. A rejected mutation returns before any lifecycle
        // event fires
        let Some((revision, result, prev, next)) = self.commit_identity(|| {
            let mut guard = self.identity.lock();
            guard.set_context(targeting_key, attributes)
        }) else {
            return Ok(());
        };
        result?;
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        self.events.fire(LifecycleEvent::ContextChanged).await;
        Ok(())
    }

    pub async fn update_attributes(self: &Arc<Self>, attributes: HashMap<String, AttributeValue>) {
        let Some((revision, (), prev, next)) =
            self.commit_identity(|| self.identity.lock().update_attributes(attributes))
        else {
            return;
        };
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        self.events.fire(LifecycleEvent::ContextChanged).await;
    }

    pub async fn remove_attributes(self: &Arc<Self>, names: &[String]) {
        let Some((revision, (), prev, next)) =
            self.commit_identity(|| self.identity.lock().remove_attributes(names))
        else {
            return;
        };
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        self.events.fire(LifecycleEvent::ContextChanged).await;
    }

    /// Upsert SDK-owned auto-populated attributes. This is the internal surface
    /// platform wrappers use to publish device and session facts, not a
    /// developer API. The identity state filters the entries to the SDK-owned
    /// names and normalizes them, and a change re-evaluates and re-emits through
    /// the observer fanout so a live fact like network_type corrects observed
    /// values, not just getter reads.
    ///
    /// A no-op upsert (nothing accepted, or every accepted value already held)
    /// fires no lifecycle events and no fanout. Machine-initiated updates
    /// repeat, so silence on no-op keeps app lifecycle handlers truthful. The
    /// developer identity mutators keep their unconditional event contract
    /// because their calls are explicit
    pub async fn set_auto_populated_attributes(
        self: &Arc<Self>,
        attributes: HashMap<String, AttributeValue>,
    ) {
        let Some((revision, changed, prev, next)) = self.commit_identity(|| {
            self.identity
                .lock()
                .set_auto_populated_attributes(attributes)
        }) else {
            return;
        };
        if !changed {
            return;
        }
        self.events.fire(LifecycleEvent::Reconciling).await;
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next);
        self.events.fire(LifecycleEvent::ContextChanged).await;
    }

    pub fn previous_anonymous_id(&self) -> Option<String> {
        self.identity.lock().previous_anonymous_id()
    }

    #[doc(hidden)]
    pub fn targeting_key_for_test(&self) -> String {
        self.identity.lock().targeting_key().to_string()
    }

    #[doc(hidden)]
    pub fn get_attribute_for_test(&self, name: &str) -> Option<AttributeValue> {
        self.identity.lock().context().get_attribute(name)
    }

    #[doc(hidden)]
    pub async fn wait_identity_idle_for_test(&self) {
        self.identity_writer.wait_idle().await;
    }
}

/// Internal pipeline output carrying the pipeline's `EvaluationReason`. Used for
/// white-box pipeline testing. The host-facing typed-detail surface is
/// `details::FlagEvaluationDetails<T>`, returned by the `*_details` getters
#[derive(Debug, Clone)]
pub struct EvaluationOutcome<T> {
    pub value: T,
    pub variant: Option<String>,
    pub reason: EvaluationReason,
    pub error_code: Option<String>,
    pub error_message: Option<String>,
    pub flag_key: String,
}

impl CoproductClient {
    /// Construct a client around a populated snapshot without going through
    /// initialize. Used by unit tests that exercise the pipeline end to end
    pub fn for_testing(snapshot: IndexedSnapshot) -> Arc<Self> {
        Arc::new(CoproductClient {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: Arc::new(Mutex::new(Some(Arc::new(snapshot)))),
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: Arc::new(Mutex::new(HashMap::new())),
            identity: Mutex::new(IdentityState::new_anonymous(generate_anonymous_id())),
            identity_writer: Arc::new(IdentityWriter::new(Arc::new(NoopSecureStore))),
            sdk_key: String::new(),
            endpoint: DEFAULT_ENDPOINT.to_string(),
            events_endpoint: DEFAULT_EVENTS_ENDPOINT.to_string(),
            user_agent: String::new(),
            cache_dir: String::new(),
            transport: Arc::new(NoopTransport),
            state: Arc::new(ProviderStateCell::new(ProviderState::Ready)),
            in_flight: Arc::new(Mutex::new(false)),
            consecutive_failures: Arc::new(Mutex::new(0)),
            retry_budget: RETRY_BUDGET,
            analytics: Arc::new(EventCollector::new(
                false,
                EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
            )),
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    /// Internal pipeline-testing entry point returning the bool outcome with the
    /// pipeline's `EvaluationReason`. Not exported over the FFI boundary
    pub fn evaluate_bool_outcome(
        &self,
        flag_key: &str,
        default_value: bool,
        ctx: &EvaluationContext,
    ) -> EvaluationOutcome<bool> {
        let snapshot_guard = self.snapshot.lock();
        let snapshot_ref = snapshot_guard.as_ref().map(|s| s.as_ref());
        let pipeline_outcome = evaluate(snapshot_ref, flag_key, RequestedType::Bool, ctx);

        let value = pipeline_outcome
            .variation_key
            .as_ref()
            .and_then(|v| {
                snapshot_guard
                    .as_ref()?
                    .flags
                    .get(flag_key)?
                    .variations
                    .iter()
                    .find(|var| &var.key == v)
                    .and_then(|var| match &var.value {
                        VariationValue::Bool(b) => Some(*b),
                        _ => None,
                    })
            })
            .unwrap_or(default_value);

        EvaluationOutcome {
            value,
            variant: pipeline_outcome.variation_key,
            reason: pipeline_outcome.reason,
            error_code: pipeline_outcome.error_code.map(|c| c.as_wire().to_string()),
            error_message: pipeline_outcome.error_message,
            flag_key: flag_key.to_string(),
        }
    }
}

impl CoproductClient {
    /// Returns the BOOL flag value. Falls back to `default` only when no variation
    /// resolves: not-ready, not-found, or a stored value whose type does not match
    /// the getter. A circuit break is not one of those paths: it serves the flag's
    /// off value while the detail getters report reason ERROR and code
    /// RULE_CIRCUIT_BREAK
    pub fn get_bool(&self, key: String, default: bool) -> bool {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Bool, FlagValue::Bool(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_bool(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Bool(value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Bool,
            FlagValue::Bool(value),
            FlagValue::Bool(default),
            meta,
        );
        value
    }

    /// Evaluate `key` for the requested type and project the served variation to a
    /// concrete value. Returns the value with the analytics/hook metadata. Falls
    /// back to `default` only when no variation projects to the requested type, such
    /// as a not-ready provider, a missing flag, or a stored value whose type does not
    /// match the getter. A circuit break instead serves the off variation when it
    /// projects, so it is not a fall-through-to-default path. Either way the metadata
    /// mirrors the detail getters, reporting an error rather than a targeting match,
    /// so the emitted event never claims a match that delivered a default
    fn resolve_typed<T, F>(
        &self,
        key: &str,
        requested: RequestedType,
        default: T,
        project: F,
    ) -> (T, EvalMeta)
    where
        F: FnOnce(&VariationValue) -> Option<T>,
    {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, requested, &ctx);
        // Project the resolved variation's stored value. `None` means either the
        // outcome named no variation (an error outcome) or the stored value type
        // did not match the getter (tolerant ingestion keeps such a flag)
        let projected = outcome.variation_key.as_ref().and_then(|v| {
            let snap = snapshot.as_ref()?;
            let var = snap
                .flags
                .get(key)?
                .variations
                .iter()
                .find(|var| &var.key == v)?;
            project(&var.value)
        });
        let meta = meta_for(&outcome, projected.is_some());
        (projected.unwrap_or(default), meta)
    }

    fn resolve_bool(&self, key: &str, default: bool) -> (bool, EvalMeta) {
        self.resolve_typed(key, RequestedType::Bool, default, |value| match value {
            VariationValue::Bool(b) => Some(*b),
            _ => None,
        })
    }

    /// Test-only constructor that seeds the client with a wire-format snapshot,
    /// converted to the in-memory indexed shape the held field stores
    #[doc(hidden)]
    pub fn with_snapshot_for_test(snapshot: Snapshot) -> Arc<Self> {
        let indexed = IndexedSnapshot::from(snapshot);
        Arc::new(Self {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: Arc::new(Mutex::new(Some(Arc::new(indexed)))),
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: Arc::new(Mutex::new(HashMap::new())),
            identity: Mutex::new(IdentityState::new_anonymous(generate_anonymous_id())),
            identity_writer: Arc::new(IdentityWriter::new(Arc::new(NoopSecureStore))),
            sdk_key: String::new(),
            endpoint: DEFAULT_ENDPOINT.to_string(),
            events_endpoint: DEFAULT_EVENTS_ENDPOINT.to_string(),
            user_agent: String::new(),
            cache_dir: String::new(),
            transport: Arc::new(NoopTransport),
            state: Arc::new(ProviderStateCell::new(ProviderState::Ready)),
            in_flight: Arc::new(Mutex::new(false)),
            consecutive_failures: Arc::new(Mutex::new(0)),
            retry_budget: RETRY_BUDGET,
            analytics: Arc::new(EventCollector::new(
                false,
                EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
            )),
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    /// Test-only constructor with no snapshot loaded
    #[doc(hidden)]
    pub fn empty_for_test() -> Arc<Self> {
        Arc::new(Self {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: Arc::new(Mutex::new(None)),
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: Arc::new(Mutex::new(HashMap::new())),
            identity: Mutex::new(IdentityState::new_anonymous(generate_anonymous_id())),
            identity_writer: Arc::new(IdentityWriter::new(Arc::new(NoopSecureStore))),
            sdk_key: String::new(),
            endpoint: DEFAULT_ENDPOINT.to_string(),
            events_endpoint: DEFAULT_EVENTS_ENDPOINT.to_string(),
            user_agent: String::new(),
            cache_dir: String::new(),
            transport: Arc::new(NoopTransport),
            state: Arc::new(ProviderStateCell::new(ProviderState::NotReady)),
            in_flight: Arc::new(Mutex::new(false)),
            consecutive_failures: Arc::new(Mutex::new(0)),
            retry_budget: RETRY_BUDGET,
            analytics: Arc::new(EventCollector::new(
                false,
                EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
            )),
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    fn current_snapshot(&self) -> Option<Arc<IndexedSnapshot>> {
        self.snapshot.lock().clone()
    }

    /// Capture what a getter would evaluate against right now. Each lock is taken
    /// and released separately: the snapshot lock is never held while the identity
    /// and SDK-context locks are taken. Called under the coordinator gate, so the
    /// prior and next captures of one transition cannot straddle another commit
    fn evaluation_point(&self) -> EvaluationPoint {
        let snapshot = self.snapshot.lock().clone();
        let context = self.build_evaluation_context();
        EvaluationPoint { snapshot, context }
    }

    /// Commit a snapshot-layer transition: check the shutdown latch, swap the
    /// held snapshot and the edge-derived SDK context, capture the prior and next
    /// evaluation points, and allocate the revision, all inside one coordinator
    /// critical section. The fanout runs after the gate is released, against the
    /// captured points. `None` means the transition was rejected because the
    /// client had already shut down, and the caller must then perform no further
    /// side effect of its own. `Some` carries whether the swap moved between two
    /// held snapshots of different versions, which the caller turns into a
    /// lifecycle event in the order it wants relative to its own provider-state
    /// move.
    ///
    /// The shutdown check is inside the gate, not before it, because shutdown
    /// latches under the same gate. Checked outside, a mutation could read
    /// "not shut down", be descheduled, and land its mutation and fanout after
    /// teardown had already ended every subscription
    fn commit_snapshot(
        &self,
        next: Option<Arc<IndexedSnapshot>>,
        next_sdk_context: HashMap<String, AttributeValue>,
    ) -> Option<SnapshotCommit> {
        let committed = self.coordinator.commit(|| {
            if self.is_shutdown() {
                return None;
            }
            let prev = self.evaluation_point();
            *self.snapshot.lock() = next.clone();
            *self.sdk_context.lock() = next_sdk_context;
            let next_point = self.evaluation_point();
            Some((prev, next_point))
        });
        let Some((revision, (prev, next_point))) = committed else {
            return None;
        };
        crate::fanout::fire_transition(&self.observers, revision, &prev, &next_point);
        // A configuration change is a move between two held snapshots of
        // different versions. Comparing for inequality rather than a strict
        // increase keeps this consistent with the fanout: a server-side rollback
        // still changes the served values. A first load signals Ready, and a
        // clear signals Fatal, so neither reports a configuration change
        let prev_version = prev.snapshot.as_ref().map(|snapshot| snapshot.version);
        let next_version = next_point
            .snapshot
            .as_ref()
            .map(|snapshot| snapshot.version);
        Some(SnapshotCommit {
            configuration_changed: matches!(
                (prev_version, next_version),
                (Some(prev), Some(next)) if prev != next
            ),
        })
    }

    /// Commit an identity-layer transition. The shutdown check and `mutate` both
    /// run between the prior and next capture inside the coordinator gate, so no
    /// lifecycle callback can run between the mutation and the capture of the
    /// state it produced, and a mutation racing teardown is rejected rather than
    /// half-applied. `None` means the transition was rejected: nothing was
    /// mutated, no revision was allocated, and the caller returns without firing
    /// any lifecycle event. A mutation the identity layer itself rejects still
    /// commits, but leaves the two points equal, so the fanout delivers nothing
    fn commit_identity<T>(
        &self,
        mutate: impl FnOnce() -> T,
    ) -> Option<(u64, T, EvaluationPoint, EvaluationPoint)> {
        self.coordinator
            .commit(|| {
                if self.is_shutdown() {
                    return None;
                }
                let prev = self.evaluation_point();
                let result = mutate();
                let next = self.evaluation_point();
                Some((result, prev, next))
            })
            .map(|(revision, (result, prev, next))| (revision, result, prev, next))
    }

    /// Merge the server-derived SDK context layer onto a base evaluation context.
    /// The typed getters and the observer fanout both go through this so an
    /// observed value always matches what a getter returns for the same key: the
    /// SDK context carries edge attributes (country, timezone, and so on) that a
    /// flag's targeting can reference, and leaving it out of the fanout would make
    /// a delivered value disagree with `get_bool` for such a flag
    fn context_with_sdk_layer(&self, mut base: EvaluationContext) -> EvaluationContext {
        base.replace_sdk_context(self.sdk_context.lock().clone());
        base
    }

    /// Evaluation context for the current identity with the server-derived SDK
    /// context layer merged in
    pub(crate) fn build_evaluation_context(&self) -> EvaluationContext {
        self.context_with_sdk_layer(self.identity.lock().context().clone())
    }

    #[doc(hidden)]
    pub fn set_sdk_context_for_test(&self, sdk_context: HashMap<String, AttributeValue>) {
        *self.sdk_context.lock() = sdk_context;
    }

    /// Build a resolved-evaluation event and hand it to the dispatcher. The
    /// dispatcher is a cheap no-op when no listener is registered, so getters
    /// always call this rather than gating on listener presence
    fn emit_event(
        &self,
        flag_key: String,
        flag_type: FlagType,
        value: FlagValue,
        default_value: FlagValue,
        meta: EvalMeta,
    ) {
        self.log_read_assignment(&flag_key, &meta);
        let event = EvaluationEvent {
            flag_key,
            flag_type,
            value,
            default_value,
            variant: meta.variant,
            reason: meta.reason,
            rule_id: meta.rule_id,
            error_code: meta.error_code,
            evaluated_at: OffsetDateTime::now_utc(),
        };
        self.evaluation_events.emit(&event);
    }
}

impl CoproductClient {
    /// Returns the STRING flag value, or `default` on any failure path such as
    /// not-ready, not-found, type-mismatch, or circuit-break
    pub fn get_string(&self, key: String, default: String) -> String {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::String,
                FlagValue::String(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_string(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::String(value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::String,
            FlagValue::String(value.clone()),
            FlagValue::String(default),
            meta,
        );
        value
    }

    fn resolve_string(&self, key: &str, default: String) -> (String, EvalMeta) {
        self.resolve_typed(key, RequestedType::String, default, |value| match value {
            VariationValue::String(s) => Some(s.clone()),
            _ => None,
        })
    }

    /// Returns the NUMBER flag value, or `default` on any failure path such as
    /// not-ready, not-found, type-mismatch, or circuit-break
    pub fn get_number(&self, key: String, default: f64) -> f64 {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Number, FlagValue::Number(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_number(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Number(value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Number,
            FlagValue::Number(value),
            FlagValue::Number(default),
            meta,
        );
        value
    }

    fn resolve_number(&self, key: &str, default: f64) -> (f64, EvalMeta) {
        self.resolve_typed(key, RequestedType::Number, default, |value| match value {
            VariationValue::Number(n) => Some(*n),
            _ => None,
        })
    }

    /// Returns the NUMBER flag value projected to an integer by truncating
    /// toward zero, or `default` when the value is missing, the wrong type, or
    /// not representable as a finite `i64`
    pub fn get_int(&self, key: String, default: i64) -> i64 {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Int, FlagValue::Int(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_int(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Int(value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Int,
            FlagValue::Int(value),
            FlagValue::Int(default),
            meta,
        );
        value
    }

    fn resolve_int(&self, key: &str, default: i64) -> (i64, EvalMeta) {
        self.resolve_typed(key, RequestedType::Number, default, |value| match value {
            VariationValue::Number(n) => crate::eval::number_to_int(*n),
            _ => None,
        })
    }

    /// Returns the JSON flag value, or `default` on any failure path such as
    /// not-ready, not-found, type-mismatch, or circuit-break
    pub fn get_json(&self, key: String, default: serde_json::Value) -> serde_json::Value {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::Json,
                FlagValue::Json(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_json(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Json(value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Json,
            FlagValue::Json(value.clone()),
            FlagValue::Json(default),
            meta,
        );
        value
    }

    fn resolve_json(&self, key: &str, default: serde_json::Value) -> (serde_json::Value, EvalMeta) {
        self.resolve_typed(key, RequestedType::Json, default, |value| match value {
            VariationValue::Json(j) => Some(j.clone()),
            _ => None,
        })
    }

    /// Returns the STRING_LIST flag value, or `default` on any failure path such as
    /// not-ready, not-found, type-mismatch, or circuit-break. An empty list is a
    /// valid served value distinct from the default: see `VariationValue::as_string_list`
    pub fn get_string_list(&self, key: String, default: Vec<String>) -> Vec<String> {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::StringList,
                FlagValue::StringList(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_string_list(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::StringList(value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::StringList,
            FlagValue::StringList(value.clone()),
            FlagValue::StringList(default),
            meta,
        );
        value
    }

    fn resolve_string_list(&self, key: &str, default: Vec<String>) -> (Vec<String>, EvalMeta) {
        self.resolve_typed(key, RequestedType::StringList, default, |value| {
            value.as_string_list()
        })
    }

    /// Returns the NUMBER_LIST flag value, or `default` on any failure path such as
    /// not-ready, not-found, type-mismatch, or circuit-break. An empty list is a
    /// valid served value distinct from the default: see `VariationValue::as_number_list`
    pub fn get_number_list(&self, key: String, default: Vec<f64>) -> Vec<f64> {
        if self.is_shutdown() {
            return default;
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::NumberList,
                FlagValue::NumberList(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (value, meta) = self.resolve_number_list(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::NumberList(value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::NumberList,
            FlagValue::NumberList(value.clone()),
            FlagValue::NumberList(default),
            meta,
        );
        value
    }

    fn resolve_number_list(&self, key: &str, default: Vec<f64>) -> (Vec<f64>, EvalMeta) {
        self.resolve_typed(key, RequestedType::NumberList, default, |value| {
            value.as_number_list()
        })
    }

    /// Returns the onboarding flow graph for `flow_id` from the cached
    /// snapshot's `onboardingFlows` section, or `None` when not ready, not
    /// present in the snapshot (unresolved flowId, or shut down). Unlike
    /// `get_json` and its siblings, this is a direct snapshot lookup, not a
    /// flag evaluation: no hooks fire and no evaluation event is emitted,
    /// since a flow graph is content, not a targeted value
    pub fn get_onboarding_flow_graph(&self, flow_id: &str) -> Option<serde_json::Value> {
        if self.is_shutdown() {
            return None;
        }
        let snapshot = self.current_snapshot()?;
        snapshot
            .onboarding_flows
            .get(flow_id)
            .map(|entry| entry.graph.clone())
    }
}

impl CoproductClient {
    /// Returns the BOOL flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_bool_details(&self, key: String, default: bool) -> FlagEvaluationDetails<bool> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Bool, FlagValue::Bool(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_bool_details(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Bool(details.value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Bool,
            FlagValue::Bool(details.value),
            FlagValue::Bool(default),
            meta,
        );
        details
    }

    fn resolve_bool_details(
        &self,
        key: &str,
        default: bool,
    ) -> (FlagEvaluationDetails<bool>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::Bool, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| match v {
            VariationValue::Bool(b) => Ok(b),
            _ => Err(()),
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the STRING flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_string_details(
        &self,
        key: String,
        default: String,
    ) -> FlagEvaluationDetails<String> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::String,
                FlagValue::String(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_string_details(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::String(details.value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::String,
            FlagValue::String(details.value.clone()),
            FlagValue::String(default),
            meta,
        );
        details
    }

    fn resolve_string_details(
        &self,
        key: &str,
        default: String,
    ) -> (FlagEvaluationDetails<String>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::String, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| match v {
            VariationValue::String(s) => Ok(s),
            _ => Err(()),
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the NUMBER flag value projected to an integer by truncating toward
    /// zero, along with the full evaluation details. A value that is not finite or
    /// not representable as an `i64` surfaces a type-mismatch error code
    pub fn get_int_details(&self, key: String, default: i64) -> FlagEvaluationDetails<i64> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Int, FlagValue::Int(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_int_details(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Int(details.value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Int,
            FlagValue::Int(details.value),
            FlagValue::Int(default),
            meta,
        );
        details
    }

    fn resolve_int_details(
        &self,
        key: &str,
        default: i64,
    ) -> (FlagEvaluationDetails<i64>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::Number, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| match v {
            VariationValue::Number(n) => crate::eval::number_to_int(n).ok_or(()),
            _ => Err(()),
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the NUMBER flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_number_details(&self, key: String, default: f64) -> FlagEvaluationDetails<f64> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(key.clone(), FlagType::Number, FlagValue::Number(default));
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_number_details(&key, default);
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Number(details.value));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Number,
            FlagValue::Number(details.value),
            FlagValue::Number(default),
            meta,
        );
        details
    }

    fn resolve_number_details(
        &self,
        key: &str,
        default: f64,
    ) -> (FlagEvaluationDetails<f64>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::Number, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| match v {
            VariationValue::Number(n) => Ok(n),
            _ => Err(()),
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the JSON flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_json_details(
        &self,
        key: String,
        default: serde_json::Value,
    ) -> FlagEvaluationDetails<serde_json::Value> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::Json,
                FlagValue::Json(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_json_details(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::Json(details.value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::Json,
            FlagValue::Json(details.value.clone()),
            FlagValue::Json(default),
            meta,
        );
        details
    }

    fn resolve_json_details(
        &self,
        key: &str,
        default: serde_json::Value,
    ) -> (FlagEvaluationDetails<serde_json::Value>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::Json, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| match v {
            VariationValue::Json(j) => Ok(j),
            _ => Err(()),
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the STRING_LIST flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_string_list_details(
        &self,
        key: String,
        default: Vec<String>,
    ) -> FlagEvaluationDetails<Vec<String>> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::StringList,
                FlagValue::StringList(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_string_list_details(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::StringList(details.value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::StringList,
            FlagValue::StringList(details.value.clone()),
            FlagValue::StringList(default),
            meta,
        );
        details
    }

    fn resolve_string_list_details(
        &self,
        key: &str,
        default: Vec<String>,
    ) -> (FlagEvaluationDetails<Vec<String>>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::StringList, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| {
            v.as_string_list().ok_or(())
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }

    /// Returns the NUMBER_LIST flag value along with the full evaluation details:
    /// served variant, reason, and any OpenFeature error code
    pub fn get_number_list_details(
        &self,
        key: String,
        default: Vec<f64>,
    ) -> FlagEvaluationDetails<Vec<f64>> {
        if self.is_shutdown() {
            return shutdown_details(key, default);
        }
        let hook_ctx = (!self.hooks.is_empty()).then(|| {
            let ctx = HookContext::new(
                key.clone(),
                FlagType::NumberList,
                FlagValue::NumberList(default.clone()),
            );
            self.hooks.fire(EvaluationStage::Before, &ctx);
            ctx
        });
        let (details, meta) = self.resolve_number_list_details(&key, default.clone());
        if let Some(ctx) = hook_ctx {
            let ctx = ctx.with_value(FlagValue::NumberList(details.value.clone()));
            fire_terminal_stages(&self.hooks, ctx, meta.error_code);
        }
        self.emit_event(
            key,
            FlagType::NumberList,
            FlagValue::NumberList(details.value.clone()),
            FlagValue::NumberList(default),
            meta,
        );
        details
    }

    fn resolve_number_list_details(
        &self,
        key: &str,
        default: Vec<f64>,
    ) -> (FlagEvaluationDetails<Vec<f64>>, EvalMeta) {
        let snapshot = self.current_snapshot();
        let ctx = self.build_evaluation_context();
        let outcome = evaluate(snapshot.as_deref(), key, RequestedType::NumberList, &ctx);
        let outcome_reason = outcome.reason;
        let rule_id = outcome.rule_id.clone();
        let value = resolve_variation(snapshot.as_deref(), key, outcome.variation_key.as_deref());
        let details = build_details(key.to_string(), outcome, value, default, |v| {
            v.as_number_list().ok_or(())
        });
        let meta = meta_from_details(outcome_reason, rule_id, &details);
        (details, meta)
    }
}

/// Outcome of an accepted snapshot-layer transition. Its absence is what tells a
/// caller the transition was rejected, so a rejected commit is never mistaken for
/// an accepted one that simply did not change the configuration
#[derive(Debug, Clone, Copy)]
pub struct SnapshotCommit {
    pub configuration_changed: bool,
}

/// The single seam where the polling layer reaches the client's transition
/// coordinator. Polling hands over the parsed result and the client makes the
/// mutation, the revision, and the captured evaluation points one linearized step
#[async_trait::async_trait]
impl SnapshotSwapHook for CoproductClient {
    /// `None` means the client shut down and the transition was rejected, so the
    /// caller must abandon the rest of its work. `Some` reports whether the swap
    /// moved between two snapshot versions, so the polling layer can order the
    /// ConfigurationChanged event after its own move to Ready. This deliberately
    /// fires no event itself: the caller owns the order in which a host observes
    /// the state cell and the lifecycle events
    async fn commit_snapshot_swap(
        &self,
        next: Arc<IndexedSnapshot>,
        next_sdk_context: HashMap<String, AttributeValue>,
    ) -> Option<SnapshotCommit> {
        self.commit_snapshot(Some(next), next_sdk_context)
    }

    async fn commit_snapshot_clear(&self) -> Option<SnapshotCommit> {
        // A revoked key clears the held snapshot. The edge-derived SDK context is
        // deliberately left in place: with no snapshot nothing evaluates, and the
        // next successful poll replaces it wholesale
        let sdk_context = self.sdk_context.lock().clone();
        self.commit_snapshot(None, sdk_context)
    }
}

impl CoproductClient {
    /// Test-only snapshot swap that mirrors the production poll seam, including
    /// the ConfigurationChanged event the polling layer fires after its own move
    /// to Ready
    #[doc(hidden)]
    pub async fn swap_snapshot_for_test(self: &Arc<Self>, next: Arc<IndexedSnapshot>) {
        // The test swap does not move the SDK context, so the prior and next
        // points differ only in the snapshot
        let sdk_context = self.sdk_context.lock().clone();
        if let Some(commit) = self.commit_snapshot(Some(next), sdk_context)
            && commit.configuration_changed
        {
            self.events.fire(LifecycleEvent::ConfigurationChanged).await;
        }
    }

    /// Test-only SDK-context swap that mirrors a poll whose snapshot is unchanged
    /// but whose edge-derived context moved, so observers see the value change the
    /// new context drives
    #[doc(hidden)]
    pub async fn swap_sdk_context_for_test(
        self: &Arc<Self>,
        next_sdk_context: HashMap<String, AttributeValue>,
    ) {
        let Some(snapshot) = self.snapshot.lock().clone() else {
            return;
        };
        // The snapshot version is unchanged, so this never reports a
        // configuration change
        let _ = self.commit_snapshot(Some(snapshot), next_sdk_context);
    }

    /// Test-only snapshot clear that mirrors the revoked-key path
    #[doc(hidden)]
    pub async fn clear_snapshot_for_test(self: &Arc<Self>) {
        let sdk_context = self.sdk_context.lock().clone();
        let _ = self.commit_snapshot(None, sdk_context);
    }

    /// Capture one subscription's delivery target the way the fanout does, for
    /// tests that drive the lane directly rather than through a transition
    #[doc(hidden)]
    pub fn capture_for_test(&self, subscription_id: u64) -> Option<CapturedDelivery> {
        self.observers.capture_for_test(subscription_id)
    }

    /// Capture and deliver in one step, for tests that do not need to interleave
    /// anything between the two
    #[doc(hidden)]
    pub fn deliver_for_test(
        &self,
        subscription_id: u64,
        revision: u64,
        state: Vec<(String, Option<FlagValue>)>,
    ) {
        if let Some(captured) = self.capture_for_test(subscription_id) {
            captured.deliver(revision, state);
        }
    }

    #[doc(hidden)]
    pub async fn test_instance_with_snapshot(snapshot: IndexedSnapshot) -> Arc<Self> {
        Self::for_testing(snapshot)
    }

    /// Test-only constructor that holds a snapshot and points the client at the
    /// given cache directory, so lifecycle tests can assert what shutdown does
    /// and does not write there
    #[doc(hidden)]
    pub async fn test_instance_with_cache_dir_and_snapshot(
        cache_dir: String,
        snapshot: IndexedSnapshot,
    ) -> Arc<Self> {
        Arc::new(Self {
            observers: ObserverRegistry::new(),
            coordinator: TransitionCoordinator::new(),
            events: EventRegistry::new(),
            snapshot: Arc::new(Mutex::new(Some(Arc::new(snapshot)))),
            hooks: HookRegistry::new(),
            evaluation_events: EvaluationEventDispatcher::new(),
            sdk_context: Arc::new(Mutex::new(HashMap::new())),
            identity: Mutex::new(IdentityState::new_anonymous(generate_anonymous_id())),
            identity_writer: Arc::new(IdentityWriter::new(Arc::new(NoopSecureStore))),
            sdk_key: String::new(),
            endpoint: DEFAULT_ENDPOINT.to_string(),
            events_endpoint: DEFAULT_EVENTS_ENDPOINT.to_string(),
            user_agent: String::new(),
            cache_dir,
            transport: Arc::new(NoopTransport),
            state: Arc::new(ProviderStateCell::new(ProviderState::Ready)),
            in_flight: Arc::new(Mutex::new(false)),
            consecutive_failures: Arc::new(Mutex::new(0)),
            retry_budget: RETRY_BUDGET,
            analytics: Arc::new(EventCollector::new(
                false,
                EventBuffer::in_memory(MAX_BUFFERED_EVENTS),
            )),
            noted_flow_versions: Mutex::new(Vec::new()),
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    #[doc(hidden)]
    pub async fn test_instance_with_bool_flag(key: &str, value: bool) -> Arc<Self> {
        Self::test_instance_with_snapshot(crate::snapshot::test_support::snapshot_with_flags(vec![
            crate::snapshot::test_support::bool_flag(key, value),
        ]))
        .await
    }
}

/// Metadata recovered from a single pipeline evaluation that the typed getters
/// carry alongside the projected value. The hook bracket and the analytics event
/// share this so an evaluation runs exactly once per getter call
struct EvalMeta {
    variant: Option<String>,
    reason: EventReason,
    error_code: Option<EvaluationErrorCode>,
    rule_id: Option<String>,
}

/// Build event metadata for a plain getter from the pipeline outcome and whether
/// the served variation projected to the getter's type. A pipeline error, or a
/// resolved variation whose stored value did not match the getter, serves the
/// caller default, so the event reports the error with no variant rather than a
/// targeting match that never delivered its variant. This mirrors the detail
/// getters, so `get_bool` and `get_bool_details` emit the same event for the same
/// evaluation. The matched rule id comes from the outcome
fn meta_for(outcome: &crate::pipeline::EvaluationOutcome, projected: bool) -> EvalMeta {
    if let Some(code) = outcome.error_code {
        return EvalMeta {
            variant: None,
            reason: EventReason::Error,
            error_code: Some(code),
            rule_id: None,
        };
    }
    if !projected {
        return EvalMeta {
            variant: None,
            reason: EventReason::Error,
            error_code: Some(EvaluationErrorCode::TypeMismatch),
            rule_id: None,
        };
    }
    EvalMeta {
        variant: outcome.variation_key.clone(),
        reason: map_reason(outcome.reason),
        error_code: None,
        rule_id: outcome.rule_id.clone(),
    }
}

/// Build event metadata for a detail getter. The detail builder can surface a
/// type-mismatch or not-found error the raw pipeline outcome did not carry, so
/// the error code is recovered from the built details and the event reason
/// collapses to `Error` whenever the details did. The analytics event reports no
/// variant on an error even when the details serve one (the circuit-break-to-off
/// case), so the event stays consistent with the plain getter, which also reports
/// no variant on an error
fn meta_from_details<T>(
    outcome_reason: EvaluationReason,
    rule_id: Option<String>,
    details: &FlagEvaluationDetails<T>,
) -> EvalMeta {
    let error_code = error_code_from_details(details);
    let (reason, variant, rule_id) = if error_code.is_some() {
        (EventReason::Error, None, None)
    } else {
        (map_reason(outcome_reason), details.variant.clone(), rule_id)
    };
    EvalMeta {
        variant,
        reason,
        error_code,
        rule_id,
    }
}

/// Map the internal pipeline reason onto the analytics event reason. The two
/// enums carry the same variants and are kept separate so the public event
/// surface stays stable independent of pipeline internals
fn map_reason(reason: EvaluationReason) -> EventReason {
    match reason {
        EvaluationReason::TargetingMatch => EventReason::TargetingMatch,
        EvaluationReason::Fallthrough => EventReason::Fallthrough,
        EvaluationReason::Off => EventReason::Off,
        EvaluationReason::PrerequisiteFailed => EventReason::PrerequisiteFailed,
        EvaluationReason::Error => EventReason::Error,
    }
}

/// Fire the terminal hook stages for a getter. The error stage runs when the
/// evaluation carried an error code, otherwise the after stage runs, and finally
/// always runs last. The context already carries the resolved value
fn fire_terminal_stages(
    hooks: &HookRegistry,
    mut ctx: HookContext,
    error_code: Option<EvaluationErrorCode>,
) {
    match error_code {
        None => hooks.fire(EvaluationStage::After, &ctx),
        Some(code) => {
            ctx = ctx.with_error(code);
            hooks.fire(EvaluationStage::Error, &ctx);
        }
    }
    hooks.fire(EvaluationStage::Finally, &ctx);
}

/// Recover the typed error code from a built details payload so the detail
/// getters fire the same error-or-after stage the plain getters do. The details
/// surface stores the code in its wire form
fn error_code_from_details<T>(details: &FlagEvaluationDetails<T>) -> Option<EvaluationErrorCode> {
    details.error_code.as_deref().map(|wire| match wire {
        "FLAG_NOT_FOUND" => EvaluationErrorCode::FlagNotFound,
        "TYPE_MISMATCH" => EvaluationErrorCode::TypeMismatch,
        "PARSE_ERROR" => EvaluationErrorCode::ParseError,
        "RULE_CIRCUIT_BREAK" => EvaluationErrorCode::RuleCircuitBreak,
        "PROVIDER_NOT_READY" => EvaluationErrorCode::ProviderNotReady,
        "PROVIDER_FATAL" => EvaluationErrorCode::ProviderFatal,
        _ => EvaluationErrorCode::General,
    })
}

/// Default details payload returned by every detail getter once the client has
/// shut down. The caller's default is served with a `Default` reason and no
/// error so a post-shutdown read is reported as a clean default rather than a
/// failed evaluation
fn shutdown_details<T>(flag_key: String, default: T) -> FlagEvaluationDetails<T> {
    FlagEvaluationDetails {
        value: default,
        variant: None,
        reason: Reason::Default,
        error_code: None,
        error_message: None,
        flag_key,
    }
}

/// Shared variation lookup for the detail getters. Returns the owned value
/// matching variation_key in the held snapshot, or None when any layer is absent
fn resolve_variation(
    snapshot: Option<&IndexedSnapshot>,
    flag_key: &str,
    variation_key: Option<&str>,
) -> Option<VariationValue> {
    let variation_key = variation_key?;
    let snapshot = snapshot?;
    let flag = snapshot.flags.get(flag_key)?;
    flag.variations
        .iter()
        .find(|v| v.key == variation_key)
        .map(|v| v.value.clone())
}

/// A paywall shown to the user, kept by the wrapper for the life of the view.
/// `presentation_id`, `variation_key`, `experiment_id` and `paywall_version`
/// also ride on the purchase request
#[derive(Debug, Clone, PartialEq)]
pub struct PaywallPresentation {
    pub presentation_id: String,
    pub paywall_id: String,
    pub paywall_version: i64,
    pub placement_flag: Option<String>,
    pub variation_key: String,
    pub experiment_id: Option<String>,
    pub entry_source: String,
}

/// What one paywall event adds to the presentation it belongs to
#[derive(Debug, Clone, PartialEq, Default)]
pub struct PaywallEventDetail {
    pub action_id: Option<String>,
    pub package_key: Option<String>,
    pub product_id: Option<String>,
    pub transaction_id: Option<String>,
    pub purchase_result: Option<String>,
    pub duration_ms: Option<u32>,
}

const DEFAULT_VARIATION_KEY: &str = "default";

impl CoproductClient {
    /// Turn analytics collection on or off. Off empties what was waiting to send
    pub fn set_analytics_enabled(&self, enabled: bool) {
        if self.is_shutdown() {
            return;
        }
        self.analytics.set_enabled(enabled);
    }

    /// Send waiting events when a flush is due. Safe to call after every tracked
    /// event, because the collector decides whether a request goes out
    pub async fn flush_events(&self) -> FlushOutcome {
        if self.is_shutdown() {
            return FlushOutcome::Disabled;
        }
        self.analytics
            .flush(&FlushTarget {
                endpoint: self.events_endpoint.clone(),
                sdk_key: self.sdk_key.clone(),
                user_agent: self.user_agent.clone(),
                transport: self.transport.clone(),
            })
            .await
    }

    /// A new id for one run through an onboarding flow
    pub fn begin_flow_session(&self) -> String {
        uuid::Uuid::new_v4().to_string()
    }

    /// Record an onboarding event. A type outside the five flow types is
    /// ignored. The flow version comes from the held snapshot, or else from
    /// the version noted for the flow
    pub fn track_flow_event(
        &self,
        event_type: &str,
        session_id: &str,
        flow_id: Option<&str>,
        screen_id: Option<&str>,
    ) {
        if self.is_shutdown() || !event_type::FLOW_EVENTS.contains(&event_type) {
            return;
        }
        let mut event = self.stamped(event_type);
        event.session_id = bounded(session_id);
        event.flow_id = flow_id.and_then(bounded);
        event.flow_version = flow_id.and_then(|id| self.flow_version(id));
        event.screen_id = screen_id.and_then(bounded);
        self.analytics.track(event);
    }

    /// Record the choices a user made on one onboarding screen as
    /// `answer_selected`, one event per question. A value travels only when the
    /// screen's HTML authors it as a choice option for that question, so typed
    /// text never leaves the device. The event carries no user, session or
    /// device field
    pub fn track_flow_answers(
        &self,
        flow_id: &str,
        screen_id: &str,
        screen_html: &str,
        answers: &HashMap<String, Vec<String>>,
    ) {
        if self.is_shutdown() || !self.analytics.is_enabled() {
            return;
        }
        let (Some(flow), Some(screen)) = (bounded(flow_id), bounded(screen_id)) else {
            return;
        };
        let Some(flow_version) = self.flow_version(flow_id) else {
            return;
        };
        let variation_key = self
            .analytics
            .assignments()
            .flow_variation(flow_id)
            .and_then(|key| bounded(&key))
            .unwrap_or_else(|| DEFAULT_VARIATION_KEY.to_string());
        let options = choice_options(screen_html);
        let mut keys: Vec<&String> = answers.keys().collect();
        keys.sort();
        for key in keys {
            let Some(authored) = options.get(key) else {
                continue;
            };
            let mut option_ids: Vec<String> = Vec::new();
            for value in &answers[key] {
                if option_ids.len() < MAX_OPTION_IDS
                    && authored.contains(value)
                    && is_option_id(value)
                    && !option_ids.contains(value)
                {
                    option_ids.push(value.clone());
                }
            }
            if option_ids.is_empty() {
                continue;
            }
            let mut event = SdkEvent::new(event_type::ANSWER_SELECTED, "");
            event.flow_id = Some(flow.clone());
            event.flow_version = Some(flow_version);
            event.variation_key = Some(variation_key.clone());
            event.screen_id = Some(screen.clone());
            event.option_ids = Some(option_ids);
            self.analytics.track(event);
        }
    }

    /// Remember the version of a flow the host loaded from the flow's own
    /// document, so its onboarding events carry `flow_version` when the held
    /// snapshot does not list the flow. A version in the snapshot still wins.
    /// A negative version, or a flow id outside the event field bounds, is
    /// ignored. The note lives in memory only, so the host notes the version
    /// each time it loads the flow
    pub fn note_flow_version(&self, flow_id: &str, version: i64) {
        if version < 0 || bounded(flow_id).is_none() {
            return;
        }
        let mut noted = self.noted_flow_versions.lock();
        noted.retain(|(id, _)| id != flow_id);
        if noted.len() >= MAX_NOTED_FLOW_VERSIONS {
            noted.remove(0);
        }
        noted.push((flow_id.to_string(), version));
    }

    /// Note that onboarding asked the host to show this paywall, so the next
    /// presentation of it records `entry_source = onboarding`
    pub fn note_paywall_requested(&self, paywall_id: &str) {
        self.analytics.note_paywall_requested(paywall_id);
    }

    /// Start one paywall view: make its `presentation_id`, resolve the variation
    /// the placement flag serves, and queue `paywall_impression`. The tags come
    /// back even while collection is off, because a purchase carries them
    pub fn begin_paywall_presentation(
        &self,
        paywall_id: &str,
        paywall_version: i64,
        placement_flag: Option<&str>,
    ) -> PaywallPresentation {
        let (variation_key, experiment_id) = match placement_flag {
            Some(flag) => {
                let (variation_key, experiment_id) = self.placement_variant(flag);
                if let Some(flag) = bounded(flag) {
                    self.analytics.assignments().note_placement(&flag);
                }
                self.log_assignment(flag, &variation_key, experiment_id.clone());
                (variation_key, experiment_id)
            }
            None => (DEFAULT_VARIATION_KEY.to_string(), None),
        };
        let presentation = PaywallPresentation {
            presentation_id: uuid::Uuid::new_v4().to_string(),
            paywall_id: paywall_id.to_string(),
            paywall_version: paywall_version.max(0),
            placement_flag: placement_flag.and_then(bounded),
            variation_key,
            experiment_id,
            entry_source: if self.analytics.take_paywall_entry(paywall_id) {
                "onboarding".to_string()
            } else {
                "placement".to_string()
            },
        };
        self.track_paywall_event(
            &presentation,
            event_type::PAYWALL_IMPRESSION,
            &PaywallEventDetail::default(),
        );
        presentation
    }

    /// Record a paywall event for a presentation. A type outside the four
    /// paywall types is ignored
    pub fn track_paywall_event(
        &self,
        presentation: &PaywallPresentation,
        event_type: &str,
        detail: &PaywallEventDetail,
    ) {
        if self.is_shutdown() || !event_type::PAYWALL_EVENTS.contains(&event_type) {
            return;
        }
        let mut event = self.stamped(event_type);
        event.presentation_id = Some(presentation.presentation_id.clone());
        event.paywall_id = bounded(&presentation.paywall_id);
        event.paywall_version = Some(presentation.paywall_version);
        event.placement_flag = presentation.placement_flag.clone();
        event.variation_key = bounded(&presentation.variation_key);
        event.experiment_id = presentation.experiment_id.clone();
        event.entry_source = Some(presentation.entry_source.clone());
        event.package_key = detail.package_key.as_deref().and_then(bounded);
        match event_type {
            event_type::PAYWALL_ACTION_TAPPED => {
                event.action_id = detail
                    .action_id
                    .as_deref()
                    .filter(|id| PAYWALL_ACTIONS.contains(id))
                    .map(str::to_string);
            }
            event_type::PURCHASE_RESULT => {
                event.product_id = detail.product_id.as_deref().and_then(bounded_purchase_id);
                event.transaction_id = detail
                    .transaction_id
                    .as_deref()
                    .and_then(bounded_purchase_id);
                event.purchase_result = detail
                    .purchase_result
                    .as_deref()
                    .filter(|result| PURCHASE_RESULTS.contains(result))
                    .map(str::to_string);
            }
            event_type::PAYWALL_CLOSED => {
                event.properties = detail
                    .duration_ms
                    .map(|ms| serde_json::json!({ "duration_ms": ms }));
            }
            _ => {}
        }
        self.analytics.track(event);
    }

    /// The version of a flow: the held snapshot's entry when it has the flow,
    /// otherwise the version last noted from the flow's own document
    fn flow_version(&self, flow_id: &str) -> Option<i64> {
        let from_snapshot = self.current_snapshot().and_then(|snapshot| {
            let entry = snapshot.onboarding_flows.get(flow_id)?;
            i64::try_from(entry.version).ok()
        });
        from_snapshot.or_else(|| {
            self.noted_flow_versions
                .lock()
                .iter()
                .find(|(id, _)| id == flow_id)
                .map(|(_, version)| *version)
        })
    }

    /// The variation a placement flag serves, and the experiment id when this
    /// user is in the flag's experiment. A flag that does not resolve reads as
    /// `default`. The user is in the experiment only when the experiment's own
    /// rule served the variation and the variation is one of its arms. A user
    /// who reaches an arm's paywall any other way, such as the fallthrough that
    /// shows the control to everyone outside the test, gets no experiment id,
    /// so the readout never counts them. An `experiment.id` that is not a UUID
    /// is ignored, because the server refuses an event whose `experiment_id` is
    /// not one. This uses the non-emitting resolution path, so it fires no hook
    /// and no evaluation event
    fn placement_variant(&self, flag_key: &str) -> (String, Option<String>) {
        let (details, meta) = self.resolve_string_details(flag_key, String::new());
        let served = details.variant.filter(|_| details.error_code.is_none());
        let variation = served
            .as_deref()
            .and_then(bounded)
            .unwrap_or_else(|| DEFAULT_VARIATION_KEY.to_string());
        let experiment_id = served
            .zip(meta.rule_id)
            .and_then(|(served, rule_id)| self.experiment_id_for(flag_key, &served, &rule_id));
        (variation, experiment_id)
    }

    /// The id of the flag's experiment when `rule_id` is the experiment's own
    /// rule and `served` is one of its arms. An id that is not a UUID is ignored
    fn experiment_id_for(&self, flag_key: &str, served: &str, rule_id: &str) -> Option<String> {
        let snapshot = self.current_snapshot()?;
        let experiment = snapshot.flags.get(flag_key)?.experiment_info()?;
        let participant = experiment.rule_id == rule_id
            && experiment
                .arm_variation_keys
                .iter()
                .any(|key| *key == served);
        participant
            .then_some(experiment.id)
            .and_then(|id| uuid::Uuid::parse_str(&id).ok())
            .map(|id| id.to_string())
    }

    /// Note that the host read `flag_key` to choose the onboarding flow or
    /// paywall it shows. The flag joins the placement flags this install
    /// remembers, so every later host read of it logs too, and this read logs
    /// `assignment` once per snapshot version. When the flag serves a flow, the
    /// flow's answers carry the variation that served it
    pub fn note_placement_read(&self, flag_key: &str) {
        if self.is_shutdown() || bounded(flag_key).is_none() {
            return;
        }
        self.analytics.assignments().note_placement(flag_key);
        let (variation_key, experiment_id) = self.placement_variant(flag_key);
        let (details, _meta) = self.resolve_string_details(flag_key, String::new());
        if details.error_code.is_none() && !details.value.is_empty() {
            self.analytics
                .assignments()
                .link_flow(&details.value, &variation_key);
        }
        self.log_assignment(flag_key, &variation_key, experiment_id);
    }

    /// Log `assignment` for a host read through a typed getter. Every flag that
    /// served a variation logs, once per snapshot version. A read that served
    /// the caller's default logs only when a placement read named the flag
    fn log_read_assignment(&self, flag_key: &str, meta: &EvalMeta) {
        if !self.analytics.is_enabled() {
            return;
        }
        let Some(served) = meta.variant.as_deref() else {
            self.log_assignment_if_placement(flag_key);
            return;
        };
        let variation_key = bounded(served).unwrap_or_else(|| DEFAULT_VARIATION_KEY.to_string());
        self.log_assignment_with(flag_key, &variation_key, || {
            let rule_id = meta.rule_id.as_deref()?;
            self.experiment_id_for(flag_key, served, rule_id)
        });
    }

    /// Log `assignment` for a host read of a flag a placement read named
    fn log_assignment_if_placement(&self, flag_key: &str) {
        if !self.analytics.is_enabled() || !self.analytics.assignments().is_placement(flag_key) {
            return;
        }
        let (variation_key, experiment_id) = self.placement_variant(flag_key);
        self.log_assignment(flag_key, &variation_key, experiment_id);
    }

    fn log_assignment(&self, flag_key: &str, variation_key: &str, experiment_id: Option<String>) {
        self.log_assignment_with(flag_key, variation_key, || experiment_id);
    }

    /// Queue `assignment` unless this install already sent it for this flag,
    /// variation and snapshot version. Nothing is logged without a snapshot,
    /// because the read served the caller's default and not an arm. The
    /// experiment id is worked out only for an assignment that is sent
    fn log_assignment_with(
        &self,
        flag_key: &str,
        variation_key: &str,
        experiment_id: impl FnOnce() -> Option<String>,
    ) {
        if self.is_shutdown() || !self.analytics.is_enabled() {
            return;
        }
        let Some(snapshot) = self.current_snapshot() else {
            return;
        };
        let Some(placement_flag) = bounded(flag_key) else {
            return;
        };
        let anonymous_id = self.identity.lock().original_anonymous_id().to_string();
        if !self.analytics.assignments().first_assignment(
            snapshot.version,
            &anonymous_id,
            &placement_flag,
            variation_key,
        ) {
            return;
        }
        // Collection can switch off between the check above and the mark. The
        // switch-off clears what was sent, so clear again and let a later read log
        if !self.analytics.is_enabled() {
            self.analytics.assignments().forget_logged();
            return;
        }
        let mut event = self.stamped(event_type::ASSIGNMENT);
        event.placement_flag = Some(placement_flag);
        event.variation_key = bounded(variation_key);
        event.experiment_id = experiment_id();
        self.analytics.track(event);
    }

    /// A new event stamped with this install's identity and device context
    fn stamped(&self, event_type: &str) -> SdkEvent {
        let (anonymous_id, user_id) = {
            let identity = self.identity.lock();
            (
                identity.original_anonymous_id().to_string(),
                (identity.kind() == IdentityKind::Identified)
                    .then(|| identity.targeting_key().to_string()),
            )
        };
        let context = self.build_evaluation_context();
        let text = |name: &str| -> Option<String> {
            match context.get_device_attribute(name) {
                Some(AttributeValue::String(value)) => bounded(&value),
                Some(AttributeValue::Number(value)) => bounded(&format!("{value}")),
                _ => None,
            }
        };
        let mut event = SdkEvent::new(event_type, &anonymous_id);
        event.user_id = user_id.as_deref().and_then(bounded);
        event.platform = text("platform");
        event.os_version = text("os_version");
        event.device_type = text("device_type").filter(|v| v == "phone" || v == "tablet");
        event.app_version = text("app_version");
        event.app_build = text("app_build");
        event.network_type = text("network_type");
        event.timezone = text("timezone");
        event.locale = text("locale");
        event.utm_source = text("utm_source");
        event.utm_medium = text("utm_medium");
        event.utm_campaign = text("utm_campaign");
        event.sdk_version = self
            .user_agent
            .split_once('/')
            .and_then(|(_, version)| version.split(' ').next())
            .and_then(bounded);
        event
    }
}
