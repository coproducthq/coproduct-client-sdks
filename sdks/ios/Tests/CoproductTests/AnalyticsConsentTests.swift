import XCTest
@testable import Coproduct

final class AnalyticsConsentTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); _value = newValue; lock.unlock() }
        }
    }

    private func consent(
        host: Bool = true,
        respects: Bool = true,
        tracking: Box<TrackingAuthorization>
    ) -> AnalyticsConsent {
        AnalyticsConsent(hostEnabled: host, respectsTrackingAuthorization: respects) { tracking.value }
    }

    func testStartsEnabledWhenHostAllowsAndTrackingIsNotRefused() {
        XCTAssertTrue(consent(tracking: Box(.allowed)).isEnabled)
    }

    func testStartsDisabledWhenTheUserRefusedTracking() {
        XCTAssertFalse(consent(tracking: Box(.refused)).isEnabled)
    }

    func testStartsDisabledWhenTheHostTurnsAnalyticsOff() {
        XCTAssertFalse(consent(host: false, tracking: Box(.allowed)).isEnabled)
    }

    func testIgnoresARefusalWhenTheHostOptsOutOfTrackingAuthorization() {
        XCTAssertTrue(consent(respects: false, tracking: Box(.refused)).isEnabled)
    }

    func testARefusalAfterStartTurnsCollectionOffOnBecomingActive() {
        let tracking = Box(TrackingAuthorization.allowed)
        let gate = consent(tracking: tracking)
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        defer { gate.stop() }

        tracking.value = .refused
        NotificationCenter.default.post(name: HostTimer.didBecomeActiveNotification, object: nil)

        XCTAssertEqual(applied.value, [false])
        XCTAssertFalse(gate.isEnabled)
    }

    func testAnAllowAfterARefusalTurnsCollectionBackOn() {
        let tracking = Box(TrackingAuthorization.refused)
        let gate = consent(tracking: tracking)
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        defer { gate.stop() }

        tracking.value = .allowed
        gate.refreshTracking()

        XCTAssertEqual(applied.value, [true])
    }

    func testAnAnswerThatChangedBeforeStartIsAppliedOnStart() {
        let tracking = Box(TrackingAuthorization.allowed)
        let gate = consent(tracking: tracking)
        tracking.value = .refused
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        defer { gate.stop() }

        XCTAssertEqual(applied.value, [false])
    }

    func testTheHostTurningAnalyticsOnStaysOffWhileTrackingIsRefused() {
        let gate = consent(host: false, tracking: Box(.refused))
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        defer { gate.stop() }

        gate.setHostEnabled(true)

        XCTAssertEqual(applied.value, [])
        XCTAssertFalse(gate.isEnabled)
    }

    func testTheHostSwitchAppliesOnlyChanges() {
        let gate = consent(tracking: Box(.allowed))
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        defer { gate.stop() }

        gate.setHostEnabled(true)
        gate.setHostEnabled(false)
        gate.setHostEnabled(false)
        gate.setHostEnabled(true)

        XCTAssertEqual(applied.value, [false, true])
    }

    func testNothingIsAppliedAfterStop() {
        let tracking = Box(TrackingAuthorization.allowed)
        let gate = consent(tracking: tracking)
        let applied = Box<[Bool]>([])
        gate.start { applied.value.append($0) }
        gate.stop()

        tracking.value = .refused
        NotificationCenter.default.post(name: HostTimer.didBecomeActiveNotification, object: nil)
        gate.setHostEnabled(false)

        XCTAssertEqual(applied.value, [])
    }
}
