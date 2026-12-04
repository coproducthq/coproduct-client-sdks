package app.coproduct.paywall

/** One call a [RecordingFlowAnalytics] saw, in order. */
sealed class FlowCall {
    object BeginSession : FlowCall()
    data class Track(val eventType: String, val sessionId: String, val flowId: String?, val screenId: String?) : FlowCall()
    data class NoteFlowVersion(val flowId: String, val version: Int) : FlowCall()
    data class NotePaywallRequested(val paywallId: String) : FlowCall()
    data class NotePlacementRead(val flagKey: String) : FlowCall()
    data class TrackAnswers(
        val flowId: String,
        val screenId: String,
        val screenHtml: String,
        val answers: Map<String, List<String>>,
    ) : FlowCall()
    object Flush : FlowCall()
}

/** A fake [FlowAnalytics] that records every call and can fail all of them. */
class RecordingFlowAnalytics : FlowAnalytics {
    val calls = mutableListOf<FlowCall>()
    var sessionId: String? = "sess-1"
    var failEveryCall = false

    val tracked: List<FlowCall.Track> get() = calls.filterIsInstance<FlowCall.Track>()
    val answerCalls: List<FlowCall.TrackAnswers> get() = calls.filterIsInstance<FlowCall.TrackAnswers>()

    private fun record(call: FlowCall) {
        calls.add(call)
        if (failEveryCall) throw IllegalStateException("analytics down")
    }

    override fun beginSession(): String? {
        record(FlowCall.BeginSession)
        return sessionId
    }

    override fun track(eventType: String, sessionId: String, flowId: String?, screenId: String?) =
        record(FlowCall.Track(eventType, sessionId, flowId, screenId))

    override fun noteFlowVersion(flowId: String, version: Int) = record(FlowCall.NoteFlowVersion(flowId, version))

    override fun notePaywallRequested(paywallId: String) = record(FlowCall.NotePaywallRequested(paywallId))

    override fun notePlacementRead(flagKey: String) = record(FlowCall.NotePlacementRead(flagKey))

    override fun trackAnswers(flowId: String, screenId: String, screenHtml: String, answers: Map<String, List<String>>) =
        record(FlowCall.TrackAnswers(flowId, screenId, screenHtml, answers))

    override fun flush() = record(FlowCall.Flush)
}

/** A fake [PaywallAnalytics] that records every call and can fail all of them. */
class RecordingPaywallAnalytics : PaywallAnalytics {
    data class Begin(val paywallId: String, val paywallVersion: Int, val placementFlag: String?)
    data class Tracked(val presentation: PaywallPresentation, val eventType: String, val detail: PaywallEventDetail)

    val begins = mutableListOf<Begin>()
    val tracked = mutableListOf<Tracked>()
    var flushes = 0
    var failEveryCall = false
    var presentationToReturn: PaywallPresentation? = PaywallPresentation(
        presentationId = "pres-1",
        paywallId = "p-1",
        paywallVersion = 7,
        placementFlag = "main_paywall",
        variationKey = "v-b",
        experimentId = "exp-1",
        entrySource = "placement",
    )

    override fun beginPresentation(paywallId: String, paywallVersion: Int, placementFlag: String?): PaywallPresentation? {
        begins.add(Begin(paywallId, paywallVersion, placementFlag))
        if (failEveryCall) throw IllegalStateException("analytics down")
        return presentationToReturn
    }

    override fun track(presentation: PaywallPresentation, eventType: String, detail: PaywallEventDetail) {
        tracked.add(Tracked(presentation, eventType, detail))
        if (failEveryCall) throw IllegalStateException("analytics down")
    }

    override fun flush() {
        flushes++
        if (failEveryCall) throw IllegalStateException("analytics down")
    }
}
