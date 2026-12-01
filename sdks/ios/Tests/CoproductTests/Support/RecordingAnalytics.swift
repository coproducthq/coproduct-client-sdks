import Foundation
@testable import Coproduct

/// A recorded call on a fake analytics seam, in call order.
enum AnalyticsCall: Equatable {
    case beginSession
    case track(eventType: String, sessionId: String, flowId: String?, screenId: String?)
    case noteFlowVersion(flowId: String, version: Int)
    case notePaywallRequested(String)
    case notePlacementRead(String)
    case trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: [String: [String]])
    case flush
}

struct AnalyticsFailure: Error {}

final class RecordingFlowAnalytics: FlowAnalytics, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AnalyticsCall] = []
    var sessionId: String? = "sess-1"
    var failEveryCall = false

    var calls: [AnalyticsCall] { lock.withLock { recorded } }
    var tracked: [(eventType: String, screenId: String?)] {
        calls.compactMap { if case let .track(event, _, _, screen) = $0 { (event, screen) } else { nil } }
    }

    var answerCalls: [(screenId: String, answers: [String: [String]])] {
        calls.compactMap { if case let .trackAnswers(_, screen, _, answers) = $0 { (screen, answers) } else { nil } }
    }

    private func record(_ call: AnalyticsCall) throws {
        lock.withLock { recorded.append(call) }
        if failEveryCall { throw AnalyticsFailure() }
    }

    func beginSession() throws -> String? { try record(.beginSession); return sessionId }
    func track(eventType: String, sessionId: String, flowId: String?, screenId: String?) throws {
        try record(.track(eventType: eventType, sessionId: sessionId, flowId: flowId, screenId: screenId))
    }

    func noteFlowVersion(flowId: String, version: Int) throws { try record(.noteFlowVersion(flowId: flowId, version: version)) }
    func notePaywallRequested(paywallId: String) throws { try record(.notePaywallRequested(paywallId)) }
    func notePlacementRead(flagKey: String) throws { try record(.notePlacementRead(flagKey)) }
    func trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: [String: [String]]) throws {
        try record(.trackAnswers(flowId: flowId, screenId: screenId, screenHtml: screenHtml, answers: answers))
    }

    func flush() throws { try record(.flush) }
}

final class RecordingPaywallAnalytics: PaywallAnalytics, @unchecked Sendable {
    struct Event: Equatable {
        let presentation: PaywallPresentation
        let eventType: String
        let detail: PaywallEventDetail
    }

    private let lock = NSLock()
    private var recordedBegins: [(paywallId: String, version: Int, placementFlag: String?)] = []
    private var recordedEvents: [Event] = []
    private var flushes = 0
    var failEveryCall = false
    var experimentId: String? = "exp-1"

    var begins: [(paywallId: String, version: Int, placementFlag: String?)] { lock.withLock { recordedBegins } }
    var events: [Event] { lock.withLock { recordedEvents } }
    var flushCount: Int { lock.withLock { flushes } }

    func beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?) throws -> PaywallPresentation? {
        lock.withLock { recordedBegins.append((paywallId, paywallVersion, placementFlag)) }
        if failEveryCall { throw AnalyticsFailure() }
        return PaywallPresentation(
            presentationId: "pres-1", paywallId: paywallId, paywallVersion: paywallVersion, placementFlag: placementFlag,
            variationKey: "var-a", experimentId: experimentId, entrySource: "placement"
        )
    }

    func track(_ presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) throws {
        lock.withLock { recordedEvents.append(Event(presentation: presentation, eventType: eventType, detail: detail)) }
        if failEveryCall { throw AnalyticsFailure() }
    }

    func flush() throws {
        lock.withLock { flushes += 1 }
        if failEveryCall { throw AnalyticsFailure() }
    }
}
