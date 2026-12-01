import Foundation
import XCTest
@testable import Coproduct

private final class FakeBridge: NativePaywallBridge, @unchecked Sendable {
    var priceByProductId: [String: String] = [:]
    var priceError: Error?
    var purchaseResult: PurchaseResult = .init(outcome: .success, transactionId: "t1", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil)
    var purchaseError: Error?
    var restoreResult: [RestoredTransaction] = []
    var restoreError: Error?
    private(set) var purchasedProductIds: [String] = []
    private(set) var purchasedForAppUserIds: [String] = []

    func priceFor(_ productId: String, kind _: PackageKind) async throws -> String {
        if let priceError { throw priceError }
        guard let price = priceByProductId[productId] else { throw StoreKitPaywallBridgeError.unknownProduct(productId) }
        return price
    }

    var packageByProductId: [String: PaywallPackageRuntime] = [:]
    func packageFor(_ productId: String, kind _: PackageKind) async throws -> PaywallPackageRuntime {
        if let priceError { throw priceError }
        if let pkg = packageByProductId[productId] { return pkg }
        guard let price = priceByProductId[productId] else { throw StoreKitPaywallBridgeError.unknownProduct(productId) }
        return PaywallPackageRuntime(price: price, intro: nil)
    }

    func purchase(_ productId: String, kind _: PackageKind) async throws -> PurchaseResult {
        purchasedProductIds.append(productId)
        if let purchaseError { throw purchaseError }
        return purchaseResult
    }

    func purchaseForUser(_ productId: String, kind: PackageKind, appUserId: String) async throws -> PurchaseResult {
        purchasedForAppUserIds.append(appUserId)
        return try await purchase(productId, kind: kind)
    }

    func restore() async throws -> [RestoredTransaction] {
        if let restoreError { throw restoreError }
        return restoreResult
    }
}

private final class FakePaywallClient: PaywallClient, @unchecked Sendable {
    var recordPurchaseResult: [Entitlement] = []
    var recordPurchaseError: Error?
    private(set) var recordedTransactionIds: [String] = []
    private(set) var recordedSignedTransactions: [String?] = []
    private(set) var recordedPurchaseTokens: [String?] = []

    func fetchPaywall(_: String) async -> PaywallSnapshot? { nil }

    func recordPurchase(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId: String, purchaseDate _: Date, expiresDate _: Date?) async throws -> [Entitlement] {
        recordedTransactionIds.append(storeTransactionId)
        if let recordPurchaseError { throw recordPurchaseError }
        return recordPurchaseResult
    }

    func recordPurchaseWithProof(appUserId: String, platform: String, storeProductId: String, storeTransactionId: String, purchaseDate: Date, expiresDate: Date?, signedTransaction: String?, purchaseToken: String?) async throws -> [Entitlement] {
        recordedSignedTransactions.append(signedTransaction)
        recordedPurchaseTokens.append(purchaseToken)
        return try await recordPurchase(appUserId: appUserId, platform: platform, storeProductId: storeProductId, storeTransactionId: storeTransactionId, purchaseDate: purchaseDate, expiresDate: expiresDate)
    }

    func getEntitlements(_: String) async throws -> [Entitlement] { [] }
    func identify(appUserId _: String, targetingKey _: String) async throws {}
}

private final class AttributedFakePaywallClient: AttributedPaywallClient, @unchecked Sendable {
    private let lock = NSLock()
    private var attributions: [PurchaseAttribution?] = []
    private var plainCalls = 0
    var attributionCalls: [PurchaseAttribution?] { lock.withLock { attributions } }
    var plainProofCalls: Int { lock.withLock { plainCalls } }

    func fetchPaywall(_: String) async -> PaywallSnapshot? { nil }
    func recordPurchase(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId _: String, purchaseDate _: Date, expiresDate _: Date?) async throws -> [Entitlement] { [] }
    func recordPurchaseWithProof(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId _: String, purchaseDate _: Date, expiresDate _: Date?, signedTransaction _: String?, purchaseToken _: String?) async throws -> [Entitlement] {
        lock.withLock { plainCalls += 1 }
        return []
    }

    func recordPurchaseWithAttribution(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId _: String, purchaseDate _: Date, expiresDate _: Date?, signedTransaction _: String?, purchaseToken _: String?, attribution: PurchaseAttribution?) async throws -> [Entitlement] {
        lock.withLock { attributions.append(attribution) }
        return []
    }

    func getEntitlements(_: String) async throws -> [Entitlement] { [] }
    func identify(appUserId _: String, targetingKey _: String) async throws {}
}

final class PaywallRuntimeTests: XCTestCase {
    private func makeSnapshot(packages: [String: PaywallPackageRef] = ["monthly": PaywallPackageRef(iosProductId: "p1", androidProductId: nil, webProductId: nil, kind: .subscription)]) -> PaywallSnapshot {
        PaywallSnapshot(
            paywallId: "pw_1", version: 1, templateType: "default",
            content: PaywallContent(offeringKey: "off_1", ctas: [PaywallCta(packageKey: "monthly", label: "Monthly")], html: ""),
            packages: packages, html: ""
        )
    }

    func testOnSnapshotLoadedInjectsResolvedPackages() async {
        let bridge = FakeBridge()
        bridge.packageByProductId["p1"] = PaywallPackageRuntime(price: "$4.99", intro: PaywallIntroOffer(eligible: true, label: "7 days free, then $4.99/mo"))
        var injected: [String: PaywallPackageRuntime]?
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { injected = $0 }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        XCTAssertEqual(injected, ["monthly": PaywallPackageRuntime(price: "$4.99", intro: PaywallIntroOffer(eligible: true, label: "7 days free, then $4.99/mo"))])
    }

    func testOnSnapshotLoadedSkipsCtaWithNoProductIdAndDoesNotCallSetPackagesIfNoneResolve() async {
        let bridge = FakeBridge()
        var called = false
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in called = true }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot(packages: ["monthly": PaywallPackageRef(iosProductId: nil, androidProductId: nil, webProductId: nil, kind: .subscription)]))
        XCTAssertFalse(called)
    }

    func testOnSnapshotLoadedSkipsFailingPackageLookupWithoutAbortingOthers() async {
        let bridge = FakeBridge()
        bridge.packageByProductId["p1"] = PaywallPackageRuntime(price: "$4.99", intro: nil)
        var injected: [String: PaywallPackageRuntime]?
        let snapshot = PaywallSnapshot(
            paywallId: "pw_1", version: 1, templateType: "default",
            content: PaywallContent(offeringKey: "off_1", ctas: [
                PaywallCta(packageKey: "broken", label: "Broken"),
                PaywallCta(packageKey: "monthly", label: "Monthly"),
            ], html: ""),
            packages: [
                "broken": PaywallPackageRef(iosProductId: "missing", androidProductId: nil, webProductId: nil, kind: .subscription),
                "monthly": PaywallPackageRef(iosProductId: "p1", androidProductId: nil, webProductId: nil, kind: .subscription),
            ], html: ""
        )
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { injected = $0 }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(snapshot)
        XCTAssertEqual(injected, ["monthly": PaywallPackageRuntime(price: "$4.99", intro: nil)])
    }

    func testOnSnapshotLoadedResolvesCtasConcurrently() async {
        // Each packageFor call sleeps for a fixed duration and tracks how
        // many calls are in flight at once. If onSnapshotLoaded resolved ctas
        // serially (a for/await loop), at most one call would ever be in
        // flight. Fanning out concurrently puts all three in flight together.
        let bridge = ConcurrencyTrackingBridge()
        var injected: [String: PaywallPackageRuntime]?
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { injected = $0 }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        let snapshot = PaywallSnapshot(
            paywallId: "pw_1", version: 1, templateType: "default",
            content: PaywallContent(offeringKey: "off_1", ctas: [
                PaywallCta(packageKey: "a", label: "A"),
                PaywallCta(packageKey: "b", label: "B"),
                PaywallCta(packageKey: "c", label: "C"),
            ], html: ""),
            packages: [
                "a": PaywallPackageRef(iosProductId: "p_a", androidProductId: nil, webProductId: nil, kind: .subscription),
                "b": PaywallPackageRef(iosProductId: "p_b", androidProductId: nil, webProductId: nil, kind: .subscription),
                "c": PaywallPackageRef(iosProductId: "p_c", androidProductId: nil, webProductId: nil, kind: .subscription),
            ], html: ""
        )
        await runtime.onSnapshotLoaded(snapshot)
        XCTAssertEqual(bridge.maxConcurrent, 3)
        XCTAssertEqual(injected?.count, 3)
    }

    func testHandleNavigationRequestDismissCallsOnDismiss() async {
        var dismissed = false
        let runtime = PaywallRuntime(
            bridge: FakeBridge(), client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: { dismissed = true }
        )
        let decision = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        XCTAssertEqual(decision, .prevent)
        XCTAssertTrue(dismissed)
    }

    func testHandleNavigationRequestNonActionUrlNavigates() async {
        let runtime = PaywallRuntime(
            bridge: FakeBridge(), client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        let decision = await runtime.handleNavigationRequest("https://example.com")
        XCTAssertEqual(decision, .navigate)
    }

    func testPurchaseWithUnresolvedProductReportsErrorWithoutCallingBridge() async {
        let bridge = FakeBridge()
        var reportedError: PaywallPurchaseError?
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { reportedError = $0 }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot(packages: [:]))
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(reportedError?.reason, .unresolvedProduct)
        XCTAssertTrue(bridge.purchasedProductIds.isEmpty)
    }

    func testPurchaseCancelledReportsResultNotError() async {
        let bridge = FakeBridge()
        bridge.purchaseResult = PurchaseResult(outcome: .cancelled)
        var reportedResult: PurchaseResult?
        var errorReported = false
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { result, _ in reportedResult = result },
            onPurchaseError: { _ in errorReported = true }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(reportedResult?.outcome, .cancelled)
        XCTAssertFalse(errorReported)
    }

    func testPurchasePendingReportsResultNotError() async {
        let bridge = FakeBridge()
        bridge.purchaseResult = PurchaseResult(outcome: .pending)
        var reportedResult: PurchaseResult?
        var errorReported = false
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { result, _ in reportedResult = result },
            onPurchaseError: { _ in errorReported = true }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        // Pending ("Ask to Buy") is distinct from both success and cancelled,
        // but goes through the same non-error result path as cancelled.
        XCTAssertEqual(reportedResult?.outcome, .pending)
        XCTAssertFalse(errorReported)
    }

    func testPurchaseSuccessRecordsAndReportsResultWithEntitlements() async {
        let bridge = FakeBridge()
        let client = FakePaywallClient()
        client.recordPurchaseResult = [Entitlement(entitlementId: "e1", isActive: true, expiresAt: nil, willRenew: true, source: "app_store")]
        var reportedEntitlements: [Entitlement]?
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, entitlements in reportedEntitlements = entitlements },
            onPurchaseError: { _ in }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(reportedEntitlements?.first?.entitlementId, "e1")
        XCTAssertEqual(client.recordedTransactionIds, ["t1"])
    }

    func testPurchasePassesAppUserIdToBridgeAndProofToClient() async {
        let bridge = FakeBridge()
        bridge.purchaseResult = .init(outcome: .success, transactionId: "t1", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil, signedTransaction: "jws-1")
        let client = FakePaywallClient()
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "user-123",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(bridge.purchasedForAppUserIds, ["user-123"])
        XCTAssertEqual(bridge.purchasedProductIds, ["p1"])
        XCTAssertEqual(client.recordedTransactionIds, ["t1"])
        XCTAssertEqual(client.recordedSignedTransactions, ["jws-1"])
        XCTAssertEqual(client.recordedPurchaseTokens, [nil])
    }

    func testRestorePassesEachTransactionsProofToClient() async {
        let bridge = FakeBridge()
        bridge.restoreResult = [
            RestoredTransaction(transactionId: "t1", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil, signedTransaction: "jws-1"),
            RestoredTransaction(transactionId: "t2", productId: "p2", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil),
        ]
        let client = FakePaywallClient()
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: {}
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertEqual(client.recordedTransactionIds, ["t1", "t2"])
        XCTAssertEqual(client.recordedSignedTransactions, ["jws-1", nil])
    }

    func testPurchaseWorksThroughDefaultsForBridgeAndClientWithOnlyTheOldMethods() async {
        // Neither fake implements purchaseForUser or recordPurchaseWithProof:
        // the protocol-extension defaults must route the runtime's calls to
        // purchase and recordPurchase.
        let bridge = LegacyBridge()
        let client = LegacyPaywallClient()
        var reportedResult: PurchaseResult?
        var errorReported = false
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { result, _ in reportedResult = result },
            onPurchaseError: { _ in errorReported = true }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(bridge.purchasedProductIds, ["p1"])
        XCTAssertEqual(client.recordedTransactionIds, ["t1"])
        XCTAssertEqual(reportedResult?.outcome, .success)
        XCTAssertFalse(errorReported)
    }

    func testPurchaseServerRejectionReportsServerRejectedWithCode() async {
        let bridge = FakeBridge()
        let client = FakePaywallClient()
        client.recordPurchaseError = PaywallServerError(statusCode: 422, code: "already_owned", message: "x")
        var reportedError: PaywallPurchaseError?
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { reportedError = $0 }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(reportedError?.reason, .serverRejected(serverCode: "already_owned"))
    }

    func testPurchaseTransportFailureReportsNetworkError() async {
        struct OtherError: Error {}
        let bridge = FakeBridge()
        let client = FakePaywallClient()
        client.recordPurchaseError = OtherError()
        var reportedError: PaywallPurchaseError?
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { reportedError = $0 }, onDismiss: {}
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(reportedError?.reason, .networkError)
    }

    func testRestoreWithNothingReportsSuccessWithEmptyEntitlements() async {
        let bridge = FakeBridge()
        bridge.restoreResult = []
        var reportedResult: PurchaseResult?
        var reportedEntitlements: [Entitlement]?
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { result, entitlements in reportedResult = result; reportedEntitlements = entitlements },
            onPurchaseError: { _ in }, onDismiss: {}
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertEqual(reportedResult?.outcome, .success)
        XCTAssertEqual(reportedEntitlements, [])
    }

    func testRestorePartialFailureStillReportsSuccessWithLatestEntitlements() async {
        let bridge = FakeBridge()
        bridge.restoreResult = [
            RestoredTransaction(transactionId: "t1", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil),
            RestoredTransaction(transactionId: "t2", productId: "p2", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil),
        ]
        // The first recordPurchase call throws, the second succeeds -- the
        // restore loop must continue past the first failure rather than
        // aborting, and report the latest successful entitlement set.
        let flakyClient = FlakyFakePaywallClient(
            failFirstCall: true,
            successResult: [Entitlement(entitlementId: "e2", isActive: true, expiresAt: nil, willRenew: false, source: "app_store")]
        )
        var reportedResult: PurchaseResult?
        var reportedEntitlements: [Entitlement]?
        let runtime = PaywallRuntime(
            bridge: bridge, client: flakyClient, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { result, entitlements in reportedResult = result; reportedEntitlements = entitlements },
            onPurchaseError: { _ in }, onDismiss: {}
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertEqual(reportedResult?.outcome, .success)
        XCTAssertEqual(reportedEntitlements?.first?.entitlementId, "e2")
    }

    func testRestoreBridgeThrowingReportsNetworkError() async {
        let bridge = FakeBridge()
        struct RestoreFailure: Error {}
        bridge.restoreError = RestoreFailure()
        var reportedError: PaywallPurchaseError?
        let runtime = PaywallRuntime(
            bridge: bridge, client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { reportedError = $0 }, onDismiss: {}
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertEqual(reportedError?.reason, .networkError)
    }

    func testRestoreTotalFailureReportsNetworkError() async {
        struct OtherError: Error {}
        let bridge = FakeBridge()
        bridge.restoreResult = [RestoredTransaction(transactionId: "t1", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil)]
        let client = FakePaywallClient()
        client.recordPurchaseError = OtherError()
        var reportedError: PaywallPurchaseError?
        let runtime = PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { reportedError = $0 }, onDismiss: {}
        )
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertEqual(reportedError?.reason, .networkError)
    }

    // MARK: analytics

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 1_000
        func advance(_ ms: Int) { lock.withLock { value += ms } }
        func now() -> Int { lock.withLock { value } }
    }

    private func makeAnalyticsRuntime(
        analytics: PaywallAnalytics?, client: PaywallClient = FakePaywallClient(), bridge: NativePaywallBridge = FakeBridge(),
        placementFlag: String? = "main_paywall", clock: Clock = Clock(), onDismiss: @escaping @Sendable () -> Void = {}
    ) -> PaywallRuntime {
        PaywallRuntime(
            bridge: bridge, client: client, appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { _, _ in }, onPurchaseError: { _ in }, onDismiss: onDismiss,
            analytics: analytics, placementFlag: placementFlag, uptimeMs: { clock.now() }
        )
    }

    func testSnapshotLoadRecordsImpressionOnceWithPlacementFlag() async {
        let analytics = RecordingPaywallAnalytics()
        let runtime = makeAnalyticsRuntime(analytics: analytics)
        await runtime.onSnapshotLoaded(makeSnapshot())
        await runtime.onSnapshotLoaded(makeSnapshot())
        XCTAssertEqual(analytics.begins.count, 1)
        XCTAssertEqual(analytics.begins[0].paywallId, "pw_1")
        XCTAssertEqual(analytics.begins[0].version, 1)
        XCTAssertEqual(analytics.begins[0].placementFlag, "main_paywall")
    }

    func testActionTapsReportedWithActionIdAndFlushed() async {
        let analytics = RecordingPaywallAnalytics()
        let bridge = FakeBridge()
        bridge.purchaseResult = PurchaseResult(outcome: .cancelled)
        let runtime = makeAnalyticsRuntime(analytics: analytics, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        _ = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        let taps = analytics.events.filter { $0.eventType == "paywall_action_tapped" }.map(\.detail)
        XCTAssertEqual(taps.map(\.actionId), ["purchase", "restore", "dismiss"])
        XCTAssertEqual(taps[0].packageKey, "monthly")
        XCTAssertEqual(analytics.flushCount, analytics.events.count)
    }

    func testPurchaseSuccessReportsResultWithTransaction() async {
        let analytics = RecordingPaywallAnalytics()
        let runtime = makeAnalyticsRuntime(analytics: analytics)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        let result = analytics.events.first { $0.eventType == "purchase_result" }?.detail
        XCTAssertEqual(result, PaywallEventDetail(packageKey: "monthly", productId: "p1", transactionId: "t1", purchaseResult: "success"))
    }

    func testPurchaseCancelReportsCancel() async {
        let analytics = RecordingPaywallAnalytics()
        let bridge = FakeBridge()
        bridge.purchaseResult = PurchaseResult(outcome: .cancelled)
        let runtime = makeAnalyticsRuntime(analytics: analytics, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(analytics.events.first { $0.eventType == "purchase_result" }?.detail.purchaseResult, "cancel")
    }

    func testPurchasePendingReportsNoResult() async {
        let analytics = RecordingPaywallAnalytics()
        let bridge = FakeBridge()
        bridge.purchaseResult = PurchaseResult(outcome: .pending)
        let runtime = makeAnalyticsRuntime(analytics: analytics, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertNil(analytics.events.first { $0.eventType == "purchase_result" })
    }

    func testPurchaseWithUnresolvedProductReportsFail() async {
        let analytics = RecordingPaywallAnalytics()
        let runtime = makeAnalyticsRuntime(analytics: analytics)
        await runtime.onSnapshotLoaded(makeSnapshot(packages: [:]))
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(
            analytics.events.first { $0.eventType == "purchase_result" }?.detail,
            PaywallEventDetail(packageKey: "monthly", purchaseResult: "fail")
        )
    }

    func testPurchaseThrowingBridgeReportsFailWithProduct() async {
        let analytics = RecordingPaywallAnalytics()
        let bridge = FakeBridge()
        bridge.purchaseError = StoreKitPaywallBridgeError.unknownProduct("p1")
        let runtime = makeAnalyticsRuntime(analytics: analytics, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(
            analytics.events.first { $0.eventType == "purchase_result" }?.detail,
            PaywallEventDetail(packageKey: "monthly", productId: "p1", purchaseResult: "fail")
        )
    }

    func testPurchaseCancelledTaskReportsNoResult() async {
        let analytics = RecordingPaywallAnalytics()
        let bridge = FakeBridge()
        bridge.purchaseError = CancellationError()
        let runtime = makeAnalyticsRuntime(analytics: analytics, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertNil(analytics.events.first { $0.eventType == "purchase_result" })
    }

    func testDismissReportsPaywallClosedOnceWithDuration() async {
        let analytics = RecordingPaywallAnalytics()
        let clock = Clock()
        let runtime = makeAnalyticsRuntime(analytics: analytics, clock: clock)
        await runtime.onSnapshotLoaded(makeSnapshot())
        clock.advance(2_500)
        _ = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        runtime.close()
        let closed = analytics.events.filter { $0.eventType == "paywall_closed" }
        XCTAssertEqual(closed.count, 1)
        XCTAssertEqual(closed[0].detail.durationMs, 2_500)
    }

    func testCloseBeforeImpressionReportsNothing() {
        let analytics = RecordingPaywallAnalytics()
        let runtime = makeAnalyticsRuntime(analytics: analytics)
        runtime.close()
        XCTAssertTrue(analytics.events.isEmpty)
    }

    func testEventsCarryThePresentation() async {
        let analytics = RecordingPaywallAnalytics()
        let runtime = makeAnalyticsRuntime(analytics: analytics)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        XCTAssertTrue(analytics.events.allSatisfy { $0.presentation.presentationId == "pres-1" })
    }

    func testPurchaseSendsAttributionToAttributedClient() async {
        let analytics = RecordingPaywallAnalytics()
        let client = AttributedFakePaywallClient()
        let runtime = makeAnalyticsRuntime(analytics: analytics, client: client)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(client.attributionCalls, [
            PurchaseAttribution(paywallId: "pw_1", paywallVersion: 1, presentationId: "pres-1", variationKey: "var-a", experimentId: "exp-1"),
        ])
        XCTAssertEqual(client.plainProofCalls, 0)
    }

    func testPurchaseWithoutAnalyticsUsesPlainProofPath() async {
        let client = AttributedFakePaywallClient()
        let runtime = makeAnalyticsRuntime(analytics: nil, client: client)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertTrue(client.attributionCalls.isEmpty)
        XCTAssertEqual(client.plainProofCalls, 1)
    }

    func testPurchaseToLegacyClientStillRecords() async {
        let analytics = RecordingPaywallAnalytics()
        let client = FakePaywallClient()
        let runtime = makeAnalyticsRuntime(analytics: analytics, client: client)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        XCTAssertEqual(client.recordedTransactionIds, ["t1"])
    }

    func testRestoreIsNotAttributed() async {
        let analytics = RecordingPaywallAnalytics()
        let client = AttributedFakePaywallClient()
        let bridge = FakeBridge()
        bridge.restoreResult = [RestoredTransaction(transactionId: "t9", productId: "p1", purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil, signedTransaction: nil, purchaseToken: nil)]
        let runtime = makeAnalyticsRuntime(analytics: analytics, client: client, bridge: bridge)
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:restore")
        XCTAssertTrue(client.attributionCalls.isEmpty)
        XCTAssertEqual(client.plainProofCalls, 1)
    }

    func testFailingAnalyticsNeverBreaksPurchaseOrDismiss() async {
        let analytics = RecordingPaywallAnalytics()
        analytics.failEveryCall = true
        var dismissed = false
        var result: PurchaseResult?
        let runtime = PaywallRuntime(
            bridge: FakeBridge(), client: FakePaywallClient(), appUserId: "u1",
            setPackages: { _ in }, onPurchaseResult: { r, _ in result = r }, onPurchaseError: { _ in }, onDismiss: { dismissed = true },
            analytics: analytics
        )
        await runtime.onSnapshotLoaded(makeSnapshot())
        _ = await runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        _ = await runtime.handleNavigationRequest("coproduct-action:dismiss")
        XCTAssertEqual(result?.outcome, .success)
        XCTAssertTrue(dismissed)
    }
}

/// Fails exactly once (its first `recordPurchase` call), then succeeds on
/// every later call -- used to assert restore's partial-failure path
/// continues past one failed transaction rather than aborting the loop.
private final class FlakyFakePaywallClient: PaywallClient, @unchecked Sendable {
    private var remainingFailures: Int
    private let successResult: [Entitlement]

    init(failFirstCall: Bool, successResult: [Entitlement]) {
        remainingFailures = failFirstCall ? 1 : 0
        self.successResult = successResult
    }

    func fetchPaywall(_: String) async -> PaywallSnapshot? { nil }

    func recordPurchase(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId _: String, purchaseDate _: Date, expiresDate _: Date?) async throws -> [Entitlement] {
        if remainingFailures > 0 {
            remainingFailures -= 1
            struct TransientError: Error {}
            throw TransientError()
        }
        return successResult
    }

    func getEntitlements(_: String) async throws -> [Entitlement] { [] }
    func identify(appUserId _: String, targetingKey _: String) async throws {}
}

/// A bridge written before `purchaseForUser` existed: it implements only the
/// original requirements.
private final class LegacyBridge: NativePaywallBridge, @unchecked Sendable {
    private(set) var purchasedProductIds: [String] = []

    func priceFor(_: String, kind _: PackageKind) async throws -> String { "$4.99" }

    func purchase(_ productId: String, kind _: PackageKind) async throws -> PurchaseResult {
        purchasedProductIds.append(productId)
        return .init(outcome: .success, transactionId: "t1", productId: productId, purchaseDate: Date(timeIntervalSince1970: 0), expirationDate: nil)
    }

    func restore() async throws -> [RestoredTransaction] { [] }
}

/// A client written before `recordPurchaseWithProof` existed: it implements
/// only the original requirements.
private final class LegacyPaywallClient: PaywallClient, @unchecked Sendable {
    private(set) var recordedTransactionIds: [String] = []

    func fetchPaywall(_: String) async -> PaywallSnapshot? { nil }

    func recordPurchase(appUserId _: String, platform _: String, storeProductId _: String, storeTransactionId: String, purchaseDate _: Date, expiresDate _: Date?) async throws -> [Entitlement] {
        recordedTransactionIds.append(storeTransactionId)
        return []
    }

    func getEntitlements(_: String) async throws -> [Entitlement] { [] }
    func identify(appUserId _: String, targetingKey _: String) async throws {}
}

/// A bridge that implements only priceFor, to prove the protocol-extension
/// default for packageFor delegates to it with no intro.
private final class PriceOnlyBridge: NativePaywallBridge, @unchecked Sendable {
    func priceFor(_ productId: String, kind _: PackageKind) async throws -> String { "$4.99" }
    func purchase(_ productId: String, kind _: PackageKind) async throws -> PurchaseResult { .init(outcome: .cancelled) }
    func restore() async throws -> [RestoredTransaction] { [] }
}

/// Tracks how many `packageFor` calls are in flight at once, to distinguish
/// concurrent fan-out from a serial for/await loop without depending on wall
/// clock timing of the whole test.
private final class ConcurrencyTrackingBridge: NativePaywallBridge, @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private(set) var maxConcurrent = 0

    func priceFor(_ productId: String, kind _: PackageKind) async throws -> String { "$0" }

    func packageFor(_ productId: String, kind _: PackageKind) async throws -> PaywallPackageRuntime {
        lock.lock()
        current += 1
        maxConcurrent = max(maxConcurrent, current)
        lock.unlock()
        try? await Task.sleep(nanoseconds: 50_000_000)
        lock.lock()
        current -= 1
        lock.unlock()
        return PaywallPackageRuntime(price: productId, intro: nil)
    }

    func purchase(_: String, kind _: PackageKind) async throws -> PurchaseResult { .init(outcome: .success) }
    func restore() async throws -> [RestoredTransaction] { [] }
}

final class NativePaywallBridgeDefaultTests: XCTestCase {
    func testPackageForDefaultsToPriceWithNoIntro() async throws {
        let runtime = try await PriceOnlyBridge().packageFor("p1", kind: .subscription)
        XCTAssertEqual(runtime, PaywallPackageRuntime(price: "$4.99", intro: nil))
    }
}
