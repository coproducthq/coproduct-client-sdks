import 'dart:async';

import 'attribute_value.dart';
import 'client_backend.dart';
import 'evaluation_event.dart';
import 'identity_error_translation.dart';
import 'paywall/guarded_analytics.dart';
import 'paywall/paywall_analytics.dart';
import 'provider_state.dart';
import 'rust/api.dart' as frb;

/// The production backend, a pass-through to the generated surface.
///
/// It adds no policy of its own beyond converting package-domain arguments into
/// their generated equivalents and translating generated errors into the public
/// error types. Everything else lives above the seam.
///
/// Completeness against the contract is enforced by the analyzer at this class
/// declaration, so a dropped method is a compile error here rather than a
/// missing behavior later
final class FrbBackend implements CoproductClientBackend, AnalyticsBackend {
  FrbBackend(this.handle);

  final frb.CoproductClientHandle handle;

  @override
  bool getBool(String key, {required bool defaultValue}) =>
      frb.getBool(client: handle, key: key, defaultValue: defaultValue);

  @override
  String getString(String key, {required String defaultValue}) =>
      frb.getString(client: handle, key: key, defaultValue: defaultValue);

  @override
  int getInt(String key, {required int defaultValue}) =>
      frb.getInt(client: handle, key: key, defaultValue: defaultValue);

  @override
  double getNumber(String key, {required double defaultValue}) =>
      frb.getNumber(client: handle, key: key, defaultValue: defaultValue);

  @override
  List<String> getStringList(
    String key, {
    required List<String> defaultValue,
  }) => frb.getStringList(client: handle, key: key, defaultValue: defaultValue);

  @override
  List<double> getNumberList(
    String key, {
    required List<double> defaultValue,
  }) => frb.getNumberList(client: handle, key: key, defaultValue: defaultValue);

  @override
  String getJson(String key, {required String defaultValueJson}) =>
      frb.getJson(client: handle, key: key, defaultValueJson: defaultValueJson);

  @override
  String? getOnboardingFlowGraph(String flowId) =>
      frb.getOnboardingFlowGraph(client: handle, flowId: flowId);

  @override
  ObservationHandle<bool> observeBool(String key) {
    final session = frb.observeBool(client: handle, key: key);
    return ObservationHandle<bool>(
      seed: frb.observeBoolSeed(session: session),
      events: frb.observeBoolEvents(session: session),
      cancel: () => frb.cancelBoolObservation(session: session),
    );
  }

  @override
  ObservationHandle<String> observeString(String key) {
    final session = frb.observeString(client: handle, key: key);
    return ObservationHandle<String>(
      seed: frb.observeStringSeed(session: session),
      events: frb.observeStringEvents(session: session),
      cancel: () => frb.cancelStringObservation(session: session),
    );
  }

  @override
  ObservationHandle<int> observeInt(String key) {
    final session = frb.observeInt(client: handle, key: key);
    return ObservationHandle<int>(
      seed: frb.observeIntSeed(session: session),
      events: frb.observeIntEvents(session: session),
      cancel: () => frb.cancelIntObservation(session: session),
    );
  }

  @override
  ObservationHandle<double> observeNumber(String key) {
    final session = frb.observeNumber(client: handle, key: key);
    return ObservationHandle<double>(
      seed: frb.observeNumberSeed(session: session),
      events: frb.observeNumberEvents(session: session),
      cancel: () => frb.cancelNumberObservation(session: session),
    );
  }

  @override
  ObservationHandle<String> observeJson(String key) {
    final session = frb.observeJson(client: handle, key: key);
    return ObservationHandle<String>(
      seed: frb.observeJsonSeed(session: session),
      events: frb.observeJsonEvents(session: session),
      cancel: () => frb.cancelJsonObservation(session: session),
    );
  }

  @override
  Stream<EvaluationEvent> evaluationEvents() =>
      frb.setEvaluationListener(client: handle).map(evaluationEventFromFrb);

  @override
  Future<void> identify({
    required String userId,
    required Map<String, AttributeValue> attributes,
    required bool linkAnonymous,
  }) => translateIdentityErrors(
    () => frb.identify(
      handle: handle,
      userId: userId,
      attributes: toFrbAttributes(attributes),
      linkAnonymous: linkAnonymous,
    ),
  );

  @override
  Future<void> signOut() => frb.signOut(handle: handle);

  @override
  Future<void> setContext({
    required String targetingKey,
    required Map<String, AttributeValue> attributes,
  }) => translateIdentityErrors(
    () => frb.setContext(
      handle: handle,
      targetingKey: targetingKey,
      attributes: toFrbAttributes(attributes),
    ),
  );

  @override
  Future<void> updateAttributes(Map<String, AttributeValue> attributes) =>
      frb.updateAttributes(
        handle: handle,
        attributes: toFrbAttributes(attributes),
      );

  @override
  Future<void> removeAttributes(List<String> names) =>
      frb.removeAttributes(handle: handle, names: names);

  @override
  Future<void> setAutoPopulatedAttributes(
    Map<String, AttributeValue> attributes,
  ) => frb.setAutoPopulatedAttributes(
    handle: handle,
    attributes: toFrbAttributes(attributes),
  );

  @override
  Future<void> pollNow() async {
    await frb.pollNow(client: handle);
  }

  @override
  String? get previousAnonymousId => frb.previousAnonymousId(handle: handle);

  @override
  ProviderState get state => providerStateFromFrb(frb.state(client: handle));

  @override
  void setAnalyticsEnabled(bool enabled) =>
      frb.setAnalyticsEnabled(client: handle, enabled: enabled);

  @override
  PaywallAnalytics get paywallAnalytics =>
      GuardedPaywallAnalytics(_FrbPaywallAnalytics(handle));

  @override
  FlowAnalytics get flowAnalytics =>
      GuardedFlowAnalytics(_FrbFlowAnalytics(handle));
}

// Starts a send of buffered events without waiting for it. The core logs a
// failed send and never surfaces it. The catch keeps an unexpected bridge error
// from becoming an unhandled asynchronous error, and the try keeps one thrown
// before the send starts from reaching the caller
void _flushInBackground(frb.CoproductClientHandle handle) {
  try {
    unawaited(frb.flushEvents(client: handle).catchError((Object _) {}));
  } catch (_) {}
}

final class _FrbPaywallAnalytics implements PaywallAnalytics {
  _FrbPaywallAnalytics(this._handle);

  final frb.CoproductClientHandle _handle;

  @override
  PaywallPresentation? beginPresentation({
    required String paywallId,
    required int paywallVersion,
    String? placementFlag,
  }) {
    final p = frb.beginPaywallPresentation(
      client: _handle,
      paywallId: paywallId,
      paywallVersion: paywallVersion,
      placementFlag: placementFlag,
    );
    return PaywallPresentation(
      presentationId: p.presentationId,
      paywallId: p.paywallId,
      paywallVersion: p.paywallVersion,
      placementFlag: p.placementFlag,
      variationKey: p.variationKey,
      experimentId: p.experimentId,
      entrySource: p.entrySource,
    );
  }

  @override
  void track(
    PaywallPresentation presentation,
    String eventType,
    PaywallEventDetail detail,
  ) => frb.trackPaywallEvent(
    client: _handle,
    presentation: frb.PaywallPresentation(
      presentationId: presentation.presentationId,
      paywallId: presentation.paywallId,
      paywallVersion: presentation.paywallVersion,
      placementFlag: presentation.placementFlag,
      variationKey: presentation.variationKey,
      experimentId: presentation.experimentId,
      entrySource: presentation.entrySource,
    ),
    eventType: eventType,
    detail: frb.PaywallEventDetail(
      actionId: detail.actionId,
      packageKey: detail.packageKey,
      productId: detail.productId,
      transactionId: detail.transactionId,
      purchaseResult: detail.purchaseResult,
      durationMs: detail.durationMs,
    ),
  );

  @override
  void flush() => _flushInBackground(_handle);
}

final class _FrbFlowAnalytics implements FlowAnalytics {
  _FrbFlowAnalytics(this._handle);

  final frb.CoproductClientHandle _handle;

  @override
  String? beginSession() => frb.beginFlowSession(client: _handle);

  @override
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  }) => frb.trackFlowEvent(
    client: _handle,
    eventType: eventType,
    sessionId: sessionId,
    flowId: flowId,
    screenId: screenId,
  );

  @override
  void noteFlowVersion(String flowId, int version) =>
      frb.noteFlowVersion(client: _handle, flowId: flowId, version: version);

  @override
  void notePaywallRequested(String paywallId) =>
      frb.notePaywallRequested(client: _handle, paywallId: paywallId);

  @override
  void notePlacementRead(String flagKey) =>
      frb.notePlacementRead(client: _handle, flagKey: flagKey);

  @override
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  }) => frb.trackFlowAnswers(
    client: _handle,
    flowId: flowId,
    screenId: screenId,
    screenHtml: screenHtml,
    answers: answers,
  );

  @override
  void flush() => _flushInBackground(_handle);
}
