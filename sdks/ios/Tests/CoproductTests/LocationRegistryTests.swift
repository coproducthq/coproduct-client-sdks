import XCTest
@testable import Coproduct

// Exercises the registry a separate location product plugs into. Tests cannot
// answer a real location prompt, so every source here is a fake and every
// permission handler is a stub
@MainActor
final class LocationRegistryTests: XCTestCase {
    private static let validKey = "cpk_mob_" + String(repeating: "a", count: 32)

    // Records every call and whether it was cancelled
    private final class FakeLocationSource: LocationSource, @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false
        private var _calls: [String] = []

        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        var calls: [String] {
            lock.lock()
            defer { lock.unlock() }
            return _calls
        }

        private func record(_ call: String) {
            lock.lock()
            _calls.append(call)
            lock.unlock()
        }

        func enable() async -> Bool {
            record("enable")
            return true
        }

        func setInterval(_ seconds: TimeInterval) async -> Bool {
            record("setInterval(\(seconds))")
            return true
        }

        func refreshNow() async {
            record("refreshNow")
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    // A makeSource stub that keeps every source it builds and the onFix it
    // was handed, so a test can count builds and drive a fix by hand
    private final class SourceFactory: @unchecked Sendable {
        private let lock = NSLock()
        private var _sources: [FakeLocationSource] = []
        private var _onFix: (@Sendable (Double, Double) -> Void)?

        var sources: [FakeLocationSource] {
            lock.lock()
            defer { lock.unlock() }
            return _sources
        }

        var onFix: (@Sendable (Double, Double) -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            return _onFix
        }

        func make(_ onFix: @escaping @Sendable (Double, Double) -> Void) -> any LocationSource {
            let source = FakeLocationSource()
            lock.lock()
            _sources.append(source)
            _onFix = onFix
            lock.unlock()
            return source
        }
    }

    // Serves one geo-fenced flag around the saved fix and one around the live fix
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
            {"key":"near-fix","type":"BOOL","enabled":true,"isPaused":false,\
            "variations":[{"key":"on","value":true},{"key":"off","value":false}],\
            "offVariation":"off","fallthroughVariation":"off",\
            "targetingRules":[{"rule_id":"00000000-0000-4000-8000-0000000000e2",\
            "condition":{"type":"attribute","attribute":"device_location","operator":"within_radius","values":["1.5","2.5","1000"]},\
            "coverage":10000,"rollout":{"type":"variation","variation":"on"}}],\
            "prerequisites":[],"experiment":null}],"segments":[]},\
            "sdkContext":{"timezone":"UTC"}}
            """
            return HttpResponse(status: 200, body: Data(json.utf8), headers: [HttpHeader(name: "ETag", value: "v1")])
        }
    }

    private static func clearLocationDefaults() {
        UserDefaults.standard.removeObject(forKey: LocationStore.latKey)
        UserDefaults.standard.removeObject(forKey: LocationStore.lngKey)
        UserDefaults.standard.removeObject(forKey: LocationStore.hasFixKey)
    }

    override func setUp() async throws {
        await Coproduct.shutdown()
        clearCoproductSnapshotCache()
        Self.clearLocationDefaults()
        LocationRegistry.resetForTesting()
        PermissionBridge.requestPermissionOverrideForTesting = nil
    }

    override func tearDown() async throws {
        await Coproduct.shutdown()
        clearCoproductSnapshotCache()
        Self.clearLocationDefaults()
        LocationRegistry.resetForTesting()
        PermissionBridge.requestPermissionOverrideForTesting = nil
    }

    private func initialize(transport: any HostTransport = TestTransport()) async throws {
        let config = CoproductConfig(
            startupTimeout: 2,
            transport: transport,
            secureStore: TestSecureStore()
        )
        try await Coproduct.initialize(sdkKey: Self.validKey, config: config)
    }

    private func register(_ factory: SourceFactory, permission: String = "granted") {
        LocationRegistry.register(
            makeSource: { onFix in factory.make(onFix) },
            requestPermission: { permission }
        )
    }

    private func waitForFlag(_ key: String) async throws -> Bool {
        for _ in 0..<200 {
            if Coproduct.getBool(key, default: false) { return true }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    func testLocationPermissionIsDeniedWithoutTheLocationProduct() async throws {
        XCTAssertFalse(LocationRegistry.isRegistered)
        let result = try await PermissionBridge.requestPermission("location")
        XCTAssertEqual(result, ["status": "denied"])
    }

    func testLocationPermissionUsesTheRegisteredHandler() async throws {
        register(SourceFactory(), permission: "granted")
        XCTAssertTrue(LocationRegistry.isRegistered)
        let result = try await PermissionBridge.requestPermission("location")
        XCTAssertEqual(result, ["status": "granted"])
    }

    func testTheLastRegistrationWins() async throws {
        register(SourceFactory(), permission: "granted")
        register(SourceFactory(), permission: "restricted")
        let result = try await PermissionBridge.requestPermission("location")
        XCTAssertEqual(result, ["status": "restricted"])
    }

    func testTheTestingOverrideTakesPrecedenceOverTheRegisteredHandler() async throws {
        register(SourceFactory(), permission: "granted")
        PermissionBridge.requestPermissionOverrideForTesting = { _ in ["status": "notDetermined"] }
        let result = try await PermissionBridge.requestPermission("location")
        XCTAssertEqual(result, ["status": "notDetermined"])
    }

    func testLocationSourceIsNilBeforeInitialize() async throws {
        let factory = SourceFactory()
        register(factory)
        XCTAssertNil(Instances.shared.locationSource())
        XCTAssertTrue(factory.sources.isEmpty, "no source is built before initialize")
    }

    func testLocationSourceIsNilWhenNothingIsRegistered() async throws {
        try await initialize()
        XCTAssertNil(Instances.shared.locationSource())
    }

    func testLocationSourceIsBuiltOnceAndReused() async throws {
        let factory = SourceFactory()
        register(factory)
        try await initialize()

        XCTAssertTrue(factory.sources.isEmpty, "initialize does not build a source")
        let first = try XCTUnwrap(Instances.shared.locationSource())
        let second = try XCTUnwrap(Instances.shared.locationSource())

        XCTAssertTrue(first === second)
        XCTAssertEqual(factory.sources.count, 1)

        _ = await first.enable()
        XCTAssertEqual(factory.sources.first?.calls, ["enable"], "calls reach the built source")
    }

    func testShutdownCancelsTheSourceAndReinitializeBuildsAFreshOne() async throws {
        let factory = SourceFactory()
        register(factory)
        try await initialize()
        let first = try XCTUnwrap(Instances.shared.locationSource())
        _ = await first.enable()

        await Coproduct.shutdown()

        XCTAssertEqual(factory.sources.count, 1)
        XCTAssertTrue(factory.sources[0].cancelled, "shutdown cancels the old source")
        XCTAssertNil(Instances.shared.locationSource())

        try await initialize()
        let second = try XCTUnwrap(Instances.shared.locationSource())

        XCTAssertFalse(first === second, "the new instance builds a fresh source on first use")
        XCTAssertEqual(factory.sources.count, 2)
        XCTAssertFalse(factory.sources[1].cancelled)
    }

    func testInitializeRestoresTheSavedDeviceLocation() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        XCTAssertFalse(LocationRegistry.isRegistered)

        try await initialize(transport: GeoTransport())

        let matched = try await waitForFlag("near-saved")
        XCTAssertTrue(
            matched,
            "the saved fix seeds device_location at launch without location support"
        )
        XCTAssertFalse(Coproduct.getBool("near-fix", default: false))
    }

    func testOnFixPublishesDeviceLocationAndPersistsIt() async throws {
        let factory = SourceFactory()
        register(factory)
        try await initialize(transport: GeoTransport())
        _ = try XCTUnwrap(Instances.shared.locationSource())
        let onFix = try XCTUnwrap(factory.onFix)
        XCTAssertFalse(Coproduct.getBool("near-fix", default: false))

        onFix(1.5, 2.5)

        XCTAssertEqual(
            LocationStore().locationAttributes(),
            ["device_location": .numberList([1.5, 2.5])]
        )
        let matched = try await waitForFlag("near-fix")
        XCTAssertTrue(
            matched,
            "a fix publishes device_location to the core"
        )
    }
}
