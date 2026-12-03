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
    /// `onFix` publishes and saves a fix. `onRevoke` deletes the saved fix once
    /// the source finds permission denied or restricted
    package typealias MakeSource = @Sendable (
        _ onFix: @escaping @Sendable (Double, Double) -> Void,
        _ onRevoke: @escaping @Sendable () -> Void
    ) -> any LocationSource
    package typealias RequestPermission = @Sendable () async -> String
    /// Whether permission still allows using the saved fix. It reads the
    /// current status only, so it never prompts
    package typealias PermitsSavedLocation = @Sendable () -> Bool

    private static let lock = NSLock()
    nonisolated(unsafe) private static var makeSource: MakeSource?
    nonisolated(unsafe) private static var requestPermission: RequestPermission?
    nonisolated(unsafe) private static var permitsSavedLocation: PermitsSavedLocation?
    nonisolated(unsafe) private static var savedLocationCheckDeadlineOverride: TimeInterval?

    /// Replaces the startup deadline for the saved-location check in tests
    static var savedLocationCheckDeadlineForTesting: TimeInterval? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return savedLocationCheckDeadlineOverride
        }
        set {
            lock.lock()
            savedLocationCheckDeadlineOverride = newValue
            lock.unlock()
        }
    }

    /// The last registration wins, so registering the same closures again is
    /// harmless and a test can swap in stubs. `makeSource` runs while the core
    /// holds its instance lock, so it must only construct the source and never
    /// call back into the SDK. `permitsSavedLocation` runs during initialize,
    /// off the main thread, so it must be safe there and never call back into
    /// the SDK either
    package static func register(
        makeSource: @escaping MakeSource,
        requestPermission: @escaping RequestPermission,
        permitsSavedLocation: @escaping PermitsSavedLocation
    ) {
        lock.lock()
        defer { lock.unlock() }
        Self.makeSource = makeSource
        Self.requestPermission = requestPermission
        Self.permitsSavedLocation = permitsSavedLocation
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
        permitsSavedLocation = nil
        savedLocationCheckDeadlineOverride = nil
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

    static func registeredSavedLocationCheck() -> PermitsSavedLocation? {
        lock.lock()
        defer { lock.unlock() }
        return permitsSavedLocation
    }

    /// How long initialize waits for the saved-location check before it
    /// launches without the saved fix. A normal read takes a few milliseconds.
    /// Right after the device boots it can take seconds
    static let savedLocationCheckDeadline: TimeInterval = 0.1

    enum SavedLocationPermission: Equatable {
        case unregistered
        case permitted
        case revoked
        case timedOut
    }

    /// Runs the registered check on a background queue and waits up to the
    /// deadline. A check that misses it keeps running, but its answer is
    /// dropped, so a slow read can't restore or delete anything later
    static func savedLocationPermission() async -> SavedLocationPermission {
        guard let check = registeredSavedLocationCheck() else { return .unregistered }
        let deadline = savedLocationCheckDeadlineForTesting ?? savedLocationCheckDeadline
        return await withCheckedContinuation { continuation in
            let gate = ResumeOnce(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                gate.resume(check() ? .permitted : .revoked)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + deadline) {
                gate.resume(.timedOut)
            }
        }
    }
}

// Resumes a continuation with whichever answer arrives first and ignores the rest
private final class ResumeOnce<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
