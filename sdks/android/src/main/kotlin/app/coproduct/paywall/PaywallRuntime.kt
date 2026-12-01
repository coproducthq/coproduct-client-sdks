package app.coproduct.paywall

import app.coproduct.paywall.models.Entitlement
import app.coproduct.paywall.models.PackageKind
import app.coproduct.paywall.models.PaywallSnapshot
import java.time.Instant
import kotlin.coroutines.cancellation.CancellationException

/**
 * A native-side decision about a WebView navigation request. Deliberately
 * not an android.webkit type, mirroring onboarding's FlowNavigationDecision
 * -- keeps this class testable without a real WebView.
 */
enum class PaywallNavigationDecision { PREVENT, NAVIGATE }

enum class PaywallPurchaseErrorReason { UNRESOLVED_PRODUCT, SERVER_REJECTED, NETWORK_ERROR }

data class PaywallPurchaseError(val reason: PaywallPurchaseErrorReason, val serverCode: String? = null)

typealias SetPackagesCallback = (packagesByPackageKey: Map<String, PaywallPackageRuntime>) -> Unit
// entitlements is the resolved set after this purchase/restore landed --
// empty for a cancelled/pending outcome, since nothing was recorded server-side
typealias PurchaseResultCallback = (result: PurchaseResult, entitlements: List<Entitlement>) -> Unit
typealias PurchaseErrorCallback = (error: PaywallPurchaseError) -> Unit

/**
 * Owns everything native does for one paywall session: resolving and
 * injecting packages (price plus eligible intro offer) after load, and
 * intercepting purchase/restore/dismiss taps. Deliberately does not
 * construct or hold a WebView itself, so this
 * logic stays unit-testable without a real WebView -- mirrors Flutter's
 * PaywallRuntime (paywall_runtime.dart) and RN's (paywallRuntime.ts)
 * class-for-class, reading androidProductId instead of iosProductId.
 */
class PaywallRuntime(
    private val bridge: NativePaywallBridge,
    private val client: PaywallClient,
    private val appUserId: String,
    private val setPackages: SetPackagesCallback,
    private val onPurchaseResult: PurchaseResultCallback? = null,
    private val onPurchaseError: PurchaseErrorCallback? = null,
    private val onDismiss: (() -> Unit)? = null,
    private val platform: String = "ANDROID",
    analytics: PaywallAnalytics? = null,
    // The placement flag the paywall was resolved from, recorded on the
    // impression so the core can tag the view with the variation it served
    private val placementFlag: String? = null,
    private val uptimeMs: () -> Long = { System.nanoTime() / 1_000_000 },
) {
    private var snapshot: PaywallSnapshot? = null

    // Where the session's paywall events go. Null records nothing.
    private val analytics: GuardedPaywallAnalytics? = analytics?.let { GuardedPaywallAnalytics(it) }

    // Guards the view state below, which taps and the view's teardown can
    // reach from different threads. No critical section suspends.
    private val lock = Any()
    private var presentation: PaywallPresentation? = null
    private var shownAtMs = 0L
    private var began = false
    private var closed = false

    /**
     * Resolves a package (price plus eligible intro offer) for every cta
     * with a known product id, then hands the whole map to setPackages in
     * one call. A cta with no resolvable product id, or whose packageFor
     * call fails, is silently skipped -- the server never renders a price
     * for it either.
     *
     * The first call also records the paywall impression and starts timing
     * the view. A later call, such as a page that finishes loading again, is
     * the same view and records no second impression.
     */
    suspend fun onSnapshotLoaded(snapshot: PaywallSnapshot) {
        this.snapshot = snapshot
        beginPresentation(snapshot)
        val packages = mutableMapOf<String, PaywallPackageRuntime>()
        for (cta in snapshot.content.ctas) {
            val packageRef = snapshot.packages[cta.packageKey]
            val productId = packageRef?.androidProductId ?: continue
            try {
                packages[cta.packageKey] = bridge.packageFor(productId, packageRef.kind)
            } catch (_: Exception) {
                continue
            }
        }
        if (packages.isNotEmpty()) setPackages(packages)
    }

    suspend fun handleNavigationRequest(url: String): PaywallNavigationDecision {
        val action = parsePaywallAction(url) ?: return PaywallNavigationDecision.NAVIGATE

        when (action) {
            is PaywallAction.Purchase -> {
                report("paywall_action_tapped", PaywallEventDetail(actionId = "purchase", packageKey = action.packageKey))
                handlePurchase(action.packageKey)
            }
            is PaywallAction.Restore -> {
                report("paywall_action_tapped", PaywallEventDetail(actionId = "restore"))
                handleRestore()
            }
            is PaywallAction.Dismiss -> {
                report("paywall_action_tapped", PaywallEventDetail(actionId = "dismiss"))
                close()
                onDismiss?.invoke()
            }
        }
        return PaywallNavigationDecision.PREVENT
    }

    private suspend fun handlePurchase(packageKey: String) {
        val packageRef = snapshot?.packages?.get(packageKey)
        val productId = packageRef?.androidProductId
        if (productId == null) {
            report("purchase_result", PaywallEventDetail(packageKey = packageKey, purchaseResult = "fail"))
            onPurchaseError?.invoke(PaywallPurchaseError(PaywallPurchaseErrorReason.UNRESOLVED_PRODUCT))
            return
        }
        val kind = packageRef.kind

        val result = try {
            bridge.purchaseForUser(productId, kind, appUserId)
        } catch (e: CancellationException) {
            // A cancelled scope is not a failed purchase, so it reports no result
            throw e
        } catch (e: Throwable) {
            report(
                "purchase_result",
                PaywallEventDetail(packageKey = packageKey, productId = productId, purchaseResult = "fail"),
            )
            throw e
        }
        // A pending purchase has no result yet, so it reports none
        val storeResult = when (result.outcome) {
            PurchaseOutcome.SUCCESS -> "success"
            PurchaseOutcome.CANCELLED -> "cancel"
            PurchaseOutcome.PENDING -> null
        }
        if (storeResult != null) {
            report(
                "purchase_result",
                PaywallEventDetail(
                    packageKey = packageKey,
                    productId = productId,
                    transactionId = result.transactionId,
                    purchaseResult = storeResult,
                ),
            )
        }
        if (result.outcome != PurchaseOutcome.SUCCESS) {
            onPurchaseResult?.invoke(result, emptyList())
            return
        }

        val entitlements: List<Entitlement>
        try {
            entitlements = record(
                storeProductId = productId,
                storeTransactionId = result.transactionId!!,
                purchaseDateIso = isoFromMillis(result.purchaseDateMillis!!),
                signedTransaction = result.signedTransaction,
                purchaseToken = result.purchaseToken,
                attribution = attribution(),
            )
        } catch (e: PaywallServerError) {
            onPurchaseError?.invoke(PaywallPurchaseError(PaywallPurchaseErrorReason.SERVER_REJECTED, e.code))
            return
        } catch (_: Exception) {
            // The purchase is already settled by this point (outcome ==
            // SUCCESS, above) -- a transport failure reporting it must
            // still surface a terminal callback, not propagate uncaught and
            // leave the paywall UI with no signal after a real charge
            onPurchaseError?.invoke(PaywallPurchaseError(PaywallPurchaseErrorReason.NETWORK_ERROR))
            return
        }
        // Outside the try: a throwing onPurchaseResult callback must never
        // be misattributed as a networkError by the catch above
        onPurchaseResult?.invoke(result, entitlements)
    }

    private suspend fun handleRestore() {
        val transactions = bridge.restore()
        if (transactions.isEmpty()) {
            // Nothing to restore is a legitimate, successful outcome --
            // distinct from every found transaction failing to record, below
            onPurchaseResult?.invoke(PurchaseResult(outcome = PurchaseOutcome.SUCCESS), emptyList())
            return
        }

        // recordPurchase recomputes and returns this appUserId's FULL
        // entitlement set from every active transaction on each call (not
        // an incremental diff), so the last successful call's result
        // already reflects every transaction recorded earlier in this loop
        var entitlements: List<Entitlement> = emptyList()
        var anyRecorded = false
        for (tx in transactions) {
            try {
                // Restores are not attributed: they recover an earlier purchase
                // rather than one this paywall view produced
                entitlements = record(
                    storeProductId = tx.productId,
                    storeTransactionId = tx.transactionId,
                    purchaseDateIso = isoFromMillis(tx.purchaseDateMillis),
                    signedTransaction = tx.signedTransaction,
                    purchaseToken = tx.purchaseToken,
                    attribution = null,
                )
                anyRecorded = true
            } catch (_: Exception) {
                continue
            }
        }
        if (!anyRecorded) {
            // Transactions existed but none recorded -- reporting success
            // with an empty entitlement list here would be indistinguishable
            // from a user who genuinely has nothing to restore, hiding a
            // real prior purchase whose restore never reached the server
            onPurchaseError?.invoke(PaywallPurchaseError(PaywallPurchaseErrorReason.NETWORK_ERROR))
            return
        }
        onPurchaseResult?.invoke(PurchaseResult(outcome = PurchaseOutcome.SUCCESS), entitlements)
    }

    // Sends the paywall view and the store's proof when the client can carry
    // them. A client written before attribution existed sends the proof alone.
    private suspend fun record(
        storeProductId: String,
        storeTransactionId: String,
        purchaseDateIso: String,
        signedTransaction: String?,
        purchaseToken: String?,
        attribution: PurchaseAttribution?,
    ): List<Entitlement> {
        val attributed = client as? AttributedPaywallClient
        if (attribution != null && attributed != null) {
            return attributed.recordPurchaseWithAttribution(
                appUserId = appUserId,
                platform = platform,
                storeProductId = storeProductId,
                storeTransactionId = storeTransactionId,
                purchaseDateIso = purchaseDateIso,
                expiresDateIso = null,
                signedTransaction = signedTransaction,
                purchaseToken = purchaseToken,
                attribution = attribution,
            )
        }
        return client.recordPurchaseWithProof(
            appUserId = appUserId,
            platform = platform,
            storeProductId = storeProductId,
            storeTransactionId = storeTransactionId,
            purchaseDateIso = purchaseDateIso,
            expiresDateIso = null,
            signedTransaction = signedTransaction,
            purchaseToken = purchaseToken,
        )
    }

    private fun attribution(): PurchaseAttribution? {
        val presentation = synchronized(lock) { presentation } ?: return null
        return PurchaseAttribution(
            paywallId = presentation.paywallId,
            paywallVersion = presentation.paywallVersion,
            presentationId = presentation.presentationId,
            variationKey = presentation.variationKey,
            experimentId = presentation.experimentId,
        )
    }

    private fun beginPresentation(snapshot: PaywallSnapshot) {
        val first = synchronized(lock) {
            if (began) return@synchronized false
            began = true
            shownAtMs = uptimeMs()
            true
        }
        val analytics = analytics
        if (!first || analytics == null) return
        val started = analytics.beginPresentation(snapshot.paywallId, snapshot.version, placementFlag)
        synchronized(lock) { presentation = started }
    }

    /**
     * Reports `paywall_closed` once, with the time the paywall was on screen.
     * Safe to call more than once, and does nothing before the impression.
     */
    fun close() {
        val duration = synchronized(lock) {
            if (closed || presentation == null) return@synchronized null
            closed = true
            maxOf(0L, uptimeMs() - shownAtMs)
        } ?: return
        report("paywall_closed", PaywallEventDetail(durationMs = duration))
    }

    private fun report(eventType: String, detail: PaywallEventDetail) {
        val analytics = analytics ?: return
        val presentation = synchronized(lock) { presentation } ?: return
        analytics.track(presentation, eventType, detail)
        analytics.flush()
    }

    private fun isoFromMillis(millis: Long): String = Instant.ofEpochMilli(millis).toString()
}
