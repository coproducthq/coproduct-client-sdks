// The seams the paywall and onboarding runtimes report analytics through. This
// library has no import of the generated bindings, so a runtime under test
// never loads the native library

/// A paywall shown to the user, kept for the life of the view. The tags also
/// ride on the purchase request
final class PaywallPresentation {
  const PaywallPresentation({
    required this.presentationId,
    required this.paywallId,
    required this.paywallVersion,
    this.placementFlag,
    required this.variationKey,
    this.experimentId,
    required this.entrySource,
  });

  final String presentationId;
  final String paywallId;
  final int paywallVersion;
  final String? placementFlag;
  final String variationKey;
  final String? experimentId;
  final String entrySource;
}

/// What one paywall event adds to the presentation it belongs to
final class PaywallEventDetail {
  const PaywallEventDetail({
    this.actionId,
    this.packageKey,
    this.productId,
    this.transactionId,
    this.purchaseResult,
    this.durationMs,
  });

  final String? actionId;
  final String? packageKey;
  final String? productId;
  final String? transactionId;
  final String? purchaseResult;
  final int? durationMs;
}

/// What a paywall session reports to. A seam so PaywallRuntime stays
/// unit-testable against a fake
abstract interface class PaywallAnalytics {
  /// Records the paywall impression and returns the presentation later events
  /// carry, or null when nothing is recorded
  PaywallPresentation? beginPresentation({
    required String paywallId,
    required int paywallVersion,
    String? placementFlag,
  });

  /// Records [eventType] on [presentation]
  void track(
    PaywallPresentation presentation,
    String eventType,
    PaywallEventDetail detail,
  );

  /// Sends buffered events in the background. Never throws
  void flush();
}

/// What an onboarding flow session reports to. A seam so FlowRuntime stays
/// unit-testable against a fake
abstract interface class FlowAnalytics {
  /// Starts a flow session and returns its id, or null when nothing is
  /// recorded
  String? beginSession();

  /// Records [eventType] for the session. Never carries the user's answers
  void track({
    required String eventType,
    required String sessionId,
    String? flowId,
    String? screenId,
  });

  /// Notes the [version] read from [flowId]'s own document, so the flow's
  /// events carry it when the snapshot does not list the flow
  void noteFlowVersion(String flowId, int version);

  /// Notes that the flow asked to show [paywallId], so the paywall's events
  /// record that the user reached it from onboarding
  void notePaywallRequested(String paywallId);

  /// Notes that the flow was read from the placement flag [flagKey], so the
  /// variation it served is logged as an assignment and carried on answers
  void notePlacementRead(String flagKey);

  /// Records the choices the user selected on a screen. Only values that
  /// [screenHtml] authors as choice options are sent, and never with an
  /// identity
  void trackAnswers({
    required String flowId,
    required String screenId,
    required String screenHtml,
    required Map<String, List<String>> answers,
  });

  /// Sends buffered events in the background. Never throws
  void flush();
}
