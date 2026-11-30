import 'dart:async';

import 'package:permission_handler/permission_handler.dart';

import 'coproduct_action.dart';
import 'coproduct_client.dart';
import 'local_progress_store.dart';
import 'models/onboarding_flow_graph.dart';
import '../paywall/paywall_analytics.dart';
import 'shell_assembler.dart';

/// A native-side decision about a WebView navigation request. Deliberately
/// not webview_flutter's own NavigationDecision type — this class stays
/// testable without importing a plugin that needs a real platform channel.
/// The public entry point (CoproductOnboardingFlow) maps this onto the real
/// one at its single call site
enum FlowNavigationDecision { prevent, navigate }

typedef EventCallback =
    Future<void> Function(
      String event,
      String screenId,
      Map<String, List<String>> answers,
    );
typedef PermissionCallback = Future<void> Function(String permission);
typedef OpenUrlCallback = Future<void> Function(String url);
typedef PaywallCallback = Future<void> Function(String paywallId);
typedef NativeOperationCallback =
    Future<Map<String, String>> Function(
      String operation,
      Map<String, String> params,
    );
typedef ResolveRequestFn =
    Future<void> Function(String requestId, Map<String, String> response);
typedef PermissionRequestFn =
    Future<Map<String, String>> Function(String permission);

// The track events the platform script sends that are reported as onboarding
// events. Any other track event reaches only the host's onEvent callback
const _reportedEvents = {
  'screen_viewed',
  'action_tapped',
  'flow_completed',
  'flow_dismissed',
};

Permission? _permissionByName(String name) {
  switch (name) {
    case 'camera':
      return Permission.camera;
    case 'microphone':
      return Permission.microphone;
    case 'notifications':
      return Permission.notification;
    case 'location':
      return Permission.location;
    case 'photos':
      return Permission.photos;
    default:
      return null;
  }
}

Future<Map<String, String>> _defaultRequestPermission(String permission) async {
  final target = _permissionByName(permission);
  if (target == null) {
    return {'status': 'error', 'message': 'Unknown permission "$permission"'};
  }
  final status = await target.request();
  return {'status': status.name};
}

/// Owns everything native does in the flow-runtime split: assembling the
/// shell, intercepting coproduct-action: navigation, persisting progress
/// before the host callback fires, and dispatching native-capability
/// actions. Deliberately does not construct or hold a WebViewController
/// itself, so this logic stays unit-testable without a real WebView
class FlowRuntime {
  final CoproductClient client;
  final LocalProgressStore progressStore;
  final String? flowId;
  final int? flowVersion;
  final EventCallback? onEvent;
  final PermissionCallback? onRequestPermission;
  final OpenUrlCallback? onOpenUrl;
  final PaywallCallback? onShowPaywall;
  final NativeOperationCallback? onNativeOperation;
  final PermissionRequestFn _requestPermission;
  ResolveRequestFn? _resolveRequest;

  /// Where the flow session's events go. Null records nothing
  final FlowAnalytics? analytics;
  final String? _sessionId;
  String? _reportedFlowId;
  bool _started = false;
  Map<String, String> _screenHtml = const {};

  FlowRuntime({
    required this.client,
    required this.progressStore,
    this.flowId,
    this.flowVersion,
    this.onEvent,
    this.onRequestPermission,
    this.onOpenUrl,
    this.onShowPaywall,
    this.onNativeOperation,
    PermissionRequestFn? requestPermission,
    this.analytics,
  }) : _requestPermission = requestPermission ?? _defaultRequestPermission,
       _sessionId = analytics?.beginSession();

  /// Wired by CoproductOnboardingFlow once its WebViewController exists, so
  /// this class never has to import webview_flutter or hold a controller
  /// itself -- same testability property buildShellHtml/handleNavigationRequest
  /// already had before this feature
  void attachResolver(ResolveRequestFn resolveRequest) {
    _resolveRequest = resolveRequest;
  }

  String buildShellHtml({
    required OnboardingFlowGraph graph,
    required String flowId,
    String initialScreenId = '',
    Map<String, List<String>> initialAnswers = const {},
    String platformScriptJs = '',
  }) {
    _reportedFlowId = flowId;
    // Noted on every load and before flow_started, so each event of the run
    // carries the version even when the snapshot does not list the flow
    final version = graph.version;
    if (version != null) analytics?.noteFlowVersion(flowId, version);
    if (!_started) {
      _started = true;
      _report('flow_started');
    }
    _screenHtml = {for (final screen in graph.screens) screen.id: screen.html};
    return ShellAssembler.assemble(
      graph: graph,
      sdkContextAttributes: client.sdkContextAttributes,
      sdkContextSegmentKeys: client.sdkContextSegmentKeys,
      initialAnswers: initialAnswers,
      initialScreenId: initialScreenId.isEmpty
          ? graph.startScreenId
          : initialScreenId,
      platformScriptJs: platformScriptJs,
    );
  }

  Future<FlowNavigationDecision> handleNavigationRequest(String url) async {
    final action = CoproductAction.parse(url);
    if (action == null) return FlowNavigationDecision.navigate;

    switch (action) {
      case TrackAction():
        if (flowId != null && flowVersion != null) {
          await progressStore.save(
            flowId: flowId!,
            version: flowVersion!,
            screenId: action.screenId,
            answers: action.answers,
          );
        }
        // Answers first, so the flush that follows the tap sends them too
        if (action.event == 'action_tapped') {
          _reportAnswers(action.screenId, action.answers);
        }
        if (_reportedEvents.contains(action.event)) {
          _report(action.event, action.screenId);
        }
        await onEvent?.call(action.event, action.screenId, action.answers);
      case RequestPermissionAction():
        await onRequestPermission?.call(action.permission);
      case OpenUrlAction():
        await onOpenUrl?.call(action.url);
      case ShowPaywallAction():
        // Noted before the host shows the paywall, so its impression records
        // that the user reached it from onboarding
        analytics?.notePaywallRequested(action.paywallId);
        await onShowPaywall?.call(action.paywallId);
      case RequestAction():
        unawaited(_handleRequestAction(action));
      case DismissAction():
      case CompleteAction():
        // dismiss/complete are reported via the track action that precedes
        // them (flow_dismissed / flow_completed) — nothing further to do here
        break;
    }

    return FlowNavigationDecision.prevent;
  }

  // Reports the flow and the screen only. The user's answers never reach
  // track
  void _report(String eventType, [String? screenId]) {
    final analytics = this.analytics;
    final sessionId = _sessionId;
    final flowId = _reportedFlowId;
    if (analytics == null || sessionId == null || flowId == null) return;
    analytics.track(
      eventType: eventType,
      sessionId: sessionId,
      flowId: flowId,
      screenId: screenId,
    );
    analytics.flush();
  }

  // Answers travel only through trackAnswers, and the core keeps only the
  // values the screen's html authors as choice options. action_tapped is the
  // one event the platform script sends when the user answers a screen
  void _reportAnswers(String screenId, Map<String, List<String>> answers) {
    final analytics = this.analytics;
    final flowId = _reportedFlowId;
    final screenHtml = _screenHtml[screenId];
    if (analytics == null || flowId == null || screenHtml == null) return;
    analytics.trackAnswers(
      flowId: flowId,
      screenId: screenId,
      screenHtml: screenHtml,
      answers: answers,
    );
  }

  Future<void> _handleRequestAction(RequestAction action) async {
    final response = await _computeRequestResponse(action);
    await _resolveRequest?.call(action.requestId, response);
  }

  // Split out from _handleRequestAction because Dart's definite-assignment
  // analysis rejects a final local reassigned across a try body and its
  // catch clause; returning from each branch sidesteps that without
  // widening `response`'s mutability.
  Future<Map<String, String>> _computeRequestResponse(
    RequestAction action,
  ) async {
    if (action.operation == 'requestPermission') {
      try {
        return await _requestPermission(action.params['permission'] ?? '');
      } catch (e) {
        return {'status': 'error', 'message': e.toString()};
      }
    }
    final handler = onNativeOperation;
    if (handler == null) {
      return {
        'status': 'error',
        'message': 'No handler registered for operation "${action.operation}"',
      };
    }
    try {
      return await handler(action.operation, action.params);
    } catch (e) {
      return {'status': 'error', 'message': e.toString()};
    }
  }
}
