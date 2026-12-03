import Coproduct
import CoproductLocation
import OSLog
import SwiftUI

private let consumerLogger = Logger(
    subsystem: "app.coproduct.consumer.ios",
    category: "ConsumerStatus"
)

// Artifact-linked consumer test. Exercises the public surface
// against the packaged release fixture, using the default host implementations
// (URLSessionTransport plus KeychainSecureStore). No live server is required.
// The canonical status line is emitted via public OSLog so the build gate and
// manual verification can grep it from the simulator log stream
struct ContentView: View {
    @CoproductFlag("new-checkout", default: false) var newCheckout: Bool

    @State private var ready = false
    @State private var state: ProviderState = .notReady
    @State private var snapshotVersion: UInt64 = 0
    @State private var flagValue = false
    @State private var observerRegistered = false
    @State private var observation: FlagObservation<Bool>?

    var body: some View {
        VStack(spacing: 12) {
            Text("Coproduct iOS consumer")
                .font(.title)
            Text("SDK ready: \(ready ? "yes" : "no")")
            Text("state: \(String(describing: state))")
            Text("snapshot.version: \(snapshotVersion)")
            Text("new-checkout = \(newCheckout ? "on" : "off")")
            Text("getBool: \(flagValue ? "true" : "false")")
            Text("Observer registered: \(observerRegistered ? "yes" : "no")")
            Button("identify('alice')") {
                Coproduct.identify(userId: "alice")
                state = Coproduct.state
            }
        }
        .padding()
        .task {
            guard !ready else { return }

            // A release gate points the app at a local fixture server through
            // these variables. Without them the app keeps its dummy key and the
            // production defaults
            let environment = ProcessInfo.processInfo.environment
            let sdkKey = environment["COPRODUCT_SDK_KEY"] ?? "cpk_mob_0123456789abcdefghjkmnpqrstvwxyz"
            var config = CoproductConfig()
            if let apiBaseUrl = environment["COPRODUCT_API_BASE_URL"] {
                config.apiBaseUrl = apiBaseUrl
            }
            if let endpoint = environment["COPRODUCT_ENDPOINT"] {
                config.endpoint = endpoint
            }

            // The README tells developers to register location support at
            // launch, before initialize
            Coproduct.registerLocationSupport()

            do {
                try await Coproduct.initialize(sdkKey: sdkKey, config: config)
                ready = true
            } catch {
                state = .fatal
                consumerLogger.notice(
                    "COPRODUCT_IOS_CONSUMER_STATUS ready=false state=fatal getBool=false observerRegistered=false"
                )
                await logPermissionStatus()
                return
            }

            state = Coproduct.state
            snapshotVersion = Coproduct.snapshot.version
            flagValue = Coproduct.getBool("new-checkout", default: false)

            let obs = Coproduct.observe("new-checkout", default: false)
            observation = obs
            observerRegistered = true

            let statusLine = "COPRODUCT_IOS_CONSUMER_STATUS ready=\(ready) state=\(String(describing: state)) getBool=\(flagValue) observerRegistered=\(observerRegistered)"
            consumerLogger.notice("\(statusLine, privacy: .public)")
            await logPermissionStatus()
        }
    }

    // Reports what an onboarding location step would get, so the gate can
    // check whether location support is wired into this app
    private func logPermissionStatus() async {
        let status: String
        do {
            status = try await PermissionBridge.requestPermission("location")["status"] ?? "missing"
        } catch {
            status = "error"
        }
        let permissionLine = "COPRODUCT_IOS_PERMISSION_STATUS location=\(status)"
        consumerLogger.notice("\(permissionLine, privacy: .public)")
    }
}

#Preview {
    ContentView()
}
