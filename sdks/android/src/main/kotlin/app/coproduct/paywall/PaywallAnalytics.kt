package app.coproduct.paywall

import android.util.Log
import app.coproduct.Coproduct
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import uniffi.coproduct_ffi_uniffi.PaywallEventDetail as NativePaywallEventDetail
import uniffi.coproduct_ffi_uniffi.PaywallPresentation as NativePaywallPresentation

/**
 * A paywall shown to the user, kept for the life of the view. The tags also
 * ride on the purchase request.
 */
data class PaywallPresentation(
    val presentationId: String,
    val paywallId: String,
    val paywallVersion: Int,
    val placementFlag: String? = null,
    val variationKey: String,
    val experimentId: String? = null,
    val entrySource: String,
)

/** What one paywall event adds to the presentation it belongs to. */
data class PaywallEventDetail(
    val actionId: String? = null,
    val packageKey: String? = null,
    val productId: String? = null,
    val transactionId: String? = null,
    val purchaseResult: String? = null,
    val durationMs: Long? = null,
)

/**
 * The paywall view a purchase came from, sent with the purchase so revenue
 * can be credited to the variation the user saw.
 */
data class PurchaseAttribution(
    val paywallId: String,
    val paywallVersion: Int,
    val presentationId: String,
    val variationKey: String,
    val experimentId: String? = null,
)

/**
 * What a paywall session reports to. A seam so [PaywallRuntime] stays
 * unit-testable against a fake. Methods may throw, and the runtime reaches
 * them through [GuardedPaywallAnalytics], so a failure never reaches the
 * host app.
 */
interface PaywallAnalytics {
    /**
     * Records the paywall impression and returns the presentation later
     * events carry, or null when nothing is recorded.
     */
    fun beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?): PaywallPresentation?

    /** Records [eventType] on [presentation]. */
    fun track(presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail)

    /** Sends buffered events in the background. */
    fun flush()
}

/**
 * What an onboarding flow session reports to. A seam so the flow runtime
 * stays unit-testable against a fake. Methods may throw, and the runtime
 * reaches them through [GuardedFlowAnalytics], so a failure never reaches the
 * host app.
 */
interface FlowAnalytics {
    /** Starts a flow session and returns its id, or null when nothing is recorded. */
    fun beginSession(): String?

    /** Records [eventType] for the session. Never carries the user's answers. */
    fun track(eventType: String, sessionId: String, flowId: String?, screenId: String?)

    /**
     * Notes the [version] read from [flowId]'s own document, so the flow's
     * events carry it when the snapshot does not list the flow.
     */
    fun noteFlowVersion(flowId: String, version: Int)

    /**
     * Notes that the flow asked to show [paywallId], so the paywall's events
     * record that the user reached it from onboarding.
     */
    fun notePaywallRequested(paywallId: String)

    /**
     * Notes that the flow was read from the placement flag [flagKey], so the
     * variation it served is logged as an assignment and carried on answers.
     */
    fun notePlacementRead(flagKey: String)

    /**
     * Records the choices the user selected on a screen. Only values that
     * [screenHtml] authors as choice options are sent, and never with an
     * identity.
     */
    fun trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: Map<String, List<String>>)

    /** Sends buffered events in the background. */
    fun flush()
}

private const val LOG_TAG = "Coproduct"

private fun logIgnored(call: String, error: Throwable) {
    try {
        Log.w(LOG_TAG, "analytics $call failed and was ignored", error)
    } catch (_: Throwable) {
        // Logging must never be the thing that throws into the host
    }
}

/** Runs [body] and returns its result, or [fallback] after logging once when it throws. */
private fun <T> guarded(onError: ((String, Throwable) -> Unit)?, call: String, fallback: T, body: () -> T): T =
    try {
        body()
    } catch (error: Throwable) {
        (onError ?: ::logIgnored)(call, error)
        fallback
    }

/**
 * A paywall analytics seam that swallows every failure of its inner seam. A
 * failed impression yields no presentation, and every other call becomes a
 * no-op.
 */
class GuardedPaywallAnalytics(
    private val inner: PaywallAnalytics,
    private val onError: ((call: String, error: Throwable) -> Unit)? = null,
) {
    /** See [PaywallAnalytics.beginPresentation]. */
    fun beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?): PaywallPresentation? =
        guarded(onError, "beginPresentation", null) {
            inner.beginPresentation(paywallId, paywallVersion, placementFlag)
        }

    /** See [PaywallAnalytics.track]. */
    fun track(presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) =
        guarded(onError, "track", Unit) { inner.track(presentation, eventType, detail) }

    /** See [PaywallAnalytics.flush]. */
    fun flush() = guarded(onError, "flush", Unit) { inner.flush() }
}

/**
 * A flow analytics seam that swallows every failure of its inner seam. A
 * failed session yields no session id, and every other call becomes a no-op.
 */
class GuardedFlowAnalytics(
    private val inner: FlowAnalytics,
    private val onError: ((call: String, error: Throwable) -> Unit)? = null,
) {
    /** See [FlowAnalytics.beginSession]. */
    fun beginSession(): String? = guarded(onError, "beginSession", null) { inner.beginSession() }

    /** See [FlowAnalytics.track]. */
    fun track(eventType: String, sessionId: String, flowId: String?, screenId: String?) =
        guarded(onError, "track", Unit) { inner.track(eventType, sessionId, flowId, screenId) }

    /** See [FlowAnalytics.noteFlowVersion]. */
    fun noteFlowVersion(flowId: String, version: Int) =
        guarded(onError, "noteFlowVersion", Unit) { inner.noteFlowVersion(flowId, version) }

    /** See [FlowAnalytics.notePaywallRequested]. */
    fun notePaywallRequested(paywallId: String) =
        guarded(onError, "notePaywallRequested", Unit) { inner.notePaywallRequested(paywallId) }

    /** See [FlowAnalytics.notePlacementRead]. */
    fun notePlacementRead(flagKey: String) =
        guarded(onError, "notePlacementRead", Unit) { inner.notePlacementRead(flagKey) }

    /** See [FlowAnalytics.trackAnswers]. */
    fun trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: Map<String, List<String>>) =
        guarded(onError, "trackAnswers", Unit) { inner.trackAnswers(flowId, screenId, screenHtml, answers) }

    /** See [FlowAnalytics.flush]. */
    fun flush() = guarded(onError, "flush", Unit) { inner.flush() }
}

// Owns the background flushes. The core owns the upload, so a failed flush
// leaves the events buffered for the next one.
private val flushScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

internal fun flushInBackground(client: uniffi.coproduct_ffi_uniffi.CoproductClient) {
    flushScope.launch {
        try {
            client.flushEvents()
        } catch (error: Throwable) {
            logIgnored("flush", error)
        }
    }
}

private fun nativeClient(): uniffi.coproduct_ffi_uniffi.CoproductClient? = Coproduct.defaultClientOrNull()?.native

/**
 * The paywall analytics seam backed by the shared Rust core, reached through
 * the default client. Every call is a no-op until `Coproduct.initialize` has
 * completed.
 */
internal class FfiPaywallAnalytics : PaywallAnalytics {
    override fun beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?): PaywallPresentation? {
        val client = nativeClient() ?: return null
        val p = client.beginPaywallPresentation(paywallId, paywallVersion, placementFlag)
        return PaywallPresentation(
            presentationId = p.presentationId,
            paywallId = p.paywallId,
            paywallVersion = p.paywallVersion,
            placementFlag = p.placementFlag,
            variationKey = p.variationKey,
            experimentId = p.experimentId,
            entrySource = p.entrySource,
        )
    }

    override fun track(presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) {
        val client = nativeClient() ?: return
        client.trackPaywallEvent(
            NativePaywallPresentation(
                presentationId = presentation.presentationId,
                paywallId = presentation.paywallId,
                paywallVersion = presentation.paywallVersion,
                placementFlag = presentation.placementFlag,
                variationKey = presentation.variationKey,
                experimentId = presentation.experimentId,
                entrySource = presentation.entrySource,
            ),
            eventType,
            NativePaywallEventDetail(
                actionId = detail.actionId,
                packageKey = detail.packageKey,
                productId = detail.productId,
                transactionId = detail.transactionId,
                purchaseResult = detail.purchaseResult,
                durationMs = detail.durationMs?.coerceIn(0L, UInt.MAX_VALUE.toLong())?.toUInt(),
            ),
        )
    }

    override fun flush() {
        flushInBackground(nativeClient() ?: return)
    }
}

/**
 * The flow analytics seam backed by the shared Rust core, reached through the
 * default client. Every call is a no-op until `Coproduct.initialize` has
 * completed.
 */
internal class FfiFlowAnalytics : FlowAnalytics {
    override fun beginSession(): String? = nativeClient()?.beginFlowSession()

    override fun track(eventType: String, sessionId: String, flowId: String?, screenId: String?) {
        nativeClient()?.trackFlowEvent(eventType, sessionId, flowId, screenId)
    }

    override fun noteFlowVersion(flowId: String, version: Int) {
        nativeClient()?.noteFlowVersion(flowId, version)
    }

    override fun notePaywallRequested(paywallId: String) {
        nativeClient()?.notePaywallRequested(paywallId)
    }

    override fun notePlacementRead(flagKey: String) {
        nativeClient()?.notePlacementRead(flagKey)
    }

    override fun trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: Map<String, List<String>>) {
        nativeClient()?.trackFlowAnswers(flowId, screenId, screenHtml, answers)
    }

    override fun flush() {
        flushInBackground(nativeClient() ?: return)
    }
}
