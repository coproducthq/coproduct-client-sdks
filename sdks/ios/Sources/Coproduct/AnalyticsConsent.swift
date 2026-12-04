import Foundation
#if canImport(AppTrackingTransparency)
import AppTrackingTransparency
#endif

/// The user's answer to Apple's App Tracking Transparency prompt, reduced to
/// whether it lets analytics events leave the device
enum TrackingAuthorization: Sendable {
    case allowed
    case refused
}

/// Reads the App Tracking Transparency status. Reading it never shows the
/// prompt and needs no usage description in the host's Info.plist
enum SystemTrackingAuthorization {
    static func current() -> TrackingAuthorization {
        #if canImport(AppTrackingTransparency)
        switch ATTrackingManager.trackingAuthorizationStatus {
        case .denied, .restricted:
            return .refused
        case .authorized, .notDetermined:
            // An unanswered prompt does not stop events. Only a refusal does
            return .allowed
        @unknown default:
            return .allowed
        }
        #else
        return .allowed
        #endif
    }
}

/// Decides whether analytics may be sent. Events go out only while the host
/// allows analytics and, when `respectsTrackingAuthorization` is set, the user
/// has not refused tracking. The decision reaches the core through `apply`,
/// which turns collection off and drops queued events whenever it turns false
final class AnalyticsConsent: @unchecked Sendable {
    private let respectsTrackingAuthorization: Bool
    private let readTracking: @Sendable () -> TrackingAuthorization
    private let lock = NSLock()
    private var hostEnabled: Bool
    private var tracking: TrackingAuthorization
    private var applied: Bool
    private var apply: (@Sendable (Bool) -> Void)?
    private var observer: NSObjectProtocol?
    private var stopped = false

    init(
        hostEnabled: Bool,
        respectsTrackingAuthorization: Bool,
        readTracking: @escaping @Sendable () -> TrackingAuthorization = SystemTrackingAuthorization.current
    ) {
        self.hostEnabled = hostEnabled
        self.respectsTrackingAuthorization = respectsTrackingAuthorization
        self.readTracking = readTracking
        self.tracking = respectsTrackingAuthorization ? readTracking() : .allowed
        self.applied = hostEnabled && tracking == .allowed
    }

    /// Whether analytics may be sent right now. The core starts with this value
    var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return effectiveLocked()
    }

    /// Hand decisions to `apply` from now on, and re-check the tracking answer
    /// each time the app becomes active. Closing Apple's prompt makes the app
    /// active again, so a fresh answer takes effect at once
    func start(apply: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        guard !stopped, self.apply == nil else {
            lock.unlock()
            return
        }
        self.apply = apply
        if respectsTrackingAuthorization {
            observer = NotificationCenter.default.addObserver(
                forName: HostTimer.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in self?.refreshTracking() }
        }
        lock.unlock()
        // The answer may have changed between init and start
        refreshTracking()
    }

    /// Record the host's own on or off choice
    func setHostEnabled(_ enabled: Bool) {
        lock.lock()
        hostEnabled = enabled
        lock.unlock()
        publish()
    }

    /// Read the tracking answer again and pass on any change
    func refreshTracking() {
        guard respectsTrackingAuthorization else { return }
        let answer = readTracking()
        lock.lock()
        tracking = answer
        lock.unlock()
        publish()
    }

    func stop() {
        lock.lock()
        stopped = true
        apply = nil
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        lock.unlock()
    }

    private func effectiveLocked() -> Bool {
        hostEnabled && tracking == .allowed
    }

    // Calls apply only when the decision changed, so a repeated foreground does
    // not touch the core
    private func publish() {
        lock.lock()
        let effective = effectiveLocked()
        guard !stopped, let apply, effective != applied else {
            lock.unlock()
            return
        }
        applied = effective
        lock.unlock()
        apply(effective)
    }
}
