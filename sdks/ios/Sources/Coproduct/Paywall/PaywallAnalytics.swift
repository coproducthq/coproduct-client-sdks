import CoproductFFI
import Foundation

/// A paywall shown to the user, kept for the life of the view. The tags also
/// ride on the purchase request.
public struct PaywallPresentation: Equatable, Sendable {
    public let presentationId: String
    public let paywallId: String
    public let paywallVersion: Int
    public let placementFlag: String?
    public let variationKey: String
    public let experimentId: String?
    public let entrySource: String

    public init(
        presentationId: String,
        paywallId: String,
        paywallVersion: Int,
        placementFlag: String? = nil,
        variationKey: String,
        experimentId: String? = nil,
        entrySource: String
    ) {
        self.presentationId = presentationId
        self.paywallId = paywallId
        self.paywallVersion = paywallVersion
        self.placementFlag = placementFlag
        self.variationKey = variationKey
        self.experimentId = experimentId
        self.entrySource = entrySource
    }
}

/// What one paywall event adds to the presentation it belongs to.
public struct PaywallEventDetail: Equatable, Sendable {
    public let actionId: String?
    public let packageKey: String?
    public let productId: String?
    public let transactionId: String?
    public let purchaseResult: String?
    public let durationMs: Int?

    public init(
        actionId: String? = nil,
        packageKey: String? = nil,
        productId: String? = nil,
        transactionId: String? = nil,
        purchaseResult: String? = nil,
        durationMs: Int? = nil
    ) {
        self.actionId = actionId
        self.packageKey = packageKey
        self.productId = productId
        self.transactionId = transactionId
        self.purchaseResult = purchaseResult
        self.durationMs = durationMs
    }
}

/// The paywall view a purchase came from, sent with the purchase so revenue
/// can be credited to the variation the user saw.
public struct PurchaseAttribution: Equatable, Sendable {
    public let paywallId: String
    public let paywallVersion: Int
    public let presentationId: String
    public let variationKey: String
    public let experimentId: String?

    public init(
        paywallId: String,
        paywallVersion: Int,
        presentationId: String,
        variationKey: String,
        experimentId: String? = nil
    ) {
        self.paywallId = paywallId
        self.paywallVersion = paywallVersion
        self.presentationId = presentationId
        self.variationKey = variationKey
        self.experimentId = experimentId
    }
}

/// What a paywall session reports to. A seam so `PaywallRuntime` stays
/// unit-testable against a fake. Methods may throw, and the runtime reaches
/// them through ``GuardedPaywallAnalytics``, so a failure never reaches the
/// host app.
public protocol PaywallAnalytics: Sendable {
    /// Records the paywall impression and returns the presentation later
    /// events carry, or `nil` when nothing is recorded.
    func beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?) throws -> PaywallPresentation?

    /// Records `eventType` on `presentation`.
    func track(_ presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) throws

    /// Sends buffered events in the background.
    func flush() throws
}

/// What an onboarding flow session reports to. A seam so `FlowRuntime` stays
/// unit-testable against a fake. Methods may throw, and the runtime reaches
/// them through ``GuardedFlowAnalytics``, so a failure never reaches the host
/// app.
public protocol FlowAnalytics: Sendable {
    /// Starts a flow session and returns its id, or `nil` when nothing is
    /// recorded.
    func beginSession() throws -> String?

    /// Records `eventType` for the session. Never carries the user's answers.
    func track(eventType: String, sessionId: String, flowId: String?, screenId: String?) throws

    /// Notes the `version` read from `flowId`'s own document, so the flow's
    /// events carry it when the snapshot does not list the flow.
    func noteFlowVersion(flowId: String, version: Int) throws

    /// Notes that the flow asked to show `paywallId`, so the paywall's events
    /// record that the user reached it from onboarding.
    func notePaywallRequested(paywallId: String) throws

    /// Notes that the flow was read from the placement flag `flagKey`, so the
    /// variation it served is logged as an assignment and carried on answers.
    func notePlacementRead(flagKey: String) throws

    /// Records the choices the user selected on a screen. Only values that
    /// `screenHtml` authors as choice options are sent, and never with an
    /// identity.
    func trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: [String: [String]]) throws

    /// Sends buffered events in the background.
    func flush() throws
}

/// Runs `body` and returns its result, or `fallback` after logging once when
/// it throws.
private func guarded<T>(_ onError: (@Sendable (String) -> Void)?, _ call: String, fallback: T, _ body: () throws -> T) -> T {
    do {
        return try body()
    } catch {
        (onError ?? { print("coproduct: \($0)") })("analytics \(call) failed and was ignored: \(error)")
        return fallback
    }
}

/// A paywall analytics seam that swallows every failure of its inner seam. A
/// failed impression yields no presentation, and every other call becomes a
/// no-op.
public struct GuardedPaywallAnalytics: Sendable {
    private let inner: PaywallAnalytics
    private let onError: (@Sendable (String) -> Void)?

    public init(_ inner: PaywallAnalytics, onError: (@Sendable (String) -> Void)? = nil) {
        self.inner = inner
        self.onError = onError
    }

    public func beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?) -> PaywallPresentation? {
        guarded(onError, "beginPresentation", fallback: nil) {
            try inner.beginPresentation(paywallId: paywallId, paywallVersion: paywallVersion, placementFlag: placementFlag)
        }
    }

    public func track(_ presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) {
        guarded(onError, "track", fallback: ()) {
            try inner.track(presentation, eventType: eventType, detail: detail)
        }
    }

    public func flush() {
        guarded(onError, "flush", fallback: ()) { try inner.flush() }
    }
}

/// A flow analytics seam that swallows every failure of its inner seam. A
/// failed session yields no session id, and every other call becomes a no-op.
public struct GuardedFlowAnalytics: Sendable {
    private let inner: FlowAnalytics
    private let onError: (@Sendable (String) -> Void)?

    public init(_ inner: FlowAnalytics, onError: (@Sendable (String) -> Void)? = nil) {
        self.inner = inner
        self.onError = onError
    }

    public func beginSession() -> String? {
        guarded(onError, "beginSession", fallback: nil) { try inner.beginSession() }
    }

    public func track(eventType: String, sessionId: String, flowId: String?, screenId: String?) {
        guarded(onError, "track", fallback: ()) {
            try inner.track(eventType: eventType, sessionId: sessionId, flowId: flowId, screenId: screenId)
        }
    }

    public func noteFlowVersion(flowId: String, version: Int) {
        guarded(onError, "noteFlowVersion", fallback: ()) { try inner.noteFlowVersion(flowId: flowId, version: version) }
    }

    public func notePaywallRequested(paywallId: String) {
        guarded(onError, "notePaywallRequested", fallback: ()) { try inner.notePaywallRequested(paywallId: paywallId) }
    }

    public func notePlacementRead(flagKey: String) {
        guarded(onError, "notePlacementRead", fallback: ()) { try inner.notePlacementRead(flagKey: flagKey) }
    }

    public func trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: [String: [String]]) {
        guarded(onError, "trackAnswers", fallback: ()) {
            try inner.trackAnswers(flowId: flowId, screenId: screenId, screenHtml: screenHtml, answers: answers)
        }
    }

    public func flush() {
        guarded(onError, "flush", fallback: ()) { try inner.flush() }
    }
}

/// Sends buffered events without blocking the caller. The core owns the
/// upload, so a failed flush leaves the events buffered for the next one.
private func flushInBackground(_ client: CoproductFFI.CoproductClient) {
    Task.detached { await client.flushEvents() }
}

private func clampedInt32(_ value: Int) -> Int32 {
    Int32(clamping: value)
}

/// The paywall analytics seam backed by the shared Rust core, reached through
/// the default instance. Every call is a no-op until `Coproduct.initialize`
/// has run.
struct FfiPaywallAnalytics: PaywallAnalytics {
    func beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?) throws -> PaywallPresentation? {
        guard let client = Instances.shared.defaultInstance() else { return nil }
        let p = client.beginPaywallPresentation(
            paywallId: paywallId, paywallVersion: clampedInt32(paywallVersion), placementFlag: placementFlag
        )
        return PaywallPresentation(
            presentationId: p.presentationId, paywallId: p.paywallId, paywallVersion: Int(p.paywallVersion),
            placementFlag: p.placementFlag, variationKey: p.variationKey, experimentId: p.experimentId,
            entrySource: p.entrySource
        )
    }

    func track(_ presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) throws {
        guard let client = Instances.shared.defaultInstance() else { return }
        client.trackPaywallEvent(
            presentation: CoproductFFI.PaywallPresentation(
                presentationId: presentation.presentationId, paywallId: presentation.paywallId,
                paywallVersion: clampedInt32(presentation.paywallVersion), placementFlag: presentation.placementFlag,
                variationKey: presentation.variationKey, experimentId: presentation.experimentId,
                entrySource: presentation.entrySource
            ),
            eventType: eventType,
            detail: CoproductFFI.PaywallEventDetail(
                actionId: detail.actionId, packageKey: detail.packageKey, productId: detail.productId,
                transactionId: detail.transactionId, purchaseResult: detail.purchaseResult,
                durationMs: detail.durationMs.map { UInt32(clamping: $0) }
            )
        )
    }

    func flush() throws {
        guard let client = Instances.shared.defaultInstance() else { return }
        flushInBackground(client)
    }
}

/// The flow analytics seam backed by the shared Rust core, reached through the
/// default instance. Every call is a no-op until `Coproduct.initialize` has
/// run.
struct FfiFlowAnalytics: FlowAnalytics {
    func beginSession() throws -> String? {
        Instances.shared.defaultInstance()?.beginFlowSession()
    }

    func track(eventType: String, sessionId: String, flowId: String?, screenId: String?) throws {
        Instances.shared.defaultInstance()?.trackFlowEvent(
            eventType: eventType, sessionId: sessionId, flowId: flowId, screenId: screenId
        )
    }

    func noteFlowVersion(flowId: String, version: Int) throws {
        Instances.shared.defaultInstance()?.noteFlowVersion(flowId: flowId, version: clampedInt32(version))
    }

    func notePaywallRequested(paywallId: String) throws {
        Instances.shared.defaultInstance()?.notePaywallRequested(paywallId: paywallId)
    }

    func notePlacementRead(flagKey: String) throws {
        Instances.shared.defaultInstance()?.notePlacementRead(flagKey: flagKey)
    }

    func trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: [String: [String]]) throws {
        Instances.shared.defaultInstance()?.trackFlowAnswers(
            flowId: flowId, screenId: screenId, screenHtml: screenHtml, answers: answers
        )
    }

    func flush() throws {
        guard let client = Instances.shared.defaultInstance() else { return }
        flushInBackground(client)
    }
}
