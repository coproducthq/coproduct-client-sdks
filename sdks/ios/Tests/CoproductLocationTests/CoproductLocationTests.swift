import CoreLocation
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

    // Serves one flag that turns on near the saved fix and one that is always
    // on, so a test can tell the snapshot has landed
    private final class GeoTransport: HostTransport, @unchecked Sendable {
        func request(req _: HttpRequest) async throws -> HttpResponse {
            let json = """
            {"snapshot":{"schemaVersion":1,"version":1,"generatedAt":"2026-01-01T00:00:00Z",\
            "environment":{"slug":"test","projectKey":"test"},\
            "flags":[\
            {"key":"near-saved","type":"BOOL","enabled":true,"isPaused":false,\
            "variations":[{"key":"on","value":true},{"key":"off","value":false}],\
            "offVariation":"off","fallthroughVariation":"off",\
            "targetingRules":[{"rule_id":"00000000-0000-4000-8000-0000000000e1",\
            "condition":{"type":"attribute","attribute":"device_location","operator":"within_radius","values":["3.5","4.5","1000"]},\
            "coverage":10000,"rollout":{"type":"variation","variation":"on"}}],\
            "prerequisites":[],"experiment":null},\
            {"key":"always-on","type":"BOOL","enabled":true,"isPaused":false,\
            "variations":[{"key":"on","value":true},{"key":"off","value":false}],\
            "offVariation":"off","fallthroughVariation":"on",\
            "targetingRules":[],"prerequisites":[],"experiment":null}],"segments":[]},\
            "sdkContext":{"timezone":"UTC"}}
            """
            return HttpResponse(status: 200, body: Data(json.utf8), headers: [HttpHeader(name: "ETag", value: "v1")])
        }
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = 0

        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }

        func increment() {
            lock.lock()
            _value += 1
            lock.unlock()
        }
    }

    override func setUp() async throws {
        await Coproduct.shutdown()
        Self.clearSnapshotCache()
        Self.clearSavedFix()
        LocationRegistry.resetForTesting()
        // A long deadline keeps a busy CI machine from timing out the faked
        // status read these tests expect to finish
        LocationRegistry.savedLocationCheckDeadlineForTesting = 10
    }

    override func tearDown() async throws {
        await Coproduct.shutdown()
        Self.clearSnapshotCache()
        Self.clearSavedFix()
        LocationRegistry.resetForTesting()
    }

    private func initialize(transport: any HostTransport = TestTransport()) async throws {
        let config = CoproductConfig(
            startupTimeout: 2,
            transport: transport,
            secureStore: TestSecureStore()
        )
        try await Coproduct.initialize(sdkKey: Self.validKey, config: config)
    }

    private func waitForFlag(_ key: String) async throws -> Bool {
        for _ in 0..<200 {
            if Coproduct.getBool(key, default: false) { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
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
        let first = try XCTUnwrap(Instances.shared.locationSource())
        XCTAssertTrue(first is LocationMonitor)
        Coproduct.registerLocationSupport()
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

    // refreshLocation is a no-op until location is enabled, so it registers
    // without a prompt. enableLocation and setLocationUpdateInterval can't be
    // driven after initialize here because both request permission
    func testLocationAPIsRegisterLocationSupportThemselves() async throws {
        try await initialize()
        XCTAssertFalse(LocationRegistry.isRegistered)

        await Coproduct.refreshLocation()

        XCTAssertTrue(LocationRegistry.isRegistered)
        XCTAssertTrue(Instances.shared.locationSource() is LocationMonitor)
    }

    func testEnableLocationRegistersLocationSupportBeforeInitialize() async throws {
        _ = await Coproduct.enableLocation()
        XCTAssertTrue(LocationRegistry.isRegistered)
    }

    func testSetLocationUpdateIntervalRegistersLocationSupportBeforeInitialize() async throws {
        _ = await Coproduct.setLocationUpdateInterval(60)
        XCTAssertTrue(LocationRegistry.isRegistered)
    }

    // Each status a user can leave the app in, read through a fake so no test
    // touches real authorization status
    func testSavedLocationIsPermittedUnlessDeniedOrRestricted() {
        let cases: [(CLAuthorizationStatus, Bool)] = [
            (.authorizedWhenInUse, true),
            (.authorizedAlways, true),
            (.notDetermined, true),
            (.denied, false),
            (.restricted, false),
        ]
        for (status, expected) in cases {
            let check = savedLocationCheck(authorizationStatus: { status })
            XCTAssertEqual(check(), expected, "status \(status.rawValue)")
        }
    }

    private static func writeSavedFix() {
        LocationStore().write(lat: 3.5, lng: 4.5)
    }

    private static func hasSavedFix() -> Bool {
        !LocationStore().locationAttributes().isEmpty
    }

    private static func clearSavedFix() {
        UserDefaults.standard.removeObject(forKey: LocationStore.latKey)
        UserDefaults.standard.removeObject(forKey: LocationStore.lngKey)
        UserDefaults.standard.removeObject(forKey: LocationStore.hasFixKey)
    }

    // Registers the real monitor and mapping, with only the status read faked
    private func registerLocationSupport(status: CLAuthorizationStatus) {
        Coproduct.registerLocationSupport(authorizationStatus: { status })
    }

    private func initializeWithSavedFix(status: CLAuthorizationStatus) async throws -> Bool {
        Self.writeSavedFix()
        registerLocationSupport(status: status)
        try await initialize(transport: GeoTransport())
        let landed = try await waitForFlag("always-on")
        XCTAssertTrue(landed, "the snapshot landed")
        return Coproduct.getBool("near-saved", default: false)
    }

    func testInitializeRestoresTheSavedFixWhenAuthorized() async throws {
        let restored = try await initializeWithSavedFix(status: .authorizedWhenInUse)
        XCTAssertTrue(restored)
        XCTAssertTrue(Self.hasSavedFix())
    }

    func testInitializeRestoresTheSavedFixWhenNotDetermined() async throws {
        let restored = try await initializeWithSavedFix(status: .notDetermined)
        XCTAssertTrue(restored, "an expired one-time grant still restores the saved fix")
        XCTAssertTrue(Self.hasSavedFix())
    }

    func testInitializeDeletesTheSavedFixWhenDenied() async throws {
        let restored = try await initializeWithSavedFix(status: .denied)
        XCTAssertFalse(restored)
        XCTAssertFalse(Self.hasSavedFix())
    }

    func testInitializeDeletesTheSavedFixWhenRestricted() async throws {
        let restored = try await initializeWithSavedFix(status: .restricted)
        XCTAssertFalse(restored)
        XCTAssertFalse(Self.hasSavedFix())
    }

    func testMonitorTickRevokesWhenDenied() async {
        await assertTickRevokes(status: .denied)
    }

    func testMonitorTickRevokesWhenRestricted() async {
        await assertTickRevokes(status: .restricted)
    }

    private func assertTickRevokes(status: CLAuthorizationStatus) async {
        let revoked = Counter()
        let fixes = Counter()
        let monitor = LocationMonitor(
            onFix: { _, _ in fixes.increment() },
            onRevoke: { revoked.increment() },
            authorizationStatus: { status }
        )
        await monitor.tick()
        XCTAssertEqual(revoked.value, 1, "status \(status.rawValue)")
        XCTAssertEqual(fixes.value, 0)
        monitor.cancel()
    }

    func testEnableRevokesWhenDenied() async {
        await assertEnable(status: .denied, revokes: true)
    }

    func testEnableRevokesWhenRestricted() async {
        await assertEnable(status: .restricted, revokes: true)
    }

    func testEnableDoesNotRevokeWhenNotDetermined() async {
        await assertEnable(status: .notDetermined, revokes: false)
    }

    func testSetIntervalRevokesWhenDenied() async {
        await assertEnable(status: .denied, revokes: true, throughSetInterval: true)
    }

    // The permission request is faked as refused, so nothing prompts
    private func assertEnable(
        status: CLAuthorizationStatus,
        revokes: Bool,
        throughSetInterval: Bool = false
    ) async {
        let revoked = Counter()
        let monitor = LocationMonitor(
            onFix: { _, _ in },
            onRevoke: { revoked.increment() },
            authorizationStatus: { status },
            requestPermission: { false }
        )
        let granted = throughSetInterval
            ? await monitor.setInterval(60)
            : await monitor.enable()
        XCTAssertFalse(granted)
        XCTAssertEqual(revoked.value, revokes ? 1 : 0, "status \(status.rawValue)")
        monitor.cancel()
    }

    // A tick that is not denied must leave the saved fix alone. With the
    // status faked as undecided the acquirer reads no fix and shows no prompt
    func testMonitorTickDoesNotRevokeWhenNotDetermined() async {
        let revoked = Counter()
        let monitor = LocationMonitor(
            onFix: { _, _ in },
            onRevoke: { revoked.increment() },
            authorizationStatus: { .notDetermined }
        )
        await monitor.tick()
        XCTAssertEqual(revoked.value, 0)
        monitor.cancel()
    }

    // The registered monitor's revocation reaches the core and deletes the
    // saved fix
    func testRegisteredMonitorTickDeletesTheSavedFixWhenDenied() async throws {
        registerLocationSupport(status: .denied)
        try await initialize()
        Self.writeSavedFix()
        let source = try XCTUnwrap(Instances.shared.locationSource())
        let monitor = try XCTUnwrap(source as? LocationMonitor)

        await monitor.tick()

        XCTAssertFalse(Self.hasSavedFix())
    }

    func testClampIntervalKeepsTheMinimum() {
        XCTAssertEqual(LocationMonitor.clampInterval(5), 30)
        XCTAssertEqual(LocationMonitor.clampInterval(0), 0)
    }
}
