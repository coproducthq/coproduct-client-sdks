import 'dart:async';
import 'dart:convert';

import '../attribute_value.dart';
import '../client_backend.dart';
import '../errors.dart';
import '../evaluation_event.dart';
import '../paywall/paywall_analytics.dart';
import '../provider_state.dart';

/// One stored flag value, tagged by the flag type the core would report.
///
/// The tag is what keeps a BOOL true distinguishable from a JSON true, so a
/// getter of the wrong type serves its caller default rather than the value.
///
/// These types are public within this library and exported from no barrel. They
/// are deliberately not underscore-private: the white-box tests import this
/// library directly and construct values no public setter can produce, such as a
/// non-finite number
sealed class StoredValue {
  const StoredValue();
}

final class StoredBool extends StoredValue {
  const StoredBool(this.value);
  final bool value;

  @override
  bool operator ==(Object other) => other is StoredBool && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

final class StoredString extends StoredValue {
  const StoredString(this.value);
  final String value;

  @override
  bool operator ==(Object other) =>
      other is StoredString && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

final class StoredNumber extends StoredValue {
  const StoredNumber(this.value);
  final double value;

  // Two NaN values count as the same stored value, so a redelivered NaN does not
  // register as a change
  @override
  bool operator ==(Object other) =>
      other is StoredNumber &&
      (other.value == value || (other.value.isNaN && value.isNaN));

  @override
  int get hashCode => value.hashCode;
}

final class StoredStringList extends StoredValue {
  const StoredStringList(this.value);
  final List<String> value;

  @override
  bool operator ==(Object other) =>
      other is StoredStringList && _listEquals(other.value, value);

  @override
  int get hashCode => Object.hashAll(value);
}

final class StoredNumberList extends StoredValue {
  const StoredNumberList(this.value);
  final List<double> value;

  // Element-wise, with NaN treated as equal to NaN, matching StoredNumber's
  // rule that a redelivered NaN does not register as a change
  @override
  bool operator ==(Object other) {
    if (other is! StoredNumberList) return false;
    if (other.value.length != value.length) return false;
    for (var i = 0; i < value.length; i++) {
      final a = other.value[i];
      final b = value[i];
      if (a != b && !(a.isNaN && b.isNaN)) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(value);
}

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Holds both encodings on purpose. [json] is the text handed across the seam,
/// matching the generated surface. [decoded] is what equality compares, because
/// the core compares a parsed JSON value rather than serialized text, so two
/// maps with the same entries in a different insertion order are not a change
final class StoredJson extends StoredValue {
  StoredJson(this.json) : decoded = jsonDecode(json);

  final String json;
  final Object? decoded;

  @override
  bool operator ==(Object other) =>
      other is StoredJson && _jsonStorageEqual(other.decoded, decoded);

  // Structural equality without a matching hash, so a StoredJson is never a
  // valid map key. Nothing here uses one as such
  @override
  int get hashCode => 0;
}

/// Structural equality for a stored JSON value, matching what the core compares.
///
/// Deliberately not `jsonValuesEqual`, which treats an int and a double of the
/// same value as one value. That is the right rule for deciding whether a
/// delivered observation changed, but it is the wrong rule for storage: the core
/// compares a parsed JSON value, and its number type distinguishes an integer
/// from a float, so replacing 1 with 1.0 is a real change that must be stored and
/// delivered.
///
/// Key order does not matter, as in the core
bool _jsonStorageEqual(Object? a, Object? b) {
  if (identical(a, b)) return true;
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (!b.containsKey(entry.key)) return false;
      if (!_jsonStorageEqual(entry.value, b[entry.key])) return false;
    }
    return true;
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_jsonStorageEqual(a[i], b[i])) return false;
    }
    return true;
  }
  // An int and a double are different JSON numbers, so compare the runtime type
  // before the value
  if (a is num && b is num) return a.runtimeType == b.runtimeType && a == b;
  return a == b;
}

/// A registered observation. Non-generic so registrations of different types
/// share one list while each keeps its own typed controller and projector
abstract interface class _Sink {
  String get key;
  bool get active;
  void deliver(StoredValue? value);
  void cancel();
}

final class _TypedSink<T> implements _Sink {
  _TypedSink(this.key, this._project);

  @override
  final String key;
  final T? Function(StoredValue?) _project;

  // Deliberately not sync: production delivery crosses the FFI onto Dart's event
  // loop, so a test pumps exactly as the real app needs a frame
  final StreamController<T?> controller = StreamController<T?>();
  bool _active = true;

  @override
  bool get active => _active;

  @override
  void deliver(StoredValue? value) {
    if (!_active) return;
    controller.add(_project(value));
  }

  /// Deactivates and closes, idempotently. Production cancellation closes the
  /// channel and completes the Dart stream, so a raw consumer waiting on done is
  /// released rather than left hanging
  @override
  void cancel() {
    if (!_active) return;
    _active = false;
    unawaited(controller.close());
  }
}

/// An in-memory value source with no native library and no network, so a widget
/// test can exercise the reactive API on the Dart VM.
///
/// It reproduces the client contract, not the evaluation engine. Identity is
/// stored and never evaluated, and no targeting rules, segments, prerequisites,
/// rollouts, or bucketing exist here
final class InMemoryBackend
    implements CoproductClientBackend, AnalyticsBackend {
  InMemoryBackend({this.anonymousId = 'test-anonymous-id'})
    : _targetingKey = anonymousId;

  final String anonymousId;

  final Map<String, StoredValue> _flags = {};
  final Map<String, String> _onboardingFlowGraphs = {};
  final List<_Sink> _sinks = [];

  ProviderState _state = ProviderState.ready;
  bool _shutdown = false;

  String _targetingKey;
  final Map<String, AttributeValue> _developerAttributes = {};
  final Map<String, AttributeValue> _autoPopulatedAttributes = {};
  String? _previousAnonymousId;

  static const _reservedNames = {'user_id', 'targetingKey'};

  bool get isShutDown => _shutdown;

  /// The last value [setAnalyticsEnabled] set. Starts on, the config default
  bool analyticsEnabled = true;
  final InMemoryPaywallAnalytics _paywallAnalytics = InMemoryPaywallAnalytics();
  final InMemoryFlowAnalytics _flowAnalytics = InMemoryFlowAnalytics();

  @override
  void setAnalyticsEnabled(bool enabled) => analyticsEnabled = enabled;

  @override
  PaywallAnalytics get paywallAnalytics => _paywallAnalytics;

  @override
  FlowAnalytics get flowAnalytics => _flowAnalytics;

  /// Live registration count. Exists so a white-box test can prove that
  /// cancellation and shutdown release their entries: without it, deleting the
  /// removal leaves a dead sink retained while every behavioral test stays
  /// green, because an inactive sink is already filtered out of delivery
  int get registrationCount => _sinks.length;

  String get targetingKey => _targetingKey;

  Map<String, AttributeValue> get developerAttributes =>
      Map<String, AttributeValue>.unmodifiable(_developerAttributes);

  /// The automatic attributes a test harness has published through
  /// [setAutoPopulatedAttributes], merged across every call
  Map<String, AttributeValue> get autoPopulatedAttributes =>
      Map<String, AttributeValue>.unmodifiable(_autoPopulatedAttributes);

  /// Applies one mutation.
  ///
  /// Mirrors the core's transition fanout: snapshot the registrations, compare
  /// the stored tagged value, and deliver only on a real change. Typed
  /// projection happens after that decision, matching the core, where the
  /// adapter projects the delivered union per requested type. So a STRING flag
  /// moving from one value to another delivers null to a bool observation
  void set(String key, StoredValue? next) {
    if (_shutdown) {
      throw StateError('This harness has been shut down');
    }
    final previous = _flags[key];
    if (previous == next) return;

    final targets = _sinks.where((s) => s.key == key && s.active).toList();

    if (next == null) {
      _flags.remove(key);
    } else {
      _flags[key] = next;
    }

    for (final sink in targets) {
      sink.deliver(next);
    }
  }

  /// Sets or clears (with a null [graphJson]) the onboarding flow graph a test
  /// wants [flowId] to resolve to, matching how a real snapshot's
  /// `onboardingFlows` section is looked up by [getOnboardingFlowGraph]
  void setOnboardingFlowGraph(String flowId, String? graphJson) {
    if (_shutdown) {
      throw StateError('This harness has been shut down');
    }
    if (graphJson == null) {
      _onboardingFlowGraphs.remove(flowId);
    } else {
      _onboardingFlowGraphs[flowId] = graphJson;
    }
  }

  void setProviderState(ProviderState state) {
    if (_shutdown) {
      throw StateError('This harness has been shut down');
    }
    _state = state;
  }

  Future<void> shutdown() async {
    if (_shutdown) return;
    _shutdown = true;
    for (final sink in List<_Sink>.of(_sinks)) {
      sink.cancel();
    }
    _sinks.clear();
  }

  static bool? projectBool(StoredValue? v) => v is StoredBool ? v.value : null;

  static String? projectString(StoredValue? v) =>
      v is StoredString ? v.value : null;

  static double? projectNumber(StoredValue? v) =>
      v is StoredNumber ? v.value : null;

  static String? projectJson(StoredValue? v) => v is StoredJson ? v.json : null;

  static List<String>? projectStringList(StoredValue? v) =>
      v is StoredStringList ? v.value : null;

  static List<double>? projectNumberList(StoredValue? v) =>
      v is StoredNumberList ? v.value : null;

  /// Reproduces the native NUMBER to integer projection: truncate toward zero,
  /// accept the signed 64-bit lower bound, reject at or above 2^63, and reject a
  /// non-finite value as unavailable
  static int? projectInt(StoredValue? v) {
    if (v is! StoredNumber) return null;
    final value = v.value;
    if (!value.isFinite) return null;
    if (value >= 9223372036854775808.0 || value < -9223372036854775808.0) {
      return null;
    }
    return value.truncate();
  }

  @override
  bool getBool(String key, {required bool defaultValue}) =>
      _shutdown ? defaultValue : projectBool(_flags[key]) ?? defaultValue;

  @override
  String getString(String key, {required String defaultValue}) =>
      _shutdown ? defaultValue : projectString(_flags[key]) ?? defaultValue;

  @override
  int getInt(String key, {required int defaultValue}) =>
      _shutdown ? defaultValue : projectInt(_flags[key]) ?? defaultValue;

  @override
  double getNumber(String key, {required double defaultValue}) =>
      _shutdown ? defaultValue : projectNumber(_flags[key]) ?? defaultValue;

  @override
  List<String> getStringList(
    String key, {
    required List<String> defaultValue,
  }) =>
      _shutdown ? defaultValue : projectStringList(_flags[key]) ?? defaultValue;

  @override
  List<double> getNumberList(
    String key, {
    required List<double> defaultValue,
  }) =>
      _shutdown ? defaultValue : projectNumberList(_flags[key]) ?? defaultValue;

  @override
  String getJson(String key, {required String defaultValueJson}) => _shutdown
      ? defaultValueJson
      : projectJson(_flags[key]) ?? defaultValueJson;

  @override
  String? getOnboardingFlowGraph(String flowId) =>
      _shutdown ? null : _onboardingFlowGraphs[flowId];

  ObservationHandle<T> _observe<T>(
    String key,
    T? Function(StoredValue?) project,
  ) {
    if (_shutdown) {
      // Mirrors the core's pre-cancelled session: a null seed resolves to the
      // caller default, the stream is already closed, and nothing is retained
      final closed = StreamController<T?>()..close();
      return ObservationHandle<T>(
        seed: null,
        events: closed.stream,
        cancel: () {},
      );
    }
    final sink = _TypedSink<T>(key, project);
    _sinks.add(sink);
    return ObservationHandle<T>(
      seed: project(_flags[key]),
      events: sink.controller.stream,
      cancel: () {
        sink.cancel();
        _sinks.remove(sink);
      },
    );
  }

  @override
  ObservationHandle<bool> observeBool(String key) => _observe(key, projectBool);

  @override
  ObservationHandle<String> observeString(String key) =>
      _observe(key, projectString);

  @override
  ObservationHandle<int> observeInt(String key) => _observe(key, projectInt);

  @override
  ObservationHandle<double> observeNumber(String key) =>
      _observe(key, projectNumber);

  @override
  ObservationHandle<String> observeJson(String key) =>
      _observe(key, projectJson);

  // This harness has no evaluation engine, so it reports no flag reads as
  // analytics-style events -- there is nothing here for a test built on it to
  // listen for. A test that needs evaluation events exercises `FrbBackend`
  // directly instead
  @override
  Stream<EvaluationEvent> evaluationEvents() => const Stream.empty();

  Map<String, AttributeValue> _withoutReserved(
    Map<String, AttributeValue> attributes,
  ) => Map<String, AttributeValue>.fromEntries(
    attributes.entries.where((e) => !_reservedNames.contains(e.key)),
  );

  @override
  Future<void> identify({
    required String userId,
    required Map<String, AttributeValue> attributes,
    required bool linkAnonymous,
  }) async {
    // Shutdown is checked before validation, matching the core, where the commit
    // is rejected on a shut-down client before the mutation closure that
    // validates the key ever runs. An empty key after shutdown is therefore a
    // silent success, not an error
    if (_shutdown) return;
    if (userId.isEmpty) {
      throw const InvalidTargetingKey();
    }
    // Captures the original anonymous id, not the current targeting key, so it
    // stays a stable link back to the pre-login session rather than tracking the
    // most recently identified user
    if (linkAnonymous) {
      _previousAnonymousId ??= anonymousId;
    } else {
      _previousAnonymousId = null;
    }
    _targetingKey = userId;
    _developerAttributes
      ..clear()
      ..addAll(_withoutReserved(attributes));
  }

  @override
  Future<void> setContext({
    required String targetingKey,
    required Map<String, AttributeValue> attributes,
  }) async {
    if (_shutdown) return;
    if (targetingKey.isEmpty) {
      throw const InvalidTargetingKey();
    }
    _targetingKey = targetingKey;
    _developerAttributes
      ..clear()
      ..addAll(_withoutReserved(attributes));
  }

  @override
  Future<void> updateAttributes(Map<String, AttributeValue> attributes) async {
    if (_shutdown) return;
    _developerAttributes.addAll(_withoutReserved(attributes));
  }

  @override
  Future<void> removeAttributes(List<String> names) async {
    if (_shutdown) return;
    for (final name in names) {
      _developerAttributes.remove(name);
    }
  }

  @override
  Future<void> setAutoPopulatedAttributes(
    Map<String, AttributeValue> attributes,
  ) async {
    if (_shutdown) return;
    _autoPopulatedAttributes.addAll(attributes);
  }

  @override
  Future<void> signOut() async {
    if (_shutdown) return;
    _targetingKey = anonymousId;
    _previousAnonymousId = null;
    _developerAttributes.clear();
  }

  @override
  String? get previousAnonymousId => _previousAnonymousId;

  @override
  ProviderState get state => _state;

  int pollNowCallCount = 0;

  // No real network to poll -- this double has no separate "cached" vs
  // "live" state to reconcile, so there's nothing for a poll to do beyond
  // recording that it happened, for a test to assert on
  @override
  Future<void> pollNow() async {
    pollNowCallCount++;
  }
}

/// Records paywall events instead of sending them
final class InMemoryPaywallAnalytics implements PaywallAnalytics {
  final List<({String type, PaywallEventDetail detail})> events = [];
  int _presentations = 0;

  @override
  PaywallPresentation? beginPresentation({
    required String paywallId,
    required int paywallVersion,
    String? placementFlag,
  }) => PaywallPresentation(
    presentationId: 'presentation-${++_presentations}',
    paywallId: paywallId,
    paywallVersion: paywallVersion,
    placementFlag: placementFlag,
    variationKey: 'default',
    entrySource: 'placement',
  );

  @override
  void track(
    PaywallPresentation presentation,
    String eventType,
    PaywallEventDetail detail,
  ) => events.add((type: eventType, detail: detail));

  @override
  void flush() {}
}

/// Records onboarding events instead of sending them
final class InMemoryFlowAnalytics implements FlowAnalytics {
  final List<String> events = [];

  @override
  String? beginSession() => 'session';

  @override
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  }) => events.add(eventType);

  @override
  void noteFlowVersion(String flowId, int version) {}

  @override
  void notePaywallRequested(String paywallId) {}

  @override
  void notePlacementRead(String flagKey) {}

  @override
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  }) => events.add('answer_selected');

  @override
  void flush() {}
}
