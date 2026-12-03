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

    // A makeSource stub that keeps every source it builds and the callbacks it
    // was handed, so a test can count builds and drive a fix or a revocation
    // by hand
    private final class SourceFactory: @unchecked Sendable {
        private let lock = NSLock()
        private var _sources: [FakeLocationSource] = []
        private var _onFix: (@Sendable (Double, Double) -> Void)?
        private var _onRevoke: (@Sendable () -> Void)?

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

        var onRevoke: (@Sendable () -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            return _onRevoke
        }

        func make(
            _ onFix: @escaping @Sendable (Double, Double) -> Void,
            _ onRevoke: @escaping @Sendable () -> Void
        ) -> any LocationSource {
            let source = FakeLocationSource()
            lock.lock()
            _sources.append(source)
            _onFix = onFix
            _onRevoke = onRevoke
            lock.unlock()
            return source
        }
    }

    // Serves one geo-fenced flag around the saved fix, one around the live fix,
    // and one that is always on so a test can tell the snapshot has landed.
    // `delay` holds each response back to stand in for a slow network
    private final class GeoTransport: HostTransport, @unchecked Sendable {
        private let delay: TimeInterval

        init(delay: TimeInterval = 0) {
            self.delay = delay
        }

        func request(req _: HttpRequest) async throws -> HttpResponse {
            if delay > 0 {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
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
        // A long deadline keeps a busy CI machine from timing out a check that
        // a test expects to finish. Tests of the deadline set their own
        LocationRegistry.savedLocationCheckDeadlineForTesting = 10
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

    // `permitsSavedLocation` stands in for the location product's permission
    // check, so no test here reads real authorization status
    private func register(
        _ factory: SourceFactory,
        permission: String = "granted",
        permitsSavedLocation: Bool = true
    ) {
        register(factory, permission: permission, check: { permitsSavedLocation })
    }

    private func register(
        _ factory: SourceFactory,
        permission: String = "granted",
        check: @escaping @Sendable () -> Bool
    ) {
        LocationRegistry.register(
            makeSource: { onFix, onRevoke in factory.make(onFix, onRevoke) },
            requestPermission: { permission },
            permitsSavedLocation: check
        )
    }

    // A permission check that blocks until the test releases it, then
    // reports that it finished, so a test can hold it past the deadline
    // without guessing at timings
    private final class HeldCheck: @unchecked Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let result: Bool
        private let calls = Box(0)
        let finished: XCTestExpectation

        init(returns result: Bool, finished: XCTestExpectation) {
            self.result = result
            self.finished = finished
        }

        var callCount: Int { calls.value }

        func release() {
            gate.signal()
        }

        func run() -> Bool {
            calls.value += 1
            gate.wait()
            finished.fulfill()
            return result
        }
    }

    // Reads a flag once the snapshot has landed, proven by the always-on flag,
    // so a false result means the rule did not match rather than that the
    // snapshot was not there yet
    private func flagAfterSnapshot(_ key: String) async throws -> Bool {
        let landed = try await waitForFlag("always-on")
        XCTAssertTrue(landed, "the snapshot landed")
        return Coproduct.getBool(key, default: false)
    }

    private func hasSavedFix() -> Bool {
        !LocationStore().locationAttributes().isEmpty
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

    func testInitializeRestoresTheSavedDeviceLocationWhenPermissionAllowsIt() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        register(SourceFactory(), permitsSavedLocation: true)

        try await initialize(transport: GeoTransport())

        let matched = try await waitForFlag("near-saved")
        XCTAssertTrue(matched, "the saved fix seeds device_location at launch")
        XCTAssertFalse(Coproduct.getBool("near-fix", default: false))
        XCTAssertTrue(hasSavedFix())
    }

    func testInitializeDeletesTheSavedDeviceLocationWhenPermissionIsRevoked() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        register(SourceFactory(), permitsSavedLocation: false)

        try await initialize(transport: GeoTransport())

        XCTAssertFalse(hasSavedFix(), "a revoked permission deletes the saved fix")
        let matched = try await flagAfterSnapshot("near-saved")
        XCTAssertFalse(matched, "a revoked permission does not restore the saved fix")
    }

    func testInitializeKeepsButDoesNotRestoreTheSavedDeviceLocationWithoutLocationSupport() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        XCTAssertFalse(LocationRegistry.isRegistered)

        try await initialize(transport: GeoTransport())

        let matched = try await flagAfterSnapshot("near-saved")
        XCTAssertFalse(matched, "without location support the saved fix is not restored")
        XCTAssertEqual(
            LocationStore().locationAttributes(),
            ["device_location": .numberList([3.5, 4.5])],
            "without location support the saved fix stays on disk"
        )
    }

    private final class Box<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Value

        init(_ value: Value) {
            _value = value
        }

        var value: Value {
            get {
                lock.lock()
                defer { lock.unlock() }
                return _value
            }
            set {
                lock.lock()
                _value = newValue
                lock.unlock()
            }
        }
    }

    // Leaves the geo snapshot in the on-disk cache, so the next initialize
    // evaluates flags from the moment its instance becomes visible
    private func seedSnapshotCache() async throws {
        try await initialize(transport: GeoTransport())
        let landed = try await waitForFlag("always-on")
        XCTAssertTrue(landed, "the snapshot landed")
        await Coproduct.shutdown()
    }

    // Runs `body` on the initializing thread at the moment the new instance
    // becomes visible to readers, before initialize returns
    private func whenInstanceBecomesVisible(_ body: @escaping @Sendable () -> Void) -> NSObjectProtocol {
        let fired = Box(false)
        return NotificationCenter.default.addObserver(
            forName: .coproductDefaultInstanceReady,
            object: nil,
            queue: nil
        ) { _ in
            guard !fired.value else { return }
            fired.value = true
            body()
        }
    }

    func testTheSavedFixIsPresentWhenTheInstanceBecomesVisible() async throws {
        try await seedSnapshotCache()
        LocationStore().write(lat: 3.5, lng: 4.5)
        register(SourceFactory(), permitsSavedLocation: true)
        let firstRead = Box<Bool?>(nil)
        let token = whenInstanceBecomesVisible {
            firstRead.value = Coproduct.getBool("near-saved", default: false)
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try await initialize(transport: GeoTransport(delay: 5))

        XCTAssertEqual(
            firstRead.value,
            true,
            "the first read after the instance is visible already sees the saved fix"
        )
        XCTAssertTrue(Coproduct.getBool("near-saved", default: false))
    }

    func testALiveFixDuringInitializeIsNotOverwrittenByTheSavedFix() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        let factory = SourceFactory()
        register(factory, permitsSavedLocation: true)
        // The earliest a live fix can arrive is once the instance is visible
        let token = whenInstanceBecomesVisible {
            _ = Instances.shared.locationSource()
            factory.onFix?(1.5, 2.5)
        }
        defer { NotificationCenter.default.removeObserver(token) }

        try await initialize(transport: GeoTransport())

        let matchedLive = try await waitForFlag("near-fix")
        XCTAssertTrue(matchedLive, "the live fix is applied")
        // Give any late restore the chance to land before checking it did not
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(Coproduct.getBool("near-fix", default: false))
        XCTAssertFalse(
            Coproduct.getBool("near-saved", default: false),
            "the saved fix never replaces the live one"
        )
    }

    // A status read that misses the startup deadline neither restores nor
    // deletes the saved fix, and its late answer is never acted on. The check
    // is held until initialize returns, so returning at all proves the
    // deadline cut the wait short
    func testASlowPermissionCheckSkipsTheRestoreAndKeepsTheSavedFix() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        LocationRegistry.savedLocationCheckDeadlineForTesting = 0.1
        let check = HeldCheck(returns: true, finished: expectation(description: "check finished"))
        register(SourceFactory(), check: { check.run() })

        try await initialize(transport: GeoTransport())

        let restored = try await flagAfterSnapshot("near-saved")
        XCTAssertFalse(restored, "a check that missed the deadline does not restore")
        XCTAssertTrue(hasSavedFix(), "a check that missed the deadline keeps the saved fix")

        check.release()
        await fulfillment(of: [check.finished], timeout: 5)
        XCTAssertFalse(Coproduct.getBool("near-saved", default: false), "no late restore")
        XCTAssertTrue(hasSavedFix())
    }

    func testASlowDeniedPermissionCheckDoesNotDeleteTheSavedFix() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        LocationRegistry.savedLocationCheckDeadlineForTesting = 0.1
        let check = HeldCheck(returns: false, finished: expectation(description: "check finished"))
        register(SourceFactory(), check: { check.run() })

        try await initialize(transport: GeoTransport())
        check.release()
        await fulfillment(of: [check.finished], timeout: 5)

        XCTAssertTrue(hasSavedFix(), "a late denial is not acted on for this launch")
        let restored = try await flagAfterSnapshot("near-saved")
        XCTAssertFalse(restored)
    }

    // The deadline from setUp is long, so a check released well after the
    // default deadline still restores
    func testThePermissionCheckDeadlineIsInjectable() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        let check = HeldCheck(returns: true, finished: expectation(description: "check finished"))
        register(SourceFactory(), check: { check.run() })
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { check.release() }

        try await initialize(transport: GeoTransport())
        await fulfillment(of: [check.finished], timeout: 5)

        let restored = try await flagAfterSnapshot("near-saved")
        XCTAssertTrue(restored, "a read inside the deadline restores as before")
    }

    func testThePermissionCheckDoesNotRunWhenNothingIsSaved() async throws {
        let check = HeldCheck(returns: true, finished: expectation(description: "check finished"))
        check.finished.isInverted = true
        check.release()
        register(SourceFactory(), check: { check.run() })

        try await initialize(transport: GeoTransport())

        XCTAssertEqual(check.callCount, 0, "no saved fix means nothing to check")
        await fulfillment(of: [check.finished], timeout: 0.2)
    }

    func testTheLastRegisteredPermissionCheckWins() async throws {
        LocationStore().write(lat: 3.5, lng: 4.5)
        register(SourceFactory(), permitsSavedLocation: true)
        register(SourceFactory(), permitsSavedLocation: false)

        try await initialize(transport: GeoTransport())

        XCTAssertFalse(hasSavedFix())
    }

    func testOnRevokeDeletesTheSavedDeviceLocation() async throws {
        let factory = SourceFactory()
        register(factory)
        try await initialize(transport: GeoTransport())
        _ = try XCTUnwrap(Instances.shared.locationSource())
        let onFix = try XCTUnwrap(factory.onFix)
        onFix(1.5, 2.5)
        XCTAssertTrue(hasSavedFix())

        let onRevoke = try XCTUnwrap(factory.onRevoke)
        onRevoke()

        XCTAssertFalse(hasSavedFix(), "a revocation while running deletes the saved fix")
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
