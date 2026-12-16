import 'dart:async';

import 'package:flutter/foundation.dart';

import 'analytics_consent.dart';
import 'attribute_value.dart';
import 'auto_upsert.dart';
import 'cancellation.dart';
import 'config.dart';
import 'init_identity.dart';
import 'manager.dart';
import 'metadata_collector.dart';
import 'native_bridge.dart';
import 'network_type.dart';
import 'provider_state.dart';
import 'readiness.dart';
import 'runtime.dart';
import 'runtime_builder.dart';
import 'scheduler.dart';
import 'secure_identity_store.dart';
import 'serial_queue.dart';
import 'session.dart';
import 'started_session.dart';
import 'errors.dart';
import 'http_transport.dart';
import 'rust/api.dart' as frb;

/// A non-throwing wrapper so the metadata future is observed from creation. An
/// early-build cancellation therefore never surfaces as an unhandled async error
/// while the collector is not yet awaited.
sealed class _MetadataOutcome {}

class _MetadataSuccess extends _MetadataOutcome {
  _MetadataSuccess(this.attributes);
  final Map<String, frb.FrbContextValue> attributes;
}

class _MetadataFailure extends _MetadataOutcome {
  _MetadataFailure(this.error, this.stack);
  final Object error;
  final StackTrace stack;
}

/// A fresh monotonic clock reading elapsed time from now, one per build.
Duration Function() _stopwatchClock() {
  final stopwatch = Stopwatch()..start();
  return () => stopwatch.elapsed;
}

/// Binds a foreground refresh to platform lifecycle events, returning a disposer
/// or null when there is nothing to dispose. Injected so tests drive foreground
/// events without a widget binding.
typedef ForegroundBinder =
    void Function()? Function(void Function() onForeground);

/// The retained live runtime: the caller-facing client and the coordinator that
/// tears it down. The manager holds this and returns [client] to the caller.
class _ActiveRuntime<C extends Object> {
  _ActiveRuntime(this.client, this.runtime);
  final C client;
  final CoproductRuntime runtime;
}

/// Orchestrates the process-wide initialize and shutdown, composing the lifecycle
/// core with the default transport, secure store, metadata collector, and
/// scheduler. Generic over the opaque handle [H] and the caller-facing client
/// [C] so the whole flow is unit-tested with fakes. The static Coproduct binds it
/// to the real FRB handle and CoproductClient.
class CoproductHost<H extends Object, C extends Object> {
  CoproductHost({
    required NativeBridge<H> bridge,
    required String userAgent,
    required HttpTransport Function(Duration requestTimeout) createTransport,
    required SecureIdentityStore secureStore,
    required MetadataProviders metadataProviders,
    required C Function(
      H handle,
      SerialQueue identityQueue,
      String sdkKey,
      CoproductConfig config,
      AnalyticsConsent analyticsConsent,
    )
    createClient,
    required ForegroundBinder bindForeground,
    required void Function(Object error, StackTrace stack) reportError,
    required bool Function() isRootIsolate,
    required Future<SessionPair> Function() beginSession,
    required NetworkTypeEvents networkTypeEvents,
    required ForegroundBinder bindNetworkResume,
    required Future<Map<String, AttributeValue>> Function() readUtmAttributes,
    Future<TrackingAuthorization> Function()? readTrackingAuthorization,
    ForegroundBinder? bindTrackingResume,
    Duration Function()? initClock,
    Duration Function()? schedulerClock,
  }) : _bridge = bridge, // ignore: prefer_initializing_formals
       _userAgent = userAgent, // ignore: prefer_initializing_formals
       _createTransport =
           createTransport, // ignore: prefer_initializing_formals
       _secureStore = secureStore, // ignore: prefer_initializing_formals
       _metadataProviders =
           metadataProviders, // ignore: prefer_initializing_formals
       _createClient = createClient, // ignore: prefer_initializing_formals
       _bindForeground = bindForeground, // ignore: prefer_initializing_formals
       _reportError = reportError,
       _isRootIsolate = isRootIsolate, // ignore: prefer_initializing_formals
       _beginSession = beginSession, // ignore: prefer_initializing_formals
       _networkTypeEvents =
           networkTypeEvents, // ignore: prefer_initializing_formals
       _bindNetworkResume =
           bindNetworkResume, // ignore: prefer_initializing_formals
       _readUtmAttributes =
           readUtmAttributes, // ignore: prefer_initializing_formals
       _readTrackingAuthorization =
           readTrackingAuthorization ??
           (() async => TrackingAuthorization.allowed),
       _bindTrackingResume =
           bindTrackingResume, // ignore: prefer_initializing_formals
       _initClock = initClock, // ignore: prefer_initializing_formals
       _schedulerClock = schedulerClock, // ignore: prefer_initializing_formals
       _manager = CoproductManager<_ActiveRuntime<C>>(
         shutdownClient: (active) => active.runtime.shutdown(),
         onCleanupError: reportError,
       );

  final NativeBridge<H> _bridge;
  final String _userAgent;
  final HttpTransport Function(Duration) _createTransport;
  final SecureIdentityStore _secureStore;
  final MetadataProviders _metadataProviders;
  final C Function(H, SerialQueue, String, CoproductConfig, AnalyticsConsent)
  _createClient;
  final ForegroundBinder _bindForeground;
  final void Function(Object, StackTrace) _reportError;
  final bool Function() _isRootIsolate;
  final Future<SessionPair> Function() _beginSession;
  final NetworkTypeEvents _networkTypeEvents;
  // Separate from the polling binder, because network observation resumes
  // whether or not foreground polling is enabled
  final ForegroundBinder _bindNetworkResume;
  // Injected like every other native-touching collaborator, so a test builds
  // a host without a SharedPreferences plugin binding
  final Future<Map<String, AttributeValue>> Function() _readUtmAttributes;
  // Injected like the other channel reads, so a test sets the answer without
  // a platform plugin
  final Future<TrackingAuthorization> Function() _readTrackingAuthorization;
  // Separate from the polling binder, because the tracking answer is re-read
  // on resume whether or not foreground polling is enabled
  final ForegroundBinder? _bindTrackingResume;
  final Duration Function()? _initClock;
  final Duration Function()? _schedulerClock;
  final CoproductManager<_ActiveRuntime<C>> _manager;

  /// Validates the config, then single-flights the initialize through the manager
  /// keyed on the SDK key and normalized config. A joined caller sees the same
  /// client or the same translated error. Returns the caller-facing client.
  Future<C> initialize({
    required String sdkKey,
    CoproductConfig config = const CoproductConfig(),
  }) async {
    // Checked before config validation and before any native work, so a
    // rejected call cannot load the library, open a channel, or count a session
    if (!_isRootIsolate()) {
      throw const CoproductUnsupportedIsolate();
    }
    final validated = validateConfig(config);
    final identity = InitIdentity(sdkKey, validated);
    try {
      final active = await _manager.initialize(
        identity,
        (generation, cancel, isCurrent) =>
            _build(sdkKey, validated, generation, cancel, isCurrent),
      );
      return active.client;
    } on frb.InitError catch (error) {
      // Translate the generated init error to its public type for every caller,
      // including a joined one that saw the same raw error. Cancellation and
      // already-initialized are already public and never reach here
      throw translateInitError(error);
    }
  }

  /// Tears the current runtime down and clears it, static across the process.
  Future<void> shutdown() => _manager.shutdown();

  /// The initialized client, or null before initialize completes and after
  /// shutdown
  C? get currentClient => _manager.current?.client;

  Future<_ActiveRuntime<C>> _build(
    String sdkKey,
    CoproductConfig config,
    int generation,
    CancellationSignal cancel,
    bool Function() isCurrent,
  ) async {
    // One monotonic clock and one absolute deadline for the whole convergence
    // budget, captured before any mandatory setup so native setup elapses
    // against the same budget metadata and readiness share
    final clock = _initClock ?? _stopwatchClock();
    final deadline = clock() + config.startupTimeout;

    await _bridge.ensureInitialized();
    if (!isCurrent()) {
      throw const CoproductInitializationCancelled();
    }
    // Read before the core starts, so a launch after the user refused tracking
    // never sends the events an earlier launch left queued
    final consent = AnalyticsConsent(
      hostEnabled: config.analyticsEnabled,
      respectsTrackingAuthorization: config.respectsTrackingAuthorization,
      readTracking: _readTrackingAuthorization,
    );
    await consent.load();
    if (!isCurrent()) {
      throw const CoproductInitializationCancelled();
    }
    final transport = _createTransport(config.requestTimeout);
    // An unreachable host-context plugin is an integration defect, not a value
    // the device declined to supply, and left quiet it reproduces exactly the
    // silent targeting failure the automatic attributes exist to remove, so it
    // goes through the developer's error reporter rather than behind an assert.
    // An unregistered plugin fails every method on the channel, and one
    // misconfiguration should read as one error, so it reports once per build.
    // Any method can fail after a shutdown or a newer initialize, and a
    // report then would read as an error of the runtime that replaced it
    var hostContextReported = false;
    void reportHostContextUnavailable() {
      if (hostContextReported || !isCurrent()) return;
      hostContextReported = true;
      _reportError(const HostContextUnavailable(), StackTrace.current);
    }

    // A storage failure and a malformed pair leave targeting just as silently
    // degraded, so they take the same path. The caller guards a reporter that
    // throws. A failure settling after a shutdown or a newer initialize reports
    // nothing, since it would read as an error of the runtime that replaced it
    void reportSessionFailure(Object error, StackTrace stack) {
      if (!isCurrent()) return;
      if (error is HostContextUnavailable) {
        reportHostContextUnavailable();
      } else {
        _reportError(error, stack);
      }
    }

    // Created before collection starts because the late sink closes over it.
    // Null means the build failed and there is nothing to amend, carried as a
    // value rather than an error because a completer whose error nobody listens
    // for becomes an unhandled asynchronous error
    final batchPublished = Completer<AutoUpsert?>();
    void publishLateAttributes(Map<String, frb.FrbContextValue> attributes) {
      batchPublished.future.then((upsert) => upsert?.publish(attributes));
    }

    void publishLate(String field, frb.FrbContextValue value) =>
        publishLateAttributes({field: value});
    // Created here rather than inside createRuntime so the client and the
    // auto-upsert path share one queue, which is what keeps a machine-initiated
    // write ordered against the identity mutators
    final identityQueue = SerialQueue();
    AutoUpsert? candidate;
    StartedSession? session;
    // Start metadata collection concurrently with the FRB initialize, bounded by
    // the shared deadline and cancellation, and observe it from creation so an
    // early failure never becomes an unhandled async error before publish
    final providers = _metadataProviders;
    // Surfaced rather than swallowed with the field: the collector treats
    // every failure alike, and this one names a fixable misconfiguration
    MetadataProvider reportingUnavailable(MetadataProvider provider) =>
        () async {
          try {
            return await provider();
          } on HostContextUnavailable {
            reportHostContextUnavailable();
            rethrow;
          }
        };
    final metadata =
        collectStaticAttributes(
          MetadataProviders(
            deviceType: reportingUnavailable(providers.deviceType),
            platform: providers.platform,
            osVersion: reportingUnavailable(providers.osVersion),
            appVersion: reportingUnavailable(providers.appVersion),
            appBuild: reportingUnavailable(providers.appBuild),
            locale: providers.locale,
            timezone: providers.timezone,
          ),
          deadline: deadline,
          clock: clock,
          cancel: cancel,
          observe: _observeMetadata,
          onLate: publishLate,
        ).then<_MetadataOutcome>(
          _MetadataSuccess.new,
          onError: (Object error, StackTrace stack) =>
              _MetadataFailure(error, stack),
        );
    try {
      final active = await buildRuntime<H, _ActiveRuntime<C>>(
        initHandle: () async {
          final cacheDir = await _bridge.cacheDirectory();
          if (!isCurrent()) {
            throw const CoproductInitializationCancelled();
          }
          final handle = await _bridge.initialize(
            sdkKey: sdkKey,
            userAgent: _userAgent,
            config: ffiConfigFor(config, analyticsEnabled: consent.isEnabled),
            cacheDir: cacheDir,
            transportRequest: transport.request,
            secureRead: _secureStore.read,
            secureWrite: _secureStore.write,
          );
          // Counted only once a handle exists and the build is still current,
          // so a rejected key, a failed library load, or a build a shutdown
          // already superseded never counts a session. Started here rather
          // than awaited, so it overlaps readiness
          if (isCurrent()) {
            session = StartedSession(
              _beginSession,
              onFailure: reportSessionFailure,
            );
          }
          return handle;
        },
        disposeTransport: transport.dispose,
        shutdownHandle: _bridge.shutdown,
        publishAttributes: (handle) async {
          final outcome = await metadata;
          if (!isCurrent()) {
            throw const CoproductInitializationCancelled();
          }
          if (outcome is _MetadataFailure) {
            Error.throwWithStackTrace(outcome.error, outcome.stack);
          }
          // Waits only for what remains of the shared budget. A pair that misses
          // it publishes through the same gate as a late collector field, so a
          // wedged transaction holds neither initialize nor shutdown
          final sessionAttributes =
              await session?.forBatch(
                deadline: deadline,
                clock: clock,
                cancel: cancel,
                onLate: publishLateAttributes,
              ) ??
              const <String, frb.FrbContextValue>{};
          if (!isCurrent()) {
            throw const CoproductInitializationCancelled();
          }
          // A local read, not bounded by the shared startup budget: the
          // value was already captured and persisted by an earlier
          // captureAttribution call, so there is nothing here to wait on
          final utmAttributes = toFrbAttributes(await _readUtmAttributes());
          await _bridge.setAutoPopulatedAttributes(handle, {
            ...(outcome as _MetadataSuccess).attributes,
            ...sessionAttributes,
            ...utmAttributes,
          });
          if (!isCurrent()) {
            throw const CoproductInitializationCancelled();
          }
          // Held rather than published: readiness runs concurrently with this and
          // may still fail, which would tear the runtime down around a gate that
          // was already open
          candidate = AutoUpsert(
            queue: identityQueue,
            isCurrent: isCurrent,
            send: (attributes) =>
                _bridge.setAutoPopulatedAttributes(handle, attributes),
            onError: _reportError,
          );
        },
        createRuntime: (handle) {
          final client = _createClient(
            handle,
            identityQueue,
            sdkKey,
            config,
            consent,
          );
          consent.start(
            (enabled) => _bridge.setAnalyticsEnabled(handle, enabled),
          );
          // Closing Apple's prompt returns the app to the foreground, so a
          // fresh answer takes effect at once. The answer may also have
          // changed while the core started
          final disposeTrackingResume = consent.respectsTrackingAuthorization
              ? _bindTrackingResume?.call(
                  () => unawaited(consent.refreshTracking()),
                )
              : null;
          if (consent.respectsTrackingAuthorization) {
            unawaited(consent.refreshTracking());
          }
          final scheduler = Scheduler(
            // Flag read and identify events have no screen of their own to
            // send them, so each poll also sends the events that are due
            poll: () async {
              final outcome = await _bridge.pollNow(handle);
              _bridge.flushEvents(handle);
              return outcome;
            },
            interval: config.pollInterval,
            // The core drops the interval to 2s while the held snapshot
            // belongs to a development or staging environment
            currentInterval: () =>
                _bridge.effectivePollInterval(handle, config.pollInterval),
            pollOnForeground: config.pollOnForeground,
            onError: _reportError,
            clock: _schedulerClock,
          );
          final disposePollResume = config.pollOnForeground
              ? _bindForeground(scheduler.onForeground)
              : null;
          void disposeForeground() {
            consent.stop();
            try {
              disposeTrackingResume?.call();
            } finally {
              disposePollResume?.call();
            }
          }

          // Listens from the moment the runtime starts, outside the startup
          // budget. Its writes wait for the initial batch like any late
          // result, and are dropped if the build fails
          final networkType = NetworkTypeService(
            events: _networkTypeEvents,
            upsert: batchPublished.future,
            bindResume: _bindNetworkResume,
            onUnavailable: reportHostContextUnavailable,
          );
          final runtime = CoproductRuntime(
            generation: generation,
            scheduler: scheduler,
            transport: transport,
            coreShutdown: () => _bridge.shutdown(handle),
            disposeForeground: disposeForeground,
            networkType: networkType,
            onError: _reportError,
          );
          return _ActiveRuntime<C>(client, runtime);
        },
        startRuntime: (active) => active.runtime.start(),
        shutdownRuntime: (active) => active.runtime.shutdown(),
        awaitReady: (handle) => awaitInitialReadiness(
          state: () => providerStateFromFrb(_bridge.state(handle)),
          deadline: deadline,
          clock: clock,
          cancel: cancel,
        ),
        isCurrent: isCurrent,
        onCleanupError: _reportError,
      );
      // Only now is the handle known good: publication succeeded, readiness
      // resolved, and no supersession intervened. A null candidate means
      // publication never ran, so there is nothing to amend
      batchPublished.complete(candidate);
      return active;
    } catch (error, stack) {
      if (!batchPublished.isCompleted) {
        batchPublished.complete(null);
      }
      Error.throwWithStackTrace(error, stack);
    }
  }
}

/// Surfaces an automatic attribute that was not ready when initialize returned,
/// so the shared startup budget can be tuned on real device measurements. This
/// is not a permanent absence: a provider settling later publishes through the
/// late path. Confined to debug builds by the assert, so it carries no cost and
/// no log noise in a release build
void _observeMetadata(String field, Duration elapsed, {required bool omitted}) {
  if (!omitted) return;
  assert(() {
    debugPrint(
      'coproduct: automatic attribute "$field" was not available when '
      'initialize returned, after ${elapsed.inMilliseconds}ms',
    );
    return true;
  }());
}
