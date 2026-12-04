package app.coproduct

import android.content.Context
import android.util.Log
import app.coproduct.paywall.FlagReader
import uniffi.coproduct_ffi_uniffi.BoolDelivery
import uniffi.coproduct_ffi_uniffi.CoproductClient as NativeCoproductClient
import uniffi.coproduct_ffi_uniffi.EvaluationEvent
import uniffi.coproduct_ffi_uniffi.EvaluationHook
import uniffi.coproduct_ffi_uniffi.EvaluationListener
import uniffi.coproduct_ffi_uniffi.EvaluationStage
import uniffi.coproduct_ffi_uniffi.HandlerHandle
import uniffi.coproduct_ffi_uniffi.HookContext
import uniffi.coproduct_ffi_uniffi.HookHandle
import uniffi.coproduct_ffi_uniffi.IntDelivery
import uniffi.coproduct_ffi_uniffi.JsonDelivery
import uniffi.coproduct_ffi_uniffi.LifecycleEvent
import uniffi.coproduct_ffi_uniffi.LifecycleHandler
import uniffi.coproduct_ffi_uniffi.NumberDelivery
import uniffi.coproduct_ffi_uniffi.PollOutcome
import uniffi.coproduct_ffi_uniffi.ProviderState
import uniffi.coproduct_ffi_uniffi.StringDelivery

private const val LOG_TAG = "Coproduct"

private class ClosureLifecycleHandler(
    private val closure: (LifecycleEvent) -> Unit,
) : LifecycleHandler {
    override suspend fun onEvent(event: LifecycleEvent) = closure(event)
}

// internal (rather than private, like the handlers above) so unit tests can
// exercise the forwarding contract directly, since NativeCoproductClient
// cannot be faked to drive it through CoproductClient itself.
internal class ClosureEvaluationListener(
    private val closure: (EvaluationEvent) -> Unit,
) : EvaluationListener {
    override fun onEvaluation(event: EvaluationEvent) = closure(event)
}

private class ClosureEvaluationHook(
    private val stage: EvaluationHookStage,
    private val closure: (EvaluationHookContext) -> Unit,
) : EvaluationHook {
    override fun onStage(stage: EvaluationStage, ctx: HookContext) {
        if (stage != bridge(this.stage)) return
        closure(
            EvaluationHookContext(
                stage = this.stage,
                flagKey = ctx.flagKey,
                value = ctx.value?.toDetailValue(),
                defaultValue = ctx.defaultValue.toDetailValue(),
                errorCode = ctx.errorCode,
            ),
        )
    }

    private fun bridge(wrapper: EvaluationHookStage): EvaluationStage = when (wrapper) {
        EvaluationHookStage.BEFORE -> EvaluationStage.BEFORE
        EvaluationHookStage.AFTER -> EvaluationStage.AFTER
        EvaluationHookStage.ERROR -> EvaluationStage.ERROR
        EvaluationHookStage.FINALLY -> EvaluationStage.FINALLY
    }
}

/** The full ergonomic wrapper around the generated native client. */
class CoproductClient internal constructor(
    private val inner: NativeCoproductClient,
    private val appContext: Context,
    private val anonymousIdSource: () -> String? = { null },
    private val identifyLinker: IdentifyLinker? = null,
) : FlagReader {
    private val identitySerializer = IdentitySerializer()

    /**
     * This install's anonymous id: the id purchases and entitlements are keyed
     * by until the app supplies its own. Null until the SDK has read or
     * generated it, and null when the secure store could not be read at
     * startup (the id is then session-only and is not exposed).
     */
    val anonymousId: String?
        get() = anonymousIdSource()

    // --- Typed getters (never throw) ---
    /** The generated native client, for the SDK's own analytics seams */
    internal val native: NativeCoproductClient get() = inner

    fun getBool(key: String, default: Boolean): Boolean = inner.getBool(key, default)
    override fun getString(key: String, default: String): String = inner.getString(key, default)
    fun getInt(key: String, default: Long): Long = inner.getInt(key, default)
    fun getNumber(key: String, default: Double): Double = inner.getNumber(key, default)
    fun getJson(key: String, default: String): String = inner.getJson(key, default)
    fun getStringList(key: String, default: List<String>): List<String> = inner.getStringList(key, default)
    fun getNumberList(key: String, default: List<Double>): List<Double> = inner.getNumberList(key, default)

    fun getBoolDetails(key: String, default: Boolean): FlagEvaluationDetails =
        inner.getBoolDetails(key, default).toPublic()

    fun getStringDetails(key: String, default: String): FlagEvaluationDetails =
        inner.getStringDetails(key, default).toPublic()

    fun getIntDetails(key: String, default: Long): FlagEvaluationDetails =
        inner.getIntDetails(key, default).toPublic()

    fun getNumberDetails(key: String, default: Double): FlagEvaluationDetails =
        inner.getNumberDetails(key, default).toPublic()

    fun getJsonDetails(key: String, default: String): FlagEvaluationDetails =
        inner.getJsonDetails(key, default).toPublic()

    fun getStringListDetails(key: String, default: List<String>): FlagEvaluationDetails =
        inner.getStringListDetails(key, default).toPublic()

    fun getNumberListDetails(key: String, default: List<Double>): FlagEvaluationDetails =
        inner.getNumberListDetails(key, default).toPublic()

    // --- Identity (fire-and-forget) ---
    /**
     * Identifies the current user. Once the local identify succeeds and
     * [linkAnonymous] is true, the SDK also sends this install's [anonymousId]
     * and [userId] to the Coproduct API (`POST /v1/identify`) so purchases
     * made before sign-in follow the user. That request is best-effort: it
     * never delays or fails this call, and it is skipped when the anonymous
     * id is unknown or equal to [userId].
     */
    fun identify(userId: String, attributes: Map<String, AttributeValue> = emptyMap(), linkAnonymous: Boolean = true) {
        identitySerializer.enqueue {
            try {
                inner.identify(userId, attributes.toContextValues(), linkAnonymous)
            } catch (error: Throwable) {
                Log.e(LOG_TAG, "identify failed", error)
                return@enqueue
            }
            identifyLinker?.link(userId, linkAnonymous)
        }
    }

    /**
     * Turns analytics collection on or off at runtime. Turning it off discards
     * buffered events. The SDK does not store the choice.
     */
    fun setAnalyticsEnabled(enabled: Boolean) {
        try {
            inner.setAnalyticsEnabled(enabled)
        } catch (error: Throwable) {
            Log.e(LOG_TAG, "setAnalyticsEnabled failed", error)
        }
    }

    fun signOut() {
        identitySerializer.enqueue {
            try {
                inner.signOut()
            } catch (error: Throwable) {
                Log.e(LOG_TAG, "signOut failed", error)
            }
        }
    }

    fun setContext(targetingKey: String, attributes: Map<String, AttributeValue> = emptyMap()) {
        identitySerializer.enqueue {
            try {
                inner.setContext(targetingKey, attributes.toContextValues())
            } catch (error: Throwable) {
                Log.e(LOG_TAG, "setContext failed", error)
            }
        }
    }

    fun updateAttributes(attributes: Map<String, AttributeValue>) {
        identitySerializer.enqueue {
            try {
                inner.updateAttributes(attributes.toContextValues())
            } catch (error: Throwable) {
                Log.e(LOG_TAG, "updateAttributes failed", error)
            }
        }
    }

    fun removeAttributes(names: List<String>) {
        identitySerializer.enqueue {
            try {
                inner.removeAttributes(names)
            } catch (error: Throwable) {
                Log.e(LOG_TAG, "removeAttributes failed", error)
            }
        }
    }

    fun previousAnonymousId(): String? = inner.previousAnonymousId()

    /**
     * Persists UTM acquisition attribution parsed from [url] via [UtmStore],
     * then, if anything was found, publishes it into the auto-populated
     * context so an attribute such as `utm_source` resolves on the next
     * evaluation. Returns immediately: the capture (a blocking
     * SharedPreferences commit) and the publish both run on the same ordered
     * queue as the identity mutators
     */
    fun captureAttribution(url: String) {
        identitySerializer.enqueue {
            val attributes = UtmStore(appContext).capture(url)
            if (attributes.isNotEmpty()) {
                inner.setAutoPopulatedAttributes(attributes.toContextValues())
            }
        }
    }

    /** Awaited once during initialize, before the instance is published. */
    internal suspend fun setAutoPopulatedNow(attributes: Map<String, AttributeValue>) {
        inner.setAutoPopulatedAttributes(attributes.toContextValues())
    }

    /** Ordered variant for live updates after initialize (e.g. NetworkMonitor). */
    internal fun setAutoPopulated(attributes: Map<String, AttributeValue>) {
        identitySerializer.enqueue { inner.setAutoPopulatedAttributes(attributes.toContextValues()) }
    }

    internal suspend fun pollNow(): PollOutcome = inner.pollNow()

    /**
     * Seconds the host timer waits before its next normal poll. The core
     * returns 2 while the held snapshot belongs to a development or staging
     * environment, and [configuredSecs] otherwise.
     */
    internal fun effectivePollIntervalSecs(configuredSecs: ULong): ULong =
        inner.effectivePollIntervalSecs(configuredSecs)

    internal fun state(): ProviderState = inner.state()

    internal suspend fun shutdownInner() = inner.shutdown()

    // --- Observation ---
    fun observeBool(key: String, default: Boolean, handler: (Boolean) -> Unit): Cancellable {
        val native = inner.observeBool(key)
        return observeDrain(
            key = key, defaultValue = default, seed = native::seed, pollNext = native::pollNext,
            valueOf = { d: BoolDelivery -> (d as? BoolDelivery.Value)?.value },
            isClosed = { d: BoolDelivery -> d is BoolDelivery.Closed },
            cancelNative = native::cancel, destroyNative = native::destroy, handler = handler,
        )
    }

    fun observeString(key: String, default: String, handler: (String) -> Unit): Cancellable {
        val native = inner.observeString(key)
        return observeDrain(
            key = key, defaultValue = default, seed = native::seed, pollNext = native::pollNext,
            valueOf = { d: StringDelivery -> (d as? StringDelivery.Value)?.value },
            isClosed = { d: StringDelivery -> d is StringDelivery.Closed },
            cancelNative = native::cancel, destroyNative = native::destroy, handler = handler,
        )
    }

    fun observeInt(key: String, default: Long, handler: (Long) -> Unit): Cancellable {
        val native = inner.observeInt(key)
        return observeDrain(
            key = key, defaultValue = default, seed = native::seed, pollNext = native::pollNext,
            valueOf = { d: IntDelivery -> (d as? IntDelivery.Value)?.value },
            isClosed = { d: IntDelivery -> d is IntDelivery.Closed },
            cancelNative = native::cancel, destroyNative = native::destroy, handler = handler,
        )
    }

    fun observeNumber(key: String, default: Double, handler: (Double) -> Unit): Cancellable {
        val native = inner.observeNumber(key)
        return observeDrain(
            key = key, defaultValue = default, seed = native::seed, pollNext = native::pollNext,
            valueOf = { d: NumberDelivery -> (d as? NumberDelivery.Value)?.value },
            isClosed = { d: NumberDelivery -> d is NumberDelivery.Closed },
            cancelNative = native::cancel, destroyNative = native::destroy, handler = handler,
        )
    }

    fun observeJson(key: String, default: String, handler: (String) -> Unit): Cancellable {
        val native = inner.observeJson(key)
        return observeDrain(
            key = key, defaultValue = default, seed = native::seed, pollNext = native::pollNext,
            valueOf = { d: JsonDelivery -> (d as? JsonDelivery.Value)?.value },
            isClosed = { d: JsonDelivery -> d is JsonDelivery.Closed },
            cancelNative = native::cancel, destroyNative = native::destroy, handler = handler,
        )
    }

    // --- Handlers / hooks ---
    fun addHandler(event: LifecycleEvent, handler: (LifecycleEvent) -> Unit): Cancellable {
        val handle: HandlerHandle = inner.addHandler(event, ClosureLifecycleHandler(handler))
        return Cancellable { handle.cancel() }
    }

    fun addEvaluationHook(stage: EvaluationHookStage, handler: (EvaluationHookContext) -> Unit): Cancellable {
        val handle: HookHandle = inner.addEvaluationHook(ClosureEvaluationHook(stage, handler))
        return Cancellable { handle.cancel() }
    }

    /**
     * Fires synchronously on every evaluation, so keep [onEvaluation] cheap and
     * non-blocking -- do not do expensive or blocking work directly in it.
     */
    fun setEvaluationListener(onEvaluation: (EvaluationEvent) -> Unit) {
        inner.setEvaluationListener(ClosureEvaluationListener(onEvaluation))
    }
}
