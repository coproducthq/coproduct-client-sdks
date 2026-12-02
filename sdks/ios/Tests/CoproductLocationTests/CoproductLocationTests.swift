import XCTest
@testable import Coproduct
@testable import CoproductLocation

// Covers the wiring the location product adds to the core. No test here calls
// enable on a live source, so none can raise a real location prompt
@MainActor
final class CoproductLocationTests: XCTestCase {
    private static let validKey = "cpk_mob_" + String(repeating: "a", count: 32)

    // Keeps initialize off the network
    private final class TestTransport: HostTransport, @unchecked Sendable {
        func request(req _: HttpRequest) async throws -> HttpResponse {
            HttpResponse(status: 200, body: Data(), headers: [])
        }
    }

    // Keeps initialize off the real Keychain
    private final class TestSecureStore: HostSecureStore, @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String: String] = [:]

        private func get(_ key: String) -> String? {
            lock.lock()
            defer { lock.unlock() }
            return values[key]
        }

        private func set(_ key: String, _ value: String) {
            lock.lock()
            defer { lock.unlock() }
            values[key] = value
        }

        func read(key: String) async throws -> String? {
            get(key)
        }

        func write(key: String, value: String) async throws {
            set(key, value)
        }
    }

    private static func clearSnapshotCache() {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return
        }
        try? FileManager.default.removeItem(at: caches.appendingPathComponent("coproduct"))
    }

    override func setUp() async throws {
        await Coproduct.shutdown()
        Self.clearSnapshotCache()
        LocationRegistry.resetForTesting()
    }

    override func tearDown() async throws {
        await Coproduct.shutdown()
        Self.clearSnapshotCache()
        LocationRegistry.resetForTesting()
    }

    private func initialize() async throws {
        let config = CoproductConfig(
            startupTimeout: 2,
            transport: TestTransport(),
            secureStore: TestSecureStore()
        )
        try await Coproduct.initialize(sdkKey: Self.validKey, config: config)
    }

    func testEnableLocationBeforeInitializeReturnsFalse() async throws {
        let enabled = await Coproduct.enableLocation()
        XCTAssertFalse(enabled)
        let intervalSet = await Coproduct.setLocationUpdateInterval(60)
        XCTAssertFalse(intervalSet)
        await Coproduct.refreshLocation()
        XCTAssertNil(Instances.shared.locationSource())
    }

    func testRegisterLocationSupportWiresTheLocationMonitor() async throws {
        Coproduct.registerLocationSupport()
        try await initialize()
        XCTAssertTrue(LocationRegistry.isRegistered)
        XCTAssertTrue(Instances.shared.locationSource() is LocationMonitor)
    }

    func testRegisterLocationSupportIsSafeToCallTwice() async throws {
        Coproduct.registerLocationSupport()
        Coproduct.registerLocationSupport()
        try await initialize()
        Coproduct.registerLocationSupport()
        let first = try XCTUnwrap(Instances.shared.locationSource())
        XCTAssertTrue(first is LocationMonitor)
        let second = try XCTUnwrap(Instances.shared.locationSource())
        XCTAssertTrue(first === second, "registering again keeps the built source")
    }

    func testRegistrationSurvivesShutdownAndReinitialize() async throws {
        Coproduct.registerLocationSupport()
        try await initialize()
        let first = try XCTUnwrap(Instances.shared.locationSource())
        XCTAssertTrue(first is LocationMonitor)

        await Coproduct.shutdown()
        try await initialize()

        let second = try XCTUnwrap(Instances.shared.locationSource())
        XCTAssertTrue(second is LocationMonitor)
        XCTAssertFalse(first === second, "the new instance builds a fresh monitor")
    }

    func testClampIntervalKeepsTheMinimum() {
        XCTAssertEqual(LocationMonitor.clampInterval(5), 30)
        XCTAssertEqual(LocationMonitor.clampInterval(0), 0)
    }
}
