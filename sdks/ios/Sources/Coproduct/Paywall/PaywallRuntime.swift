import Foundation

/// Why a purchase or restore could not be completed. `.unresolvedProduct`:
/// the tapped `packageKey` has no configured iOS product id, so no native
/// call was attempted. `.serverRejected`: the native purchase succeeded
/// but `/v1/purchases` rejected it (carries the server's own error code
/// when present). `.networkError`: a transport failure recording an
/// already-completed purchase.
public enum PaywallPurchaseErrorReason: Equatable, Sendable {
    case unresolvedProduct
    case serverRejected(serverCode: String?)
    case networkError
}

public struct PaywallPurchaseError: Equatable, Sendable {
    public let reason: PaywallPurchaseErrorReason
}

/// Whether a `coproduct-action:` navigation should be swallowed (a
/// recognized action, already dispatched) or allowed to proceed as real
/// navigation (anything else). A separate type from onboarding's own
/// decision enum, not shared, so the two modules stay independently
/// testable and excisable.
enum PaywallNavigationDecision: Equatable, Sendable {
    case prevent
    case navigate
}

/// Owns everything native does for one paywall session: resolving and
/// injecting packages (price plus eligible intro offer) after load, and
/// intercepting purchase/restore/dismiss taps. Deliberately does not
/// construct or hold a WebView instance itself, so this logic stays
/// unit-testable without a real WebView.
final class PaywallRuntime: @unchecked Sendable {
    private let bridge: NativePaywallBridge
    private let client: PaywallClient
    private let appUserId: String
    private let platform: String
    private let setPackages: @Sendable ([String: PaywallPackageRuntime]) async -> Void
    private let onPurchaseResult: @Sendable (PurchaseResult, [Entitlement]) -> Void
    private let onPurchaseError: @Sendable (PaywallPurchaseError) -> Void
    private let onDismiss: @Sendable () -> Void
    private var snapshot: PaywallSnapshot?

    /// Where the session's paywall events go. `nil` records nothing.
    private let analytics: GuardedPaywallAnalytics?
    /// The placement flag the paywall was resolved from, recorded on the
    /// impression so the core can tag the view with the variation it served.
    private let placementFlag: String?
    private let uptimeMs: @Sendable () -> Int
    // Guards the view state below, which taps and the view's teardown can
    // reach from different threads. No critical section awaits.
    private let lock = NSLock()
    private var presentation: PaywallPresentation?
    private var shownAtMs = 0
    private var began = false
    private var closed = false

    init(
        bridge: NativePaywallBridge,
        client: PaywallClient,
        appUserId: String,
        platform: String = "IOS",
        setPackages: @escaping @Sendable ([String: PaywallPackageRuntime]) async -> Void,
        onPurchaseResult: @escaping @Sendable (PurchaseResult, [Entitlement]) -> Void,
        onPurchaseError: @escaping @Sendable (PaywallPurchaseError) -> Void,
        onDismiss: @escaping @Sendable () -> Void,
        analytics: PaywallAnalytics? = nil,
        placementFlag: String? = nil,
        uptimeMs: @escaping @Sendable () -> Int = { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
    ) {
        self.bridge = bridge
        self.client = client
        self.appUserId = appUserId
        self.platform = platform
        self.setPackages = setPackages
        self.onPurchaseResult = onPurchaseResult
        self.onPurchaseError = onPurchaseError
        self.onDismiss = onDismiss
        self.analytics = analytics.map { GuardedPaywallAnalytics($0) }
        self.placementFlag = placementFlag
        self.uptimeMs = uptimeMs
    }

    /// Resolves a package (price plus eligible intro offer) for every cta
    /// with a known product id, then hands the whole map to `setPackages` in
    /// one call. Resolution fans out concurrently -- each `packageFor` call
    /// awaits StoreKit's `isEligibleForIntroOffer`, so resolving serially
    /// made a multi-cta paywall reveal as slowly as the sum of every cta
    /// instead of the slowest one. A cta with no resolvable product id, or
    /// whose `packageFor` call fails, is silently skipped -- the server never
    /// renders a price for it either.
    ///
    /// The first call also records the paywall impression and starts timing
    /// the view. A later call, such as a page that finishes loading again, is
    /// the same view and records no second impression.
    func onSnapshotLoaded(_ snapshot: PaywallSnapshot) async {
        self.snapshot = snapshot
        beginPresentation(for: snapshot)
        let resolvable: [(packageKey: String, productId: String, kind: PackageKind)] = snapshot.content.ctas.compactMap { cta in
            guard let productId = snapshot.packages[cta.packageKey]?.iosProductId else { return nil }
            let kind = snapshot.packages[cta.packageKey]?.kind ?? .subscription
            return (cta.packageKey, productId, kind)
        }
        let resolved = await withTaskGroup(of: (String, PaywallPackageRuntime)?.self) { group in
            for entry in resolvable {
                group.addTask { [bridge] in
                    guard let pkg = try? await bridge.packageFor(entry.productId, kind: entry.kind) else { return nil }
                    return (entry.packageKey, pkg)
                }
            }
            var results: [(String, PaywallPackageRuntime)] = []
            for await result in group {
                guard let result else { continue }
                results.append(result)
            }
            return results
        }
        let packages = Dictionary(uniqueKeysWithValues: resolved)
        guard !packages.isEmpty else { return }
        await setPackages(packages)
    }

    func handleNavigationRequest(_ url: String) async -> PaywallNavigationDecision {
        guard let action = parsePaywallAction(url) else { return .navigate }
        switch action {
        case let .purchase(packageKey):
            report("paywall_action_tapped", PaywallEventDetail(actionId: "purchase", packageKey: packageKey))
            await handlePurchase(packageKey: packageKey)
        case .restore:
            report("paywall_action_tapped", PaywallEventDetail(actionId: "restore"))
            await handleRestore()
        case .dismiss:
            report("paywall_action_tapped", PaywallEventDetail(actionId: "dismiss"))
            close()
            onDismiss()
        }
        return .prevent
    }

    private func handlePurchase(packageKey: String) async {
        guard let packageRef = snapshot?.packages[packageKey], let productId = packageRef.iosProductId else {
            report("purchase_result", PaywallEventDetail(packageKey: packageKey, purchaseResult: "fail"))
            onPurchaseError(PaywallPurchaseError(reason: .unresolvedProduct))
            return
        }
        let result: PurchaseResult
        do {
            result = try await bridge.purchaseForUser(productId, kind: packageRef.kind, appUserId: appUserId)
        } catch {
            // A cancelled task is not a failed purchase, so it reports no result
            if error is CancellationError || Task.isCancelled { return }
            report("purchase_result", PaywallEventDetail(packageKey: packageKey, productId: productId, purchaseResult: "fail"))
            onPurchaseError(PaywallPurchaseError(reason: .networkError))
            return
        }
        // A pending purchase has no result yet, so it reports none
        let storeResult: String? = switch result.outcome {
        case .success: "success"
        case .cancelled: "cancel"
        case .pending: nil
        }
        if let storeResult {
            report("purchase_result", PaywallEventDetail(
                packageKey: packageKey, productId: productId, transactionId: result.transactionId, purchaseResult: storeResult
            ))
        }
        guard result.outcome == .success else {
            onPurchaseResult(result, [])
            return
        }

        let entitlements: [Entitlement]
        do {
            entitlements = try await record(
                storeProductId: productId,
                storeTransactionId: result.transactionId ?? "",
                purchaseDate: result.purchaseDate ?? Date(),
                expiresDate: result.expirationDate,
                signedTransaction: result.signedTransaction,
                purchaseToken: result.purchaseToken,
                attribution: attribution
            )
        } catch let error as PaywallServerError {
            onPurchaseError(PaywallPurchaseError(reason: .serverRejected(serverCode: error.code)))
            return
        } catch {
            // StoreKit already charged the user by this point (outcome ==
            // .success, above) -- a transport failure reporting that
            // purchase must still surface a terminal callback.
            onPurchaseError(PaywallPurchaseError(reason: .networkError))
            return
        }
        // Outside the do/catch: a throwing onPurchaseResult callback must
        // never be misattributed as .networkError by the catch above.
        onPurchaseResult(result, entitlements)
    }

    private func handleRestore() async {
        guard let transactions = try? await bridge.restore() else {
            onPurchaseError(PaywallPurchaseError(reason: .networkError))
            return
        }
        guard !transactions.isEmpty else {
            // Nothing to restore is a legitimate, successful outcome.
            onPurchaseResult(PurchaseResult(outcome: .success), [])
            return
        }

        // recordPurchase recomputes and returns this appUserId's FULL
        // entitlement set from every active transaction on each call (not
        // an incremental diff), so the last successful call's result
        // already reflects every transaction recorded earlier in this
        // loop -- no merging across calls needed.
        var entitlements: [Entitlement] = []
        var anyRecorded = false
        for transaction in transactions {
            // Restores are not attributed: they recover an earlier purchase
            // rather than one this paywall view produced
            guard let result = try? await record(
                storeProductId: transaction.productId,
                storeTransactionId: transaction.transactionId,
                purchaseDate: transaction.purchaseDate,
                expiresDate: transaction.expirationDate,
                signedTransaction: transaction.signedTransaction,
                purchaseToken: transaction.purchaseToken,
                attribution: nil
            ) else { continue }
            entitlements = result
            anyRecorded = true
        }
        guard anyRecorded else {
            onPurchaseError(PaywallPurchaseError(reason: .networkError))
            return
        }
        onPurchaseResult(PurchaseResult(outcome: .success), entitlements)
    }

    /// Sends the paywall view and the store's proof when the client can carry
    /// them. A client written before attribution existed sends the proof
    /// alone.
    private func record(
        storeProductId: String,
        storeTransactionId: String,
        purchaseDate: Date,
        expiresDate: Date?,
        signedTransaction: String?,
        purchaseToken: String?,
        attribution: PurchaseAttribution?
    ) async throws -> [Entitlement] {
        if let attribution, let attributed = client as? AttributedPaywallClient {
            return try await attributed.recordPurchaseWithAttribution(
                appUserId: appUserId,
                platform: platform,
                storeProductId: storeProductId,
                storeTransactionId: storeTransactionId,
                purchaseDate: purchaseDate,
                expiresDate: expiresDate,
                signedTransaction: signedTransaction,
                purchaseToken: purchaseToken,
                attribution: attribution
            )
        }
        return try await client.recordPurchaseWithProof(
            appUserId: appUserId,
            platform: platform,
            storeProductId: storeProductId,
            storeTransactionId: storeTransactionId,
            purchaseDate: purchaseDate,
            expiresDate: expiresDate,
            signedTransaction: signedTransaction,
            purchaseToken: purchaseToken
        )
    }

    private var attribution: PurchaseAttribution? {
        guard let presentation = lock.withLock({ presentation }) else { return nil }
        return PurchaseAttribution(
            paywallId: presentation.paywallId,
            paywallVersion: presentation.paywallVersion,
            presentationId: presentation.presentationId,
            variationKey: presentation.variationKey,
            experimentId: presentation.experimentId
        )
    }

    private func beginPresentation(for snapshot: PaywallSnapshot) {
        let first = lock.withLock { () -> Bool in
            guard !began else { return false }
            began = true
            shownAtMs = uptimeMs()
            return true
        }
        guard first, let analytics else { return }
        let started = analytics.beginPresentation(
            paywallId: snapshot.paywallId, paywallVersion: snapshot.version, placementFlag: placementFlag
        )
        lock.withLock { presentation = started }
    }

    /// Reports `paywall_closed` once, with the time the paywall was on
    /// screen. Safe to call more than once, and does nothing before the
    /// impression.
    func close() {
        let duration: Int? = lock.withLock {
            guard !closed, presentation != nil else { return nil }
            closed = true
            return max(0, uptimeMs() - shownAtMs)
        }
        guard let duration else { return }
        report("paywall_closed", PaywallEventDetail(durationMs: duration))
    }

    private func report(_ eventType: String, _ detail: PaywallEventDetail) {
        guard let analytics, let presentation = lock.withLock({ presentation }) else { return }
        analytics.track(presentation, eventType: eventType, detail: detail)
        analytics.flush()
    }
}
