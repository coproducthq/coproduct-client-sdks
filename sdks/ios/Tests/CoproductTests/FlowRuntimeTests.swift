import XCTest
@testable import Coproduct

private final class FakeCoproductClient: CoproductClient, @unchecked Sendable {
    var stringFlags: [String: String] = [:]
    var fetchResult: OnboardingFlowGraph?
    var refreshCalled = false
    var sdkContextAttributes: [String: AttributeValue] = [:]
    var sdkContextSegmentKeys: Set<String> = []

    func resolveStringFlag(_ flagKey: String) -> String? { stringFlags[flagKey] }
    func fetchOnboardingFlow(_: String) async -> OnboardingFlowGraph? { fetchResult }
    func refresh() async { refreshCalled = true }
}

/// Suspends callers of `wait()` until `open()` is called, used to prove
/// the `request` action's dispatch is fire-and-forget: `open()` is never
/// called before asserting on `handleNavigationRequest`'s return value.
private actor Gate {
    private var isOpen = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

final class FlowRuntimeTests: XCTestCase {
    private func makeGraph() -> OnboardingFlowGraph {
        OnboardingFlowGraph(startScreenId: "s1", screens: [Screen(id: "s1", html: "", transitions: [], defaultNext: .complete, onLoad: nil)])
    }

    override func tearDown() {
        PermissionBridge.requestPermissionOverrideForTesting = nil
        super.tearDown()
    }

    func testNonActionUrlNavigates() async {
        let runtime = FlowRuntime(client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!), flowId: nil, flowVersion: nil)
        let decision = await runtime.handleNavigationRequest("https://example.com")
        XCTAssertEqual(decision, .navigate)
    }

    func testTrackSavesProgressBeforeCallingOnEventThenReturnsPrevent() async {
        let store = LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!)
        var order: [String] = []
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: store, flowId: "f1", flowVersion: 3,
            onEvent: { _, _, _ in order.append("onEvent") }
        )
        XCTAssertNil(store.load(flowId: "f1"))
        let decision = await runtime.handleNavigationRequest("coproduct-action:track?event=screen_viewed&screenId=s2")
        XCTAssertEqual(decision, .prevent)
        // The saved progress must exist by the time onEvent is observed to
        // have run -- proving save-before-callback ordering, not just that
        // both eventually happened.
        XCTAssertEqual(store.load(flowId: "f1")?.screenId, "s2")
        XCTAssertEqual(order, ["onEvent"])
    }

    func testTrackWithoutFlowIdOrVersionSkipsPersistence() async {
        let store = LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!)
        let runtime = FlowRuntime(client: FakeCoproductClient(), progressStore: store, flowId: nil, flowVersion: nil)
        _ = await runtime.handleNavigationRequest("coproduct-action:track?event=flow_dismissed&screenId=s1")
        XCTAssertNil(store.load(flowId: "f1"))
    }

    func testRequestPermissionActionCallsCallback() async {
        var receivedPermission: String?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil, onRequestPermission: { receivedPermission = $0 }
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:requestPermission?permission=camera")
        XCTAssertEqual(receivedPermission, "camera")
    }

    func testOpenUrlActionCallsCallback() async {
        var receivedUrl: String?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil, onOpenUrl: { receivedUrl = $0 }
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:openUrl?url=https%3A%2F%2Fexample.com")
        XCTAssertEqual(receivedUrl, "https://example.com")
    }

    func testShowPaywallActionCallsCallback() async {
        var receivedPaywallId: String?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil, onShowPaywall: { receivedPaywallId = $0 }
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:showPaywall?paywallId=pw_1")
        XCTAssertEqual(receivedPaywallId, "pw_1")
    }

    func testDismissAndCompleteAreNoOpsReturningPrevent() async {
        let runtime = FlowRuntime(client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!), flowId: nil, flowVersion: nil)
        let dismissDecision = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        XCTAssertEqual(dismissDecision, .prevent)
        let completeDecision = await runtime.handleNavigationRequest("coproduct-action:complete")
        XCTAssertEqual(completeDecision, .prevent)
    }

    func testRequestActionIsFireAndForgetAndLaterResolvesThroughCallback() async {
        let gate = Gate()
        var resolved: (requestId: String, response: [String: String])?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil,
            onNativeOperation: { operation, params in
                await gate.wait()
                return ["status": "ok", "echoedOperation": operation, "echoedParam": params["foo"] ?? ""]
            }
        )
        runtime.attachResolver { requestId, response in resolved = (requestId, response) }

        let decision = await runtime.handleNavigationRequest(
            "coproduct-action:request?operation=fetchUser&requestId=r1&param_foo=bar"
        )
        // The gate is still closed here -- handleNavigationRequest returned
        // .prevent without waiting for the native operation to resolve.
        XCTAssertEqual(decision, .prevent)
        XCTAssertNil(resolved)

        await gate.open()
        // Give the detached Task a turn to run to completion.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(resolved?.requestId, "r1")
        XCTAssertEqual(resolved?.response["status"], "ok")
        XCTAssertEqual(resolved?.response["echoedOperation"], "fetchUser")
        XCTAssertEqual(resolved?.response["echoedParam"], "bar")
    }

    func testRequestActionWithRequestPermissionOperationRoutesThroughPermissionBridge() async {
        PermissionBridge.requestPermissionOverrideForTesting = { permission in ["status": "granted", "echoed": permission] }
        var resolved: [String: String]?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil
        )
        runtime.attachResolver { _, response in resolved = response }
        _ = await runtime.handleNavigationRequest(
            "coproduct-action:request?operation=requestPermission&requestId=r1&param_permission=camera"
        )
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(resolved?["status"], "granted")
        XCTAssertEqual(resolved?["echoed"], "camera")
    }

    func testRequestActionWithNoHandlerRegisteredResolvesErrorStatus() async {
        var resolved: [String: String]?
        let runtime = FlowRuntime(client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!), flowId: nil, flowVersion: nil)
        runtime.attachResolver { _, response in resolved = response }
        _ = await runtime.handleNavigationRequest("coproduct-action:request?operation=fetchUser&requestId=r1")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(resolved?["status"], "error")
        XCTAssertEqual(resolved?["message"], "No handler registered for operation \"fetchUser\"")
    }

    func testRequestActionHandlerThrowingResolvesErrorStatus() async {
        struct HandlerFailure: Error, CustomStringConvertible { var description: String { "boom" } }
        var resolved: [String: String]?
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!),
            flowId: nil, flowVersion: nil, onNativeOperation: { _, _ in throw HandlerFailure() }
        )
        runtime.attachResolver { _, response in resolved = response }
        _ = await runtime.handleNavigationRequest("coproduct-action:request?operation=fetchUser&requestId=r1")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(resolved?["status"], "error")
    }

    func testBuildShellHtmlFallsBackToGraphStartScreenIdWhenNoInitialScreenGiven() {
        let client = FakeCoproductClient()
        let runtime = FlowRuntime(client: client, progressStore: LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!), flowId: nil, flowVersion: nil)
        let html = runtime.buildShellHtml(graph: makeGraph(), flowId: "f1", initialScreenId: nil, initialAnswers: [:], platformScriptJs: "")
        XCTAssertTrue(html.contains(#""initialScreenId":"s1""#))
    }

    // MARK: analytics

    private func makeStore() -> LocalProgressStore {
        LocalProgressStore(defaults: UserDefaults(suiteName: "frt.\(UUID())")!)
    }

    private func makeGraph(version: Int?) -> OnboardingFlowGraph {
        OnboardingFlowGraph(
            startScreenId: "s1",
            screens: [
                Screen(id: "s1", html: "<p>one</p>", transitions: [], defaultNext: .screen(screenId: "s2"), onLoad: nil),
                Screen(id: "s2", html: "<p>two</p>", transitions: [], defaultNext: .complete, onLoad: nil),
            ],
            version: version
        )
    }

    private func makeRuntime(_ analytics: FlowAnalytics?) -> FlowRuntime {
        FlowRuntime(client: FakeCoproductClient(), progressStore: makeStore(), flowId: nil, flowVersion: nil, analytics: analytics)
    }

    private func build(_ runtime: FlowRuntime, version: Int? = 3) {
        _ = runtime.buildShellHtml(graph: makeGraph(version: version), flowId: "f1", initialScreenId: nil, initialAnswers: [:], platformScriptJs: "")
    }

    private func answerUrl(event: String, screenId: String, answers: String) -> String {
        let encoded = answers.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? answers
        return "coproduct-action:track?event=\(event)&screenId=\(screenId)&answers=\(encoded)"
    }

    func testBeginsSessionInInitAndNotesVersionBeforeFlowStarted() {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        XCTAssertEqual(analytics.calls, [.beginSession])
        build(runtime, version: 3)
        XCTAssertEqual(analytics.calls, [
            .beginSession,
            .noteFlowVersion(flowId: "f1", version: 3),
            .track(eventType: "flow_started", sessionId: "sess-1", flowId: "f1", screenId: nil),
            .flush,
        ])
    }

    func testFlowStartedReportsOncePerRuntimeEvenWhenShellRebuilt() {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        build(runtime)
        XCTAssertEqual(analytics.tracked.map(\.eventType), ["flow_started"])
        let versions = analytics.calls.filter { if case .noteFlowVersion = $0 { true } else { false } }
        XCTAssertEqual(versions.count, 2)
    }

    func testNoVersionNotedWhenGraphHasNone() {
        let analytics = RecordingFlowAnalytics()
        build(makeRuntime(analytics), version: nil)
        XCTAssertFalse(analytics.calls.contains { if case .noteFlowVersion = $0 { true } else { false } })
    }

    func testNothingReportedWhenSessionCannotBegin() async {
        let analytics = RecordingFlowAnalytics()
        analytics.sessionId = nil
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest("coproduct-action:track?event=screen_viewed&screenId=s1")
        XCTAssertTrue(analytics.tracked.isEmpty)
    }

    func testReportedEventsTrackedAndOtherEventsOnlyReachHostCallback() async {
        let analytics = RecordingFlowAnalytics()
        var hostEvents: [String] = []
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: makeStore(), flowId: nil, flowVersion: nil,
            onEvent: { event, _, _ in hostEvents.append(event) }, analytics: analytics
        )
        build(runtime)
        for event in ["screen_viewed", "action_tapped", "flow_completed", "flow_dismissed", "custom_thing"] {
            _ = await runtime.handleNavigationRequest("coproduct-action:track?event=\(event)&screenId=s1")
        }
        XCTAssertEqual(
            analytics.tracked.map(\.eventType),
            ["flow_started", "screen_viewed", "action_tapped", "flow_completed", "flow_dismissed"]
        )
        XCTAssertEqual(analytics.tracked.last?.screenId, "s1")
        XCTAssertEqual(hostEvents.last, "custom_thing")
        XCTAssertEqual(analytics.calls.filter { $0 == .flush }.count, 5)
    }

    func testTrackEventNeverCarriesAnswers() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["a"]}"#))
        // The track call carries only event, session, flow and screen
        XCTAssertEqual(
            analytics.calls.filter { if case .track = $0 { true } else { false } }.last,
            .track(eventType: "action_tapped", sessionId: "sess-1", flowId: "f1", screenId: "s1")
        )
    }

    func testAnswersReportedWithScreenHtmlAndBeforeTheEvent() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["a"]}"#))
        XCTAssertEqual(analytics.answerCalls.count, 1)
        XCTAssertEqual(analytics.answerCalls[0].screenId, "s1")
        XCTAssertEqual(analytics.answerCalls[0].answers, ["q1": ["a"]])
        let calls = analytics.calls
        guard let answerIndex = calls.firstIndex(where: { if case .trackAnswers = $0 { true } else { false } }),
              let tapIndex = calls.firstIndex(of: .track(eventType: "action_tapped", sessionId: "sess-1", flowId: "f1", screenId: "s1"))
        else { return XCTFail("missing calls") }
        XCTAssertLessThan(answerIndex, tapIndex)
        if case let .trackAnswers(flowId, _, html, _) = calls[answerIndex] {
            XCTAssertEqual(flowId, "f1")
            XCTAssertEqual(html, "<p>one</p>")
        }
    }

    func testUnchangedAnswerReportedOnceAndChangedAnswerReportedAgain() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        let first = answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["a"]}"#)
        _ = await runtime.handleNavigationRequest(first)
        _ = await runtime.handleNavigationRequest(first)
        XCTAssertEqual(analytics.answerCalls.count, 1)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["b"]}"#))
        XCTAssertEqual(analytics.answerCalls.count, 2)
        XCTAssertEqual(analytics.answerCalls[1].answers, ["q1": ["b"]])
    }

    func testScreenViewedReportsAnswersForTheScreenJustLeft() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "screen_viewed", screenId: "s2", answers: #"{"q1":["a"]}"#))
        XCTAssertEqual(analytics.answerCalls.first?.screenId, "s1")
    }

    func testFlowCompletedWithoutScreenReportsAnswersForCurrentScreen() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "screen_viewed", screenId: "s2", answers: "{}"))
        _ = await runtime.handleNavigationRequest("coproduct-action:track?event=flow_completed&screenId=&answers=%7B%22q2%22%3A%5B%22x%22%5D%7D")
        XCTAssertEqual(analytics.answerCalls.last?.screenId, "s2")
        XCTAssertEqual(analytics.answerCalls.last?.answers, ["q2": ["x"]])
    }

    func testAnswersHeldUntilVersionNotedThenReportedAgain() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime, version: nil)
        let url = answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["a"]}"#)
        _ = await runtime.handleNavigationRequest(url)
        // Reported once while pending, and the same value is not reported again
        XCTAssertEqual(analytics.answerCalls.count, 1)
        _ = await runtime.handleNavigationRequest(url)
        XCTAssertEqual(analytics.answerCalls.count, 1)
        // A reload that learns the version reports the pending answer again on the next event
        build(runtime, version: 5)
        _ = await runtime.handleNavigationRequest(url)
        XCTAssertEqual(analytics.answerCalls.count, 2)
        XCTAssertEqual(analytics.answerCalls[1].screenId, "s1")
        XCTAssertEqual(analytics.answerCalls[1].answers, ["q1": ["a"]])
        _ = await runtime.handleNavigationRequest(url)
        XCTAssertEqual(analytics.answerCalls.count, 2)
    }

    func testResumedAnswersAreNotReportedAgain() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        _ = runtime.buildShellHtml(graph: makeGraph(version: 3), flowId: "f1", initialScreenId: "s2", initialAnswers: ["q1": ["a"]], platformScriptJs: "")
        _ = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "s2", answers: #"{"q1":["a"]}"#))
        XCTAssertTrue(analytics.answerCalls.isEmpty)
    }

    func testAnswerForScreenWithoutHtmlIsNotReported() async {
        let analytics = RecordingFlowAnalytics()
        let runtime = makeRuntime(analytics)
        build(runtime)
        _ = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "unknown", answers: #"{"q1":["a"]}"#))
        XCTAssertTrue(analytics.answerCalls.isEmpty)
    }

    func testShowPaywallNotesRequestBeforeHostCallback() async {
        let analytics = RecordingFlowAnalytics()
        var callsSeenByHost: [AnalyticsCall] = []
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: makeStore(), flowId: nil, flowVersion: nil,
            onShowPaywall: { _ in callsSeenByHost = analytics.calls }, analytics: analytics
        )
        build(runtime)
        _ = await runtime.handleNavigationRequest("coproduct-action:showPaywall?paywallId=pw_9")
        XCTAssertTrue(callsSeenByHost.contains(.notePaywallRequested("pw_9")))
    }

    func testFailingAnalyticsNeverReachesHost() async {
        let analytics = RecordingFlowAnalytics()
        analytics.failEveryCall = true
        var hostEvents: [String] = []
        let runtime = FlowRuntime(
            client: FakeCoproductClient(), progressStore: makeStore(), flowId: nil, flowVersion: nil,
            onEvent: { event, _, _ in hostEvents.append(event) }, analytics: analytics
        )
        build(runtime)
        let decision = await runtime.handleNavigationRequest(answerUrl(event: "action_tapped", screenId: "s1", answers: #"{"q1":["a"]}"#))
        XCTAssertEqual(decision, .prevent)
        XCTAssertEqual(hostEvents, ["action_tapped"])
    }

    func testDefaultClientFlowAnalyticsIsNilForCustomConformers() {
        XCTAssertNil(FakeCoproductClient().flowAnalytics)
    }
}
