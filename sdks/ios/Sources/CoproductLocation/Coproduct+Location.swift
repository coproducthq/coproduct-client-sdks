import Coproduct
import CoreLocation
import Foundation

extension Coproduct {
    /// Turn on location support from the CoproductLocation product. Call it once
    /// at launch, before `initialize`, so the last saved location is restored.
    /// It also works after `initialize`, calling it again is harmless, and it
    /// shows no prompt. Without it, onboarding location steps answer "denied"
    public static func registerLocationSupport() {
        registerLocationSupport(authorizationStatus: currentLocationAuthorizationStatus)
    }

    /// Registration with the status read injectable, so a test can fake each
    /// status without touching real authorization
    static func registerLocationSupport(
        authorizationStatus: @escaping @Sendable () -> CLAuthorizationStatus
    ) {
        // The factory runs while the SDK holds its instance lock, so it only
        // constructs the monitor and never calls back into the SDK
        LocationRegistry.register(
            makeSource: {
                LocationMonitor(onFix: $0, onRevoke: $1, authorizationStatus: authorizationStatus)
            },
            requestPermission: requestLocationAccess,
            permitsSavedLocation: savedLocationCheck(authorizationStatus: authorizationStatus)
        )
    }

    /// Turn on GPS geo-fence targeting. Requests OS location permission (the first
    /// and only prompt), then starts a foreground refresh loop at the default
    /// 2-minute cadence, publishing `device_location` so geo-fence rules evaluate
    /// live. Opt-in: nothing happens until the host calls this. Returns whether
    /// permission was granted. A call before initialize logs and returns false.
    @discardableResult
    public static func enableLocation() async -> Bool {
        registerLocationSupport()
        guard let monitor = Instances.shared.locationSource() else {
            NSLog("[Coproduct] enableLocation called before initialize")
            return false
        }
        return await monitor.enable()
    }

    /// Set the foreground refresh interval in seconds, enabling location if it was
    /// not already. `0` takes a single fix without a repeating loop; values below a
    /// 30-second floor are clamped. Returns whether permission was granted.
    @discardableResult
    public static func setLocationUpdateInterval(_ seconds: TimeInterval) async -> Bool {
        registerLocationSupport()
        guard let monitor = Instances.shared.locationSource() else {
            NSLog("[Coproduct] setLocationUpdateInterval called before initialize")
            return false
        }
        return await monitor.setInterval(seconds)
    }

    /// Read one GPS fix on demand and publish it. A no-op until location has been
    /// enabled.
    public static func refreshLocation() async {
        registerLocationSupport()
        await Instances.shared.locationSource()?.refreshNow()
    }
}
