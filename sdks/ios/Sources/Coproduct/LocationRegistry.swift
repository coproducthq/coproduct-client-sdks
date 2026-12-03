import Foundation

/// Live device location as the core consumes it. The location product
/// supplies the implementation, so the core carries no location framework
/// code and an app that never adds that product ships none
package protocol LocationSource: AnyObject, Sendable {
    /// Request permission and, if granted, start publishing fixes. Returns
    /// whether permission was granted
    func enable() async -> Bool
    /// Enable and set the repeating refresh interval in seconds. Returns
    /// whether permission was granted
    func setInterval(_ seconds: TimeInterval) async -> Bool
    /// Read one fix on demand, ignored until enabled
    func refreshNow() async
    /// Stop for good when the instance that owns this source shuts down
    func cancel()
}

/// Where the location product plugs into the core. It registers a factory for
/// the live source and the onboarding permission handler. Nothing here looks a
/// class up at runtime, so the only way in is an explicit registration
package enum LocationRegistry {
    package typealias MakeSource = @Sendable (
        _ onFix: @escaping @Sendable (Double, Double) -> Void
    ) -> any LocationSource
    package typealias RequestPermission = @Sendable () async -> String

    private static let lock = NSLock()
    nonisolated(unsafe) private static var makeSource: MakeSource?
    nonisolated(unsafe) private static var requestPermission: RequestPermission?

    /// The last registration wins, so registering the same closures again is
    /// harmless and a test can swap in stubs. `makeSource` runs while the core
    /// holds its instance lock, so it must only construct the source and never
    /// call back into the SDK
    package static func register(
        makeSource: @escaping MakeSource,
        requestPermission: @escaping RequestPermission
    ) {
        lock.lock()
        defer { lock.unlock() }
        Self.makeSource = makeSource
        Self.requestPermission = requestPermission
    }

    package static var isRegistered: Bool {
        lock.lock()
        defer { lock.unlock() }
        return makeSource != nil
    }

    package static func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        makeSource = nil
        requestPermission = nil
    }

    static func registeredMakeSource() -> MakeSource? {
        lock.lock()
        defer { lock.unlock() }
        return makeSource
    }

    static func registeredPermissionHandler() -> RequestPermission? {
        lock.lock()
        defer { lock.unlock() }
        return requestPermission
    }
}
