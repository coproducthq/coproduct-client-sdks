import XCTest
@testable import Coproduct

private final class PlacementClient: CoproductClient, @unchecked Sendable {
    var stringFlags: [String: String] = [:]
    var sdkContextAttributes: [String: AttributeValue] = [:]
    var sdkContextSegmentKeys: Set<String> = []

    func resolveStringFlag(_ flagKey: String) -> String? { stringFlags[flagKey] }
    func fetchOnboardingFlow(_: String) async -> OnboardingFlowGraph? { nil }
    func refresh() async {}
}

final class OnboardingPlacementReadTests: XCTestCase {
    func testNotesThePlacementFlagAndReturnsTheFlowId() {
        let client = PlacementClient()
        client.stringFlags["onboarding"] = "flow_1"
        let analytics = RecordingFlowAnalytics()
        let flowId = OnboardingPlacement.resolveFlowId(client: client, flagKey: "onboarding", analytics: analytics)
        XCTAssertEqual(flowId, "flow_1")
        XCTAssertEqual(analytics.calls, [.notePlacementRead("onboarding")])
    }

    func testNotesThePlacementFlagWhenItServesNoFlow() {
        let analytics = RecordingFlowAnalytics()
        let flowId = OnboardingPlacement.resolveFlowId(client: PlacementClient(), flagKey: "onboarding", analytics: analytics)
        XCTAssertNil(flowId)
        XCTAssertEqual(analytics.calls, [.notePlacementRead("onboarding")])
    }

    func testAnAnalyticsFailureStillReturnsTheFlowId() {
        let client = PlacementClient()
        client.stringFlags["onboarding"] = "flow_1"
        let analytics = RecordingFlowAnalytics()
        analytics.failEveryCall = true
        XCTAssertEqual(
            OnboardingPlacement.resolveFlowId(client: client, flagKey: "onboarding", analytics: analytics), "flow_1"
        )
    }
}
