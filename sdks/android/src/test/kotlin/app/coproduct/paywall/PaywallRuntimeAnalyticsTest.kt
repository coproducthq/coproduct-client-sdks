package app.coproduct.paywall

import app.coproduct.paywall.models.Entitlement
import app.coproduct.paywall.models.PackageKind
import app.coproduct.paywall.models.PaywallContent
import app.coproduct.paywall.models.PaywallCta
import app.coproduct.paywall.models.PaywallPackageRef
import app.coproduct.paywall.models.PaywallSnapshot
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

private class FakeBridge(
    var purchase: suspend () -> PurchaseResult = { PurchaseResult(PurchaseOutcome.SUCCESS, "tx-1", "monthly_android", 1700000000000L) },
    var restored: List<RestoredTransaction> = emptyList(),
) : NativePaywallBridge {
    override suspend fun priceFor(productId: String, kind: PackageKind): String = "$1"
    override suspend fun purchase(productId: String, kind: PackageKind): PurchaseResult = purchase()
    override suspend fun purchaseForUser(productId: String, kind: PackageKind, appUserId: String): PurchaseResult = purchase()
    override suspend fun restore(): List<RestoredTransaction> = restored
}

private class PlainPaywallClient : PaywallClient {
    var proofCalls = 0
    override suspend fun fetchPaywall(paywallId: String): PaywallSnapshot? = null
    override suspend fun recordPurchase(
        appUserId: String, platform: String, storeProductId: String, storeTransactionId: String,
        purchaseDateIso: String, expiresDateIso: String?,
    ): List<Entitlement> {
        proofCalls++
        return emptyList()
    }
    override suspend fun getEntitlements(appUserId: String): List<Entitlement> = emptyList()
    override suspend fun identify(appUserId: String, targetingKey: String) {}
}

private class AttributedFakeClient : AttributedPaywallClient {
    val attributions = mutableListOf<PurchaseAttribution?>()
    var failWith: Exception? = null
    override suspend fun fetchPaywall(paywallId: String): PaywallSnapshot? = null
    override suspend fun recordPurchase(
        appUserId: String, platform: String, storeProductId: String, storeTransactionId: String,
        purchaseDateIso: String, expiresDateIso: String?,
    ): List<Entitlement> = emptyList()
    override suspend fun recordPurchaseWithProof(
        appUserId: String, platform: String, storeProductId: String, storeTransactionId: String,
        purchaseDateIso: String, expiresDateIso: String?, signedTransaction: String?, purchaseToken: String?,
    ): List<Entitlement> {
        attributions.add(null)
        return emptyList()
    }
    override suspend fun recordPurchaseWithAttribution(
        appUserId: String, platform: String, storeProductId: String, storeTransactionId: String,
        purchaseDateIso: String, expiresDateIso: String?, signedTransaction: String?, purchaseToken: String?,
        attribution: PurchaseAttribution?,
    ): List<Entitlement> {
        failWith?.let { throw it }
        attributions.add(attribution)
        return emptyList()
    }
    override suspend fun getEntitlements(appUserId: String): List<Entitlement> = emptyList()
    override suspend fun identify(appUserId: String, targetingKey: String) {}
}

class PaywallRuntimeAnalyticsTest {
    private val snapshot = PaywallSnapshot(
        paywallId = "p-1",
        version = 7,
        templateType = "hero_single_offer",
        content = PaywallContent(
            offeringKey = "default",
            ctas = listOf(PaywallCta(packageKey = "monthly", label = "monthly")),
            html = "<div/>",
        ),
        packages = mapOf("monthly" to PaywallPackageRef(null, "monthly_android", null, PackageKind.SUBSCRIPTION)),
        html = "<div/>",
    )

    private var now = 1_000L

    private fun runtime(
        analytics: RecordingPaywallAnalytics?,
        bridge: NativePaywallBridge = FakeBridge(),
        client: PaywallClient = AttributedFakeClient(),
        placementFlag: String? = "main_paywall",
        onDismiss: (() -> Unit)? = null,
    ) = PaywallRuntime(
        bridge = bridge,
        client = client,
        appUserId = "u-1",
        setPackages = {},
        onDismiss = onDismiss,
        analytics = analytics,
        placementFlag = placementFlag,
        uptimeMs = { now },
    )

    private fun events(a: RecordingPaywallAnalytics) = a.tracked.map { it.eventType }

    @Test
    fun theFirstSnapshotLoadRecordsTheImpressionWithThePlacementAndALaterOneDoesNot() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics)
        runtime.onSnapshotLoaded(snapshot)
        runtime.onSnapshotLoaded(snapshot)
        assertEquals(listOf(RecordingPaywallAnalytics.Begin("p-1", 7, "main_paywall")), analytics.begins)
    }

    @Test
    fun actionTapsAreReportedAndEachEventFlushes() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics, bridge = FakeBridge(purchase = { PurchaseResult(PurchaseOutcome.PENDING) }))
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        runtime.handleNavigationRequest("coproduct-action:restore")
        runtime.handleNavigationRequest("coproduct-action:dismiss")
        val taps = analytics.tracked.filter { it.eventType == "paywall_action_tapped" }.map { it.detail }
        assertEquals(
            listOf(
                PaywallEventDetail(actionId = "purchase", packageKey = "monthly"),
                PaywallEventDetail(actionId = "restore"),
                PaywallEventDetail(actionId = "dismiss"),
            ),
            taps,
        )
        assertEquals(analytics.tracked.size, analytics.flushes)
    }

    @Test
    fun aSuccessfulPurchaseReportsSuccessAndSendsAttribution() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val client = AttributedFakeClient()
        val runtime = runtime(analytics, client = client)
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        val result = analytics.tracked.single { it.eventType == "purchase_result" }.detail
        assertEquals(
            PaywallEventDetail(packageKey = "monthly", productId = "monthly_android", transactionId = "tx-1", purchaseResult = "success"),
            result,
        )
        assertEquals(listOf(PurchaseAttribution("p-1", 7, "pres-1", "v-b", "exp-1")), client.attributions)
    }

    @Test
    fun aCancelReportsCancel() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics, bridge = FakeBridge(purchase = { PurchaseResult(PurchaseOutcome.CANCELLED) }))
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        assertEquals("cancel", analytics.tracked.single { it.eventType == "purchase_result" }.detail.purchaseResult)
    }

    @Test
    fun aPendingPurchaseReportsNoResult() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics, bridge = FakeBridge(purchase = { PurchaseResult(PurchaseOutcome.PENDING) }))
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        assertTrue(analytics.tracked.none { it.eventType == "purchase_result" })
    }

    @Test
    fun anUnresolvedProductReportsFail() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics)
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=missing")
        assertEquals(
            PaywallEventDetail(packageKey = "missing", purchaseResult = "fail"),
            analytics.tracked.single { it.eventType == "purchase_result" }.detail,
        )
    }

    @Test
    fun aThrownBridgeCallReportsFailAndStillPropagates() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics, bridge = FakeBridge(purchase = { throw IllegalStateException("billing down") }))
        runtime.onSnapshotLoaded(snapshot)
        assertThrows(IllegalStateException::class.java) {
            kotlinx.coroutines.runBlocking { runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly") }
        }
        assertEquals(
            PaywallEventDetail(packageKey = "monthly", productId = "monthly_android", purchaseResult = "fail"),
            analytics.tracked.single { it.eventType == "purchase_result" }.detail,
        )
    }

    @Test
    fun aCancelledPurchaseCoroutineReportsNoResultAndStillPropagates() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics, bridge = FakeBridge(purchase = { throw kotlinx.coroutines.CancellationException("scope closed") }))
        runtime.onSnapshotLoaded(snapshot)
        assertThrows(kotlinx.coroutines.CancellationException::class.java) {
            kotlinx.coroutines.runBlocking { runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly") }
        }
        assertTrue(analytics.tracked.none { it.eventType == "purchase_result" })
    }

    @Test
    fun restoresAreNotAttributed() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val client = AttributedFakeClient()
        val bridge = FakeBridge(restored = listOf(RestoredTransaction("tx-9", "monthly_android", 1700000000000L)))
        val runtime = runtime(analytics, bridge = bridge, client = client)
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:restore")
        // Routed through the unattributed proof path
        assertEquals(listOf<PurchaseAttribution?>(null), client.attributions)
    }

    @Test
    fun aClientWithoutAttributionStillRecordsThePurchase() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val client = PlainPaywallClient()
        val runtime = runtime(analytics, client = client)
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        assertEquals(1, client.proofCalls)
    }

    @Test
    fun withoutAnAnalyticsSeamThereIsNoPresentationToAttribute() = runTest {
        val client = AttributedFakeClient()
        val runtime = runtime(analytics = null, client = client)
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        // No presentation exists without analytics, so the plain path carries none
        assertEquals(listOf<PurchaseAttribution?>(null), client.attributions)
    }

    @Test
    fun closeReportsPaywallClosedOnceWithTheTimeOnScreen() = runTest {
        val analytics = RecordingPaywallAnalytics()
        val runtime = runtime(analytics)
        runtime.onSnapshotLoaded(snapshot)
        now += 2_500
        runtime.close()
        runtime.close()
        val closed = analytics.tracked.filter { it.eventType == "paywall_closed" }
        assertEquals(1, closed.size)
        assertEquals(2_500L, closed.single().detail.durationMs)
    }

    @Test
    fun dismissClosesBeforeTheHostCallbackAndATeardownCloseDoesNotRepeatIt() = runTest {
        val analytics = RecordingPaywallAnalytics()
        var closedBeforeHost = false
        lateinit var runtime: PaywallRuntime
        runtime = runtime(analytics, onDismiss = { closedBeforeHost = "paywall_closed" in events(analytics) })
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:dismiss")
        runtime.close()
        assertTrue(closedBeforeHost)
        assertEquals(1, analytics.tracked.count { it.eventType == "paywall_closed" })
    }

    @Test
    fun closeBeforeTheImpressionReportsNothing() {
        val analytics = RecordingPaywallAnalytics()
        runtime(analytics).close()
        assertTrue(analytics.tracked.isEmpty())
    }

    @Test
    fun aFailedImpressionRecordsNothingMoreAndNeverReachesTheHost() = runTest {
        val analytics = RecordingPaywallAnalytics().apply { failEveryCall = true }
        val client = AttributedFakeClient()
        var result: PurchaseResult? = null
        val runtime = PaywallRuntime(
            bridge = FakeBridge(), client = client, appUserId = "u-1", setPackages = {},
            onPurchaseResult = { r, _ -> result = r }, analytics = analytics, uptimeMs = { now },
        )
        runtime.onSnapshotLoaded(snapshot)
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        runtime.close()
        assertTrue(analytics.tracked.isEmpty())
        assertEquals(PurchaseOutcome.SUCCESS, result?.outcome)
    }

    @Test
    fun failingTrackAndFlushNeverReachTheHost() = runTest {
        val analytics = RecordingPaywallAnalytics()
        var result: PurchaseResult? = null
        val runtime = PaywallRuntime(
            bridge = FakeBridge(), client = AttributedFakeClient(), appUserId = "u-1", setPackages = {},
            onPurchaseResult = { r, _ -> result = r }, analytics = analytics, uptimeMs = { now },
        )
        runtime.onSnapshotLoaded(snapshot)
        analytics.failEveryCall = true
        runtime.handleNavigationRequest("coproduct-action:purchase?packageKey=monthly")
        assertEquals(PurchaseOutcome.SUCCESS, result?.outcome)
    }
}
