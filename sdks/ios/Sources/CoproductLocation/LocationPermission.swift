import CoreLocation
import Foundation

/// The onboarding location step's permission handler. Answers with the
/// current status when the user has already decided, otherwise shows the
/// when-in-use prompt and answers with the decision
@MainActor
func requestLocationAccess() async -> String {
    let manager = CLLocationManager()
    let current = manager.authorizationStatus
    if current != .notDetermined {
        return locationStatus(current)
    }
    let requester = AuthorizationRequester(manager: manager)
    return locationStatus(await requester.requestAndAwaitDecision())
}

func locationStatus(_ status: CLAuthorizationStatus) -> String {
    switch status {
    case .authorizedWhenInUse, .authorizedAlways: return "granted"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "denied"
    }
}

/// Reads the app's current authorization without a delegate or a request, so
/// it never prompts and needs no run loop. Safe off the main thread
@Sendable
func currentLocationAuthorizationStatus() -> CLAuthorizationStatus {
    CLLocationManager().authorizationStatus
}

/// The check the core runs at initialize before restoring the saved fix
func savedLocationCheck(
    authorizationStatus: @escaping @Sendable () -> CLAuthorizationStatus
) -> @Sendable () -> Bool {
    { !revokesSavedLocation(authorizationStatus()) }
}

/// Denied and restricted mean the user or a policy turned location off.
/// Undecided keeps the saved fix, since an expired one-time grant reads that way
func revokesSavedLocation(_ status: CLAuthorizationStatus) -> Bool {
    status == .denied || status == .restricted
}
