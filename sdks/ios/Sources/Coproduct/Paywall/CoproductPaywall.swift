import SwiftUI
import UIKit
import WebKit

/// Reported through `onLoadError` when the paywall itself could not be
/// fetched -- never a blank or broken WebView.
public struct PaywallLoadError: Equatable, Sendable {
    public let message: String

    /// Reported when `appUserId` was omitted and the SDK has no anonymous id
    /// to fall back to, typically because `Coproduct.initialize` has not run.
    static let missingAppUserId = PaywallLoadError(
        message: "No app user id is available. Call Coproduct.initialize before showing the paywall, or pass appUserId."
    )
}

/// Flag-reading surface `prefetchPlacements` uses to resolve a placement flag
/// to a paywallId. The process-wide `Coproduct` flag surface backs the default
/// reader.
public protocol FlagReader {
    func getString(_ key: String, default defaultValue: String) -> String
}

/// Default `FlagReader` for `prefetchPlacements`, reading through the
/// process-wide `Coproduct` flag surface. A test injects a fake instead.
struct CoproductFlagReader: FlagReader {
    func getString(_ key: String, default defaultValue: String) -> String {
        Coproduct.getString(key, default: defaultValue)
    }
}

/// Renders and drives one resolved paywall: fetches it, loads its html into
/// a `WKWebView`, resolves and injects live StoreKit2 prices, and completes
/// a purchase or restore when the user taps a cta.
public struct CoproductPaywall: View {
    let paywallId: String
    let appUserId: String?
    let sdkKey: String
    let envSlug: String?
    let placementFlag: String?
    let onPurchaseResult: (@Sendable (PurchaseResult, [Entitlement]) -> Void)?
    let onPurchaseError: (@Sendable (PaywallPurchaseError) -> Void)?
    let onDismiss: (@Sendable () -> Void)?
    let onLoadError: (@Sendable (PaywallLoadError) -> Void)?
    let client: PaywallClient?
    let bridge: NativePaywallBridge?

    /// - Parameter appUserId: The id purchases and entitlements are recorded
    ///   against. Omitting it is recommended: the paywall then uses
    ///   `Coproduct.anonymousId`, and `Coproduct.identify` links that id to
    ///   the signed-in user on the server. If the app supplies its own id it
    ///   must be hard to guess (for example a random UUID, never an email
    ///   address or a sequential number), because the id alone decides whose
    ///   purchases and entitlements these are. When it is omitted and the SDK has no
    ///   anonymous id yet (`Coproduct.initialize` has not run), the paywall
    ///   reports a `PaywallLoadError` through `onLoadError`.
    /// - Parameter placementFlag: The placement flag `paywallId` was read
    ///   from. Pass it so the paywall's events and purchases record which
    ///   variation and experiment the user saw.
    public init(
        paywallId: String,
        appUserId: String? = nil,
        sdkKey: String,
        envSlug: String? = nil,
        placementFlag: String? = nil,
        onPurchaseResult: (@Sendable (PurchaseResult, [Entitlement]) -> Void)? = nil,
        onPurchaseError: (@Sendable (PaywallPurchaseError) -> Void)? = nil,
        onDismiss: (@Sendable () -> Void)? = nil,
        onLoadError: (@Sendable (PaywallLoadError) -> Void)? = nil,
        client: PaywallClient? = nil,
        bridge: NativePaywallBridge? = nil
    ) {
        self.paywallId = paywallId
        self.appUserId = appUserId
        self.sdkKey = sdkKey
        self.envSlug = envSlug
        self.placementFlag = placementFlag
        self.onPurchaseResult = onPurchaseResult
        self.onPurchaseError = onPurchaseError
        self.onDismiss = onDismiss
        self.onLoadError = onLoadError
        self.client = client
        self.bridge = bridge
    }

    public var body: some View {
        PaywallWebViewHost(
            paywallId: paywallId, appUserId: appUserId, sdkKey: sdkKey, envSlug: envSlug,
            placementFlag: placementFlag,
            onPurchaseResult: onPurchaseResult, onPurchaseError: onPurchaseError,
            onDismiss: onDismiss, onLoadError: onLoadError,
            client: client ?? HttpPaywallClient(sdkKey: sdkKey, envSlug: envSlug),
            bridge: bridge ?? StoreKitPaywallBridge()
        )
    }

    /// The id the paywall records purchases against: the app-supplied one when
    /// given, otherwise this install's anonymous id. `nil` when neither exists.
    nonisolated static func resolveAppUserId(_ appUserId: String?, anonymousId: @autoclosure () -> String?) -> String? {
        appUserId ?? anonymousId()
    }

    /// Loads the platform script bundled as this package's own generated
    /// source. Stays `async`-shaped for call-site parity with RN/Flutter's
    /// `loadPlatformScript`, even though this implementation does zero I/O.
    public static func loadPlatformScript() async -> String {
        paywallPlatformScriptJs
    }

    /// Fetches a paywall's snapshot into the process-level cache so a later
    /// `CoproductPaywall` for the same id and environment opens without a
    /// network round-trip. Best-effort; safe to call more than once.
    public static func prefetch(
        paywallId: String,
        sdkKey: String,
        envSlug: String? = nil,
        client: PaywallClient? = nil
    ) async {
        let client = client ?? HttpPaywallClient(sdkKey: sdkKey, envSlug: envSlug)
        await snapshotCache.warm(snapshotCacheKey(paywallId, envSlug)) {
            await client.fetchPaywall(paywallId)
        }
    }

    /// Warms every paywall the given placement flags resolve to, reading each
    /// paywallId through `client` (the flag surface by default) so targeting is
    /// respected. Best-effort.
    public static func prefetchPlacements(
        flagKeys: [String],
        sdkKey: String,
        envSlug: String? = nil,
        client: FlagReader? = nil,
        paywallClient: PaywallClient? = nil
    ) async {
        let reader: FlagReader = client ?? CoproductFlagReader()
        let paywallClient = paywallClient ?? HttpPaywallClient(sdkKey: sdkKey, envSlug: envSlug)
        var seen = Set<String>()
        await withTaskGroup(of: Void.self) { group in
            for flagKey in flagKeys {
                let paywallId = reader.getString(flagKey, default: "")
                if paywallId.isEmpty || seen.contains(paywallId) { continue }
                seen.insert(paywallId)
                group.addTask {
                    await snapshotCache.warm(snapshotCacheKey(paywallId, envSlug)) {
                        await paywallClient.fetchPaywall(paywallId)
                    }
                }
            }
        }
    }
}

/// Owns the `WKWebView` and its navigation delegate, fetches the paywall,
/// and drives a `PaywallRuntime`. A `UIViewRepresentable` rather than a
/// plain `View` body because `WKWebView` is a `UIView`, not SwiftUI-native.
struct PaywallWebViewHost: UIViewRepresentable {
    let paywallId: String
    let appUserId: String?
    let sdkKey: String
    let envSlug: String?
    let placementFlag: String?
    let onPurchaseResult: (@Sendable (PurchaseResult, [Entitlement]) -> Void)?
    let onPurchaseError: (@Sendable (PaywallPurchaseError) -> Void)?
    let onDismiss: (@Sendable () -> Void)?
    let onLoadError: (@Sendable (PaywallLoadError) -> Void)?
    let client: PaywallClient
    let bridge: NativePaywallBridge

    func makeCoordinator() -> Coordinator {
        Coordinator(
            paywallId: paywallId, appUserId: appUserId, envSlug: envSlug, placementFlag: placementFlag,
            onPurchaseResult: onPurchaseResult, onPurchaseError: onPurchaseError,
            onDismiss: onDismiss, onLoadError: onLoadError, client: client, bridge: bridge
        )
    }

    // The WebView is mounted hidden and transparent beneath a spinner, and
    // revealed only once it has painted and had packages applied (see
    // Coordinator.reveal), so the user never sees a white flash or a price-less frame.
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear

        let webView = WKWebView()
        webView.navigationDelegate = context.coordinator
        // Transparent so the hidden WebView's blank first paint is never a
        // white flash; the html paints its own background once loaded.
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.alpha = 0
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)

        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(spinner)

        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            spinner.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        context.coordinator.attach(webView: webView, spinner: spinner)
        return container
    }

    func updateUIView(_: UIView, context _: Context) {}

    /// Reports `paywall_closed` when the view leaves the screen without a
    /// dismiss tap.
    static func dismantleUIView(_: UIView, coordinator: Coordinator) {
        coordinator.close()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        private let paywallId: String
        private let appUserId: String?
        private let envSlug: String?
        private let placementFlag: String?
        private let onPurchaseResult: (@Sendable (PurchaseResult, [Entitlement]) -> Void)?
        private let onPurchaseError: (@Sendable (PaywallPurchaseError) -> Void)?
        private let onDismiss: (@Sendable () -> Void)?
        private let onLoadError: (@Sendable (PaywallLoadError) -> Void)?
        private let client: PaywallClient
        private let bridge: NativePaywallBridge
        private weak var webView: WKWebView?
        private weak var spinner: UIActivityIndicatorView?
        private var runtime: PaywallRuntime?
        private var loadedSnapshot: PaywallSnapshot?
        private var revealed = false
        private var revealTask: Task<Void, Never>?

        init(
            paywallId: String, appUserId: String?, envSlug: String?, placementFlag: String?,
            onPurchaseResult: (@Sendable (PurchaseResult, [Entitlement]) -> Void)?,
            onPurchaseError: (@Sendable (PaywallPurchaseError) -> Void)?,
            onDismiss: (@Sendable () -> Void)?,
            onLoadError: (@Sendable (PaywallLoadError) -> Void)?,
            client: PaywallClient, bridge: NativePaywallBridge
        ) {
            self.paywallId = paywallId
            self.appUserId = appUserId
            self.envSlug = envSlug
            self.placementFlag = placementFlag
            self.onPurchaseResult = onPurchaseResult
            self.onPurchaseError = onPurchaseError
            self.onDismiss = onDismiss
            self.onLoadError = onLoadError
            self.client = client
            self.bridge = bridge
        }

        /// Reports `paywall_closed` once. Safe to call more than once.
        func close() {
            runtime?.close()
        }

        func attach(webView: WKWebView, spinner: UIActivityIndicatorView) {
            self.webView = webView
            self.spinner = spinner
            Task { await boot() }
        }

        /// Reveals the finished paywall in one cut from the spinner. Idempotent:
        /// the first of paint, prices, or the hang guard wins.
        private func reveal() {
            guard !revealed else { return }
            revealed = true
            revealTask?.cancel()
            revealTask = nil
            spinner?.stopAnimating()
            spinner?.isHidden = true
            webView?.alpha = 1
        }

        private func boot() async {
            // Resolved here rather than at view init so an initialize that
            // finishes between building the view and mounting it still counts
            guard let appUserId = CoproductPaywall.resolveAppUserId(appUserId, anonymousId: Coproduct.anonymousId) else {
                onLoadError?(.missingAppUserId)
                return
            }
            let snapshot = await snapshotCache.resolve(snapshotCacheKey(paywallId, envSlug)) { [client, paywallId] in
                await client.fetchPaywall(paywallId)
            }
            guard let snapshot else {
                onLoadError?(PaywallLoadError(message: "Paywall not found for this environment."))
                return
            }
            loadedSnapshot = snapshot

            let runtime = PaywallRuntime(
                bridge: bridge, client: client, appUserId: appUserId,
                setPackages: { [weak self] packages in await self?.injectPackages(packages) },
                onPurchaseResult: { [weak self] result, entitlements in
                    // `PaywallRuntime` holds these as plain synchronous
                    // `@Sendable` closures with no actor affinity, but the
                    // work they do here (reporting into the WebView,
                    // invoking the host callback) belongs on the
                    // `@MainActor`-isolated coordinator -- hop over with a
                    // `Task` rather than widening the Coordinator's own
                    // isolation.
                    guard let self else { return }
                    Task { @MainActor in
                        self.report(state: Self.resultState(for: result))
                        self.onPurchaseResult?(result, entitlements)
                    }
                },
                onPurchaseError: { [weak self] error in
                    guard let self else { return }
                    Task { @MainActor in
                        self.report(state: "fail")
                        self.onPurchaseError?(error)
                    }
                },
                onDismiss: { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in self.onDismiss?() }
                },
                analytics: FfiPaywallAnalytics(),
                placementFlag: placementFlag
            )
            self.runtime = runtime

            let shellHtml = PaywallShellAssembler.assemble(
                bodyHtml: snapshot.html, platformScriptJs: await CoproductPaywall.loadPlatformScript()
            )
            webView?.loadHTMLString(shellHtml, baseURL: nil)

            // Hang guard only: reveal is driven by paint (didFinish) or packages
            // (injectPackages), never a fixed delay. This fires only if the
            // WebView never finishes, so a hung load reveals instead of spinning.
            revealTask?.cancel()
            revealTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                self?.reveal()
            }
        }

        private static func resultState(for result: PurchaseResult) -> (state: String, message: String?) {
            switch result.outcome {
            case .success: return ("success", nil)
            case .pending: return ("cancel", "Waiting for approval.")
            case .cancelled: return ("cancel", nil)
            }
        }

        private func report(state: (state: String, message: String?)) {
            reportToWebView(state: state.state, message: state.message)
        }

        private func report(state: String) {
            reportToWebView(state: state, message: nil)
        }

        private func reportToWebView(state: String, message: String?) {
            webView?.evaluateJavaScript(
                "window.__coproductOnPurchaseResult__(\(jsLiteral(state)), \(jsLiteral(message)));"
            )
        }

        private func injectPackages(_ packages: [String: PaywallPackageRuntime]) async {
            guard let data = try? JSONEncoder().encode(packages), let json = String(data: data, encoding: .utf8) else { return }
            // Explicit `completionHandler: nil` disambiguates from the
            // `async throws` overload of `evaluateJavaScript`, keeping this
            // call fire-and-forget like `reportToWebView`.
            webView?.evaluateJavaScript("window.__coproductSetPackages__(\(json));", completionHandler: nil)
            reveal()
        }

        /// Encodes a Swift string as a properly escaped JS string literal
        /// (quotes, backslashes, newlines) for embedding directly in an
        /// `evaluateJavaScript` call, or `"null"` for a `nil` message.
        private func jsLiteral(_ value: String?) -> String {
            guard let value else { return "null" }
            guard let data = try? JSONEncoder().encode(value), let literal = String(data: data, encoding: .utf8) else {
                return "null"
            }
            return literal
        }

        // Package injection runs JS against the page's own global, so it must
        // wait for the inline <script> to have actually executed -- firing
        // right after loadHTMLString returns (before the WebView has
        // painted) races a cold WebView's first paint and can silently
        // miss, especially since a cached StoreKit price can resolve
        // faster than that paint.
        func webView(_: WKWebView, didFinish _: WKNavigation!) {
            // Reveal if packages have not already; injectPackages reveals sooner.
            reveal()
            guard let snapshot = loadedSnapshot, let runtime else { return }
            Task { await runtime.onSnapshotLoaded(snapshot) }
        }

        func webView(
            _: WKWebView, decidePolicyFor navigationAction: WKNavigationAction
        ) async -> WKNavigationActionPolicy {
            let url = navigationAction.request.url?.absoluteString ?? ""
            guard url.hasPrefix("coproduct-action:") else { return .allow }
            Task { await runtime?.handleNavigationRequest(url) }
            return .cancel
        }
    }
}
