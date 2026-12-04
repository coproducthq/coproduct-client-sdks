import 'dart:async';

import 'attribute_value.dart';
import 'evaluation_event.dart';
import 'paywall/paywall_analytics.dart';
import 'provider_state.dart';

/// One flag observation's registration, in the shape [FlagObservation] consumes.
///
/// [seed] is the value at registration, where null means the flag is
/// unavailable, and [events] carries later values in the same encoding. [cancel]
/// releases the registration and completes [events]
final class ObservationHandle<T> {
  const ObservationHandle({
    required this.seed,
    required this.events,
    required this.cancel,
  });

  final T? seed;
  final Stream<T?> events;
  final void Function() cancel;
}

/// The value source behind `CoproductClient`.
///
/// This mirrors the generated FRB surface rather than the public API, so that
/// everything above it is shared by every implementation: JSON encoding and
/// decoding, the observation machinery in `FlagObservation` and its factories,
/// and the serial ordering of identity mutations. A test therefore exercises the
/// real observation implementation rather than a substitute for it.
///
/// The contract deals only in package-domain types. Generated types never cross
/// it, so an implementation does not import the generated bindings.
///
/// This is not exported from any public library. Implementing it outside this
/// package is unsupported
abstract interface class CoproductClientBackend {
  bool getBool(String key, {required bool defaultValue});
  String getString(String key, {required String defaultValue});
  int getInt(String key, {required int defaultValue});
  double getNumber(String key, {required double defaultValue});
  List<String> getStringList(String key, {required List<String> defaultValue});
  List<double> getNumberList(String key, {required List<double> defaultValue});

  /// Takes and returns encoded JSON text, matching the generated surface.
  /// Decoding happens above this boundary
  String getJson(String key, {required String defaultValueJson});

  /// Returns the encoded JSON text for [flowId]'s onboarding flow graph in the
  /// cached snapshot, or null if absent. Decoding happens above this boundary
  String? getOnboardingFlowGraph(String flowId);

  ObservationHandle<bool> observeBool(String key);
  ObservationHandle<String> observeString(String key);
  ObservationHandle<int> observeInt(String key);
  ObservationHandle<double> observeNumber(String key);

  /// Carries encoded JSON text, decoded above this boundary by `jsonObservation`
  ObservationHandle<String> observeJson(String key);

  /// A fresh stream of every evaluation event this client reports from the
  /// point of the call onward, mirroring the generated FRB bridge's single
  /// evaluation-listener slot: starting a new stream replaces whatever was
  /// registered on it before. Used by `CoproductClient.setEvaluationListener`,
  /// which owns the subscription above this boundary
  Stream<EvaluationEvent> evaluationEvents();

  Future<void> identify({
    required String userId,
    required Map<String, AttributeValue> attributes,
    required bool linkAnonymous,
  });
  Future<void> signOut();
  Future<void> setContext({
    required String targetingKey,
    required Map<String, AttributeValue> attributes,
  });
  Future<void> updateAttributes(Map<String, AttributeValue> attributes);
  Future<void> removeAttributes(List<String> names);

  /// Merges [attributes] into the automatic layer, distinct from
  /// [updateAttributes]'s developer layer. Used to publish a capture that
  /// arrives after the initial batch, such as a live attribution capture
  Future<void> setAutoPopulatedAttributes(
    Map<String, AttributeValue> attributes,
  );

  /// Polls immediately, independent of the scheduler's own timer. The core
  /// dedupes an overlapping in-flight poll (PollOutcome.dedupedSkipped), so
  /// this is safe to call even while a scheduled poll is already in flight
  Future<void> pollNow();

  String? get previousAnonymousId;
  ProviderState get state;
}

/// Optional capability of a backend that records analytics events. A backend
/// without it is driven as if collection were off.
///
/// A separate interface rather than new members on [CoproductClientBackend],
/// so a backend written before analytics existed keeps compiling
abstract interface class AnalyticsBackend {
  /// Turns collection on or off. Turning it off discards events that were
  /// waiting to send
  void setAnalyticsEnabled(bool enabled);

  /// The seam a paywall view reports to
  PaywallAnalytics get paywallAnalytics;

  /// The seam an onboarding flow reports to
  FlowAnalytics get flowAnalytics;
}
