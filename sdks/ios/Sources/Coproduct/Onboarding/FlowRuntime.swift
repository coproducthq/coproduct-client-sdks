import Foundation

/// Whether a `coproduct-action:` navigation should be swallowed (a
/// recognized action, already dispatched) or allowed to proceed as real
/// navigation (anything else). A separate type from paywall's own
/// decision enum, not shared, so the two modules stay independently
/// testable and excisable.
enum FlowNavigationDecision: Equatable, Sendable {
    case prevent
    case navigate
}

/// The track events the platform script sends that are reported as onboarding
/// events. Any other track event reaches only the host's `onEvent` callback.
private let reportedEvents: Set<String> = ["screen_viewed", "action_tapped", "flow_completed", "flow_dismissed"]

/// Owns everything native does in the flow-runtime split: assembling the
/// shell, intercepting `coproduct-action:` navigation, persisting progress
/// before the host callback fires, and dispatching native-capability
/// actions. Deliberately does not construct or hold a WebView instance
/// itself, so this logic stays unit-testable without a real WebView.
final class FlowRuntime: @unchecked Sendable {
    private let client: CoproductClient
    private let progressStore: LocalProgressStore
    private let flowId: String?
    private let flowVersion: Int?
    private let onEvent: (@Sendable (String, String, [String: [String]]) async -> Void)?
    private let onRequestPermission: (@Sendable (String) async -> Void)?
    private let onOpenUrl: (@Sendable (String) async -> Void)?
    private let onShowPaywall: (@Sendable (String) async -> Void)?
    private let onNativeOperation: (@Sendable (String, [String: String]) async throws -> [String: String])?
    private let requestPermissionFn: PermissionRequestFn
    private var resolveRequestFn: (@Sendable (String, [String: String]) async -> Void)?

    /// Where the flow session's events go. `nil` records nothing.
    private let analytics: GuardedFlowAnalytics?
    private let sessionId: String?

    // Guards the reporting state below. Navigation callbacks and shell
    // builds can arrive on different threads, and no critical section awaits.
    private let lock = NSLock()
    private var reportedFlowId: String?
    private var started = false
    private var screenHtml: [String: String] = [:]
    // The values last reported for each question, so an answer is reported
    // once and again only when the user changes it
    private var reportedAnswers: [String: [String]] = [:]
    // Whether the flow document's version was noted. The core records an
    // answer only when it knows the flow version
    private var versionNoted = false
    // Answers handed over before the version was noted, by question, with the
    // screen they were given on. They stay pending, so the first event after
    // the version is noted reports them again
    private var pendingAnswers: [String: (screenId: String, values: [String])] = [:]
    // The screen the user is on, from the latest screen_viewed
    private var currentScreenId = ""

    init(
        client: CoproductClient,
        progressStore: LocalProgressStore,
        flowId: String?,
        flowVersion: Int?,
        onEvent: (@Sendable (String, String, [String: [String]]) async -> Void)? = nil,
        onRequestPermission: (@Sendable (String) async -> Void)? = nil,
        onOpenUrl: (@Sendable (String) async -> Void)? = nil,
        onShowPaywall: (@Sendable (String) async -> Void)? = nil,
        onNativeOperation: (@Sendable (String, [String: String]) async throws -> [String: String])? = nil,
        requestPermission: @escaping PermissionRequestFn = PermissionBridge.requestPermission,
        analytics: FlowAnalytics? = nil
    ) {
        self.client = client
        self.progressStore = progressStore
        self.flowId = flowId
        self.flowVersion = flowVersion
        self.onEvent = onEvent
        self.onRequestPermission = onRequestPermission
        self.onOpenUrl = onOpenUrl
        self.onShowPaywall = onShowPaywall
        self.onNativeOperation = onNativeOperation
        self.requestPermissionFn = requestPermission
        let guardedAnalytics = analytics.map { GuardedFlowAnalytics($0) }
        self.analytics = guardedAnalytics
        self.sessionId = guardedAnalytics?.beginSession()
    }

    /// Wired by `CoproductOnboardingFlow` once its WebView exists, so this
    /// class never has to import WebKit or hold a reference itself.
    func attachResolver(_ resolveRequest: @escaping @Sendable (String, [String: String]) async -> Void) {
        resolveRequestFn = resolveRequest
    }

    func buildShellHtml(
        graph: OnboardingFlowGraph,
        flowId: String,
        initialScreenId: String?,
        initialAnswers: [String: [String]],
        platformScriptJs: String
    ) -> String {
        let resolvedInitialScreenId = (initialScreenId?.isEmpty == false) ? initialScreenId! : graph.startScreenId
        beginReporting(graph: graph, flowId: flowId, initialScreenId: resolvedInitialScreenId, initialAnswers: initialAnswers)
        return ShellAssembler.assemble(
            graph: graph,
            sdkContextAttributes: client.sdkContextAttributes,
            sdkContextSegmentKeys: client.sdkContextSegmentKeys,
            initialAnswers: initialAnswers,
            initialScreenId: resolvedInitialScreenId,
            platformScriptJs: platformScriptJs
        )
    }

    func handleNavigationRequest(_ url: String) async -> FlowNavigationDecision {
        guard let action = parseCoproductAction(url) else { return .navigate }

        switch action {
        case let .track(event, screenId, answers):
            if let flowId, let flowVersion {
                progressStore.save(flowId: flowId, version: flowVersion, screenId: screenId, answers: answers)
            }
            // Answers first, so the flush that follows the event sends them too
            if reportedEvents.contains(event) {
                reportNewAnswers(event: event, screenId: screenId, answers: answers)
                report(event, screenId: screenId)
            }
            await onEvent?(event, screenId, answers)
        case let .requestPermission(permission):
            await onRequestPermission?(permission)
        case let .openUrl(url):
            await onOpenUrl?(url)
        case let .showPaywall(paywallId):
            // Noted before the host shows the paywall, so its impression
            // records that the user reached it from onboarding
            analytics?.notePaywallRequested(paywallId: paywallId)
            await onShowPaywall?(paywallId)
        case .request:
            // Deliberately not awaited: the decision below must return
            // immediately without waiting for a slow native operation or
            // permission prompt to resolve.
            Task { await self.handleRequestAction(action) }
        case .dismiss, .complete:
            // The track call for flow_dismissed/flow_completed that
            // precedes these already reported the event.
            break
        }

        return .prevent
    }

    /// Notes the flow version on every load and before `flow_started`, so each
    /// event of the run carries it even when the snapshot does not list the
    /// flow. Reports `flow_started` once.
    private func beginReporting(graph: OnboardingFlowGraph, flowId: String, initialScreenId: String, initialAnswers: [String: [String]]) {
        let shouldStart: Bool = lock.withLock {
            reportedFlowId = flowId
            if let version = graph.version {
                analytics?.noteFlowVersion(flowId: flowId, version: version)
                versionNoted = true
            }
            screenHtml = Dictionary(graph.screens.map { ($0.id, $0.html) }, uniquingKeysWith: { _, last in last })
            guard !started else { return false }
            started = true
            // A resumed flow restores answers an earlier run already reported
            reportedAnswers.merge(initialAnswers) { _, new in new }
            currentScreenId = initialScreenId
            return true
        }
        if shouldStart { report("flow_started", screenId: nil) }
    }

    /// Reports the flow and the screen only. The user's answers never reach
    /// `track`.
    private func report(_ eventType: String, screenId: String?) {
        let flowId = lock.withLock { reportedFlowId }
        guard let analytics, let sessionId, let flowId else { return }
        analytics.track(eventType: eventType, sessionId: sessionId, flowId: flowId, screenId: screenId)
        analytics.flush()
    }

    /// Every track event carries the whole flow's answers so far. The script
    /// reports a tap and the next screen_viewed in one go, and on iOS the
    /// WebView delivers only the last of the two, so any of the four events
    /// can be the first to carry a new answer. Each event reports only the
    /// questions whose values changed since the last report, for the screen
    /// they were answered on: the tapped screen, the screen the user just
    /// left, or the screen the flow ends on.
    private func reportNewAnswers(event: String, screenId: String, answers: [String: [String]]) {
        lock.withLock {
            let answeredOn: String
            if event == "screen_viewed" {
                answeredOn = currentScreenId.isEmpty ? screenId : currentScreenId
                currentScreenId = screenId
            } else if event == "action_tapped" || !screenId.isEmpty {
                answeredOn = screenId
            } else {
                answeredOn = currentScreenId
            }

            if versionNoted { reportPendingAnswers() }

            let changed = answers.filter { key, values in
                reportedAnswers[key] != values && pendingAnswers[key]?.values != values
            }
            guard !changed.isEmpty else { return }
            reportAnswers(screenId: answeredOn, answers: changed)
            if versionNoted {
                reportedAnswers.merge(changed) { _, new in new }
            } else {
                for (key, values) in changed {
                    pendingAnswers[key] = (screenId: answeredOn, values: values)
                }
            }
        }
    }

    /// Reports the pending answers again, each for the screen it was given
    /// on, now that the core knows the flow version. Caller holds `lock`.
    private func reportPendingAnswers() {
        guard !pendingAnswers.isEmpty else { return }
        var byScreen: [String: [String: [String]]] = [:]
        for (key, pending) in pendingAnswers {
            byScreen[pending.screenId, default: [:]][key] = pending.values
        }
        pendingAnswers.removeAll()
        for (screenId, answers) in byScreen {
            reportAnswers(screenId: screenId, answers: answers)
            reportedAnswers.merge(answers) { _, new in new }
        }
    }

    /// Answers travel only through `trackAnswers`, and the core keeps only the
    /// values the screen's html authors as choice options. Caller holds `lock`.
    private func reportAnswers(screenId: String, answers: [String: [String]]) {
        guard let analytics, let flowId = reportedFlowId, let html = screenHtml[screenId] else { return }
        analytics.trackAnswers(flowId: flowId, screenId: screenId, screenHtml: html, answers: answers)
    }

    private func handleRequestAction(_ action: CoproductAction) async {
        guard case let .request(operation, requestId, params) = action else { return }
        let response = await computeRequestResponse(operation: operation, params: params)
        await resolveRequestFn?(requestId, response)
    }

    private func computeRequestResponse(operation: String, params: [String: String]) async -> [String: String] {
        if operation == "requestPermission" {
            do {
                return try await requestPermissionFn(params["permission"] ?? "")
            } catch {
                return ["status": "error", "message": "\(error)"]
            }
        }
        guard let handler = onNativeOperation else {
            return ["status": "error", "message": "No handler registered for operation \"\(operation)\""]
        }
        do {
            return try await handler(operation, params)
        } catch {
            return ["status": "error", "message": "\(error)"]
        }
    }
}
