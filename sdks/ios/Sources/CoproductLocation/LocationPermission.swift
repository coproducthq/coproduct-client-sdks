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
