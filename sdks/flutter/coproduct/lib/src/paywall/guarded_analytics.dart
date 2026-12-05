import 'package:flutter/foundation.dart';

import 'paywall_analytics.dart';

/// Wraps the analytics seams so a failure while recording an event never
/// reaches the host app. A purchase, restore, dismiss or screen change must
/// finish whether or not analytics works.

void _logDefault(String message) => debugPrint('coproduct: $message');

// Runs [body] and returns its result, or [fallback] after logging once when it
// throws, synchronously or not
T _guard<T>(
  void Function(String message)? onError,
  String call,
  T Function() body,
  T fallback,
) {
  try {
    return body();
  } catch (error) {
    (onError ?? _logDefault)('analytics $call failed and was ignored: $error');
    return fallback;
  }
}

/// A paywall analytics seam that swallows every failure of [_inner]. A failed
/// impression yields no presentation, and every other call becomes a no-op
final class GuardedPaywallAnalytics implements PaywallAnalytics {
  GuardedPaywallAnalytics(this._inner, {void Function(String message)? onError})
    : _onError = onError;

  final PaywallAnalytics _inner;
  final void Function(String message)? _onError;

  @override
  PaywallPresentation? beginPresentation({
    required String paywallId,
    required int paywallVersion,
    String? placementFlag,
  }) => _guard(
    _onError,
    'beginPresentation',
    () => _inner.beginPresentation(
      paywallId: paywallId,
      paywallVersion: paywallVersion,
      placementFlag: placementFlag,
    ),
    null,
  );

  @override
  void track(
    PaywallPresentation presentation,
    String eventType,
    PaywallEventDetail detail,
  ) => _guard(
    _onError,
    'track',
    () => _inner.track(presentation, eventType, detail),
    null,
  );

  @override
  void flush() => _guard(_onError, 'flush', _inner.flush, null);
}

/// A flow analytics seam that swallows every failure of [_inner]. A failed
/// session yields no session id, and every other call becomes a no-op
final class GuardedFlowAnalytics implements FlowAnalytics {
  GuardedFlowAnalytics(this._inner, {void Function(String message)? onError})
    : _onError = onError;

  final FlowAnalytics _inner;
  final void Function(String message)? _onError;

  @override
  String? beginSession() =>
      _guard(_onError, 'beginSession', _inner.beginSession, null);

  @override
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  }) => _guard(
    _onError,
    'track',
    () => _inner.track(
      eventType: eventType,
      sessionId: sessionId,
      flowId: flowId,
      screenId: screenId,
    ),
    null,
  );

  @override
  void noteFlowVersion(String flowId, int version) => _guard(
    _onError,
    'noteFlowVersion',
    () => _inner.noteFlowVersion(flowId, version),
    null,
  );

  @override
  void notePaywallRequested(String paywallId) => _guard(
    _onError,
    'notePaywallRequested',
    () => _inner.notePaywallRequested(paywallId),
    null,
  );

  @override
  void notePlacementRead(String flagKey) => _guard(
    _onError,
    'notePlacementRead',
    () => _inner.notePlacementRead(flagKey),
    null,
  );

  @override
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  }) => _guard(
    _onError,
    'trackAnswers',
    () => _inner.trackAnswers(
      flowId: flowId,
      screenId: screenId,
      screenHtml: screenHtml,
      answers: answers,
    ),
    null,
  );

  @override
  void flush() => _guard(_onError, 'flush', _inner.flush, null);
}
