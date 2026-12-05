package app.coproduct.onboarding

import app.coproduct.onboarding.models.NextTarget
import app.coproduct.onboarding.models.OnboardingFlowGraph
import app.coproduct.onboarding.models.Screen
import app.coproduct.paywall.FlowCall
import app.coproduct.paywall.RecordingFlowAnalytics
import java.net.URLEncoder
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import uniffi.coproduct_ffi_uniffi.ContextValue

private class PlainClient : CoproductClient {
    override fun resolveStringFlag(flagKey: String): String? = null
    override suspend fun fetchOnboardingFlow(flowId: String): OnboardingFlowGraph? = null
    override val sdkContextAttributes: Map<String, ContextValue> = emptyMap()
    override val sdkContextSegmentKeys: Set<String> = emptySet()
    override suspend fun refresh() {}
}

@RunWith(RobolectricTestRunner::class)
class FlowRuntimeAnalyticsTest {
    private fun screen(id: String, html: String) = Screen(id, html, emptyList(), NextTarget.CompleteTarget, null)

    private fun graph(version: Int? = 3) = OnboardingFlowGraph(
        "s1",
        listOf(screen("s1", "<p>one</p>"), screen("s2", "<p>two</p>")),
        version,
    )

    private fun runtime(analytics: RecordingFlowAnalytics?, onEvent: EventCallback? = null, onShowPaywall: PaywallCallback? = null) =
        FlowRuntime(
            client = PlainClient(),
            progressStore = null,
            onEvent = onEvent,
            onShowPaywall = onShowPaywall,
            analytics = analytics,
        )

    private fun build(runtime: FlowRuntime, version: Int? = 3) {
        runtime.buildShellHtml(graph(version), "f1", "", emptyMap(), "")
    }

    private fun answerUrl(event: String, screenId: String, answers: String): String =
        "coproduct-action:track?event=$event&screenId=$screenId&answers=${URLEncoder.encode(answers, "UTF-8")}"

    @Test
    fun beginsTheSessionOnConstructionAndNotesTheVersionBeforeFlowStarted() {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        assertEquals(listOf<FlowCall>(FlowCall.BeginSession), analytics.calls)
        build(runtime, 3)
        assertEquals(
            listOf(
                FlowCall.BeginSession,
                FlowCall.NoteFlowVersion("f1", 3),
                FlowCall.Track("flow_started", "sess-1", "f1", null),
                FlowCall.Flush,
            ),
            analytics.calls,
        )
    }

    @Test
    fun flowStartedReportsOncePerRuntimeEvenWhenTheShellIsRebuilt() {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        build(runtime)
        assertEquals(listOf("flow_started"), analytics.tracked.map { it.eventType })
        assertEquals(2, analytics.calls.count { it is FlowCall.NoteFlowVersion })
    }

    @Test
    fun noVersionIsNotedWhenTheGraphHasNone() {
        val analytics = RecordingFlowAnalytics()
        build(runtime(analytics), null)
        assertFalse(analytics.calls.any { it is FlowCall.NoteFlowVersion })
    }

    @Test
    fun nothingIsReportedWhenTheSessionCannotBegin() = runTest {
        val analytics = RecordingFlowAnalytics().apply { sessionId = null }
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest("coproduct-action:track?event=screen_viewed&screenId=s1")
        assertTrue(analytics.tracked.isEmpty())
    }

    @Test
    fun noAnalyticsMeansNothingIsReportedAndNothingBreaks() = runTest {
        val runtime = runtime(null)
        build(runtime)
        val decision = runtime.handleNavigationRequest(answerUrl("action_tapped", "s1", """{"q1":["a"]}"""))
        assertEquals(FlowNavigationDecision.PREVENT, decision)
    }

    @Test
    fun reportedEventsAreTrackedAndOtherEventsOnlyReachTheHostCallback() = runTest {
        val analytics = RecordingFlowAnalytics()
        val hostEvents = mutableListOf<String>()
        val runtime = runtime(analytics, onEvent = { event, _, _ -> hostEvents.add(event) })
        build(runtime)
        for (event in listOf("screen_viewed", "action_tapped", "flow_completed", "flow_dismissed", "custom_thing")) {
            runtime.handleNavigationRequest("coproduct-action:track?event=$event&screenId=s1")
        }
        assertEquals(
            listOf("flow_started", "screen_viewed", "action_tapped", "flow_completed", "flow_dismissed"),
            analytics.tracked.map { it.eventType },
        )
        assertEquals("s1", analytics.tracked.last().screenId)
        assertEquals("custom_thing", hostEvents.last())
        assertEquals(5, analytics.calls.count { it is FlowCall.Flush })
    }

    @Test
    fun theTrackEventNeverCarriesAnswers() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest(answerUrl("action_tapped", "s1", """{"q1":["a"]}"""))
        assertEquals(FlowCall.Track("action_tapped", "sess-1", "f1", "s1"), analytics.tracked.last())
    }

    @Test
    fun answersAreReportedWithTheScreenHtmlBeforeTheEvent() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest(answerUrl("action_tapped", "s1", """{"q1":["a"]}"""))
        assertEquals(1, analytics.answerCalls.size)
        val answer = analytics.answerCalls.single()
        assertEquals("s1", answer.screenId)
        assertEquals("f1", answer.flowId)
        assertEquals("<p>one</p>", answer.screenHtml)
        assertEquals(mapOf("q1" to listOf("a")), answer.answers)
        assertTrue(analytics.calls.indexOf(answer) < analytics.calls.indexOf(analytics.tracked.last()))
    }

    @Test
    fun anUnchangedAnswerReportsOnceAndAChangedAnswerReportsAgain() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        val first = answerUrl("action_tapped", "s1", """{"q1":["a"]}""")
        runtime.handleNavigationRequest(first)
        runtime.handleNavigationRequest(first)
        assertEquals(1, analytics.answerCalls.size)
        runtime.handleNavigationRequest(answerUrl("action_tapped", "s1", """{"q1":["b"]}"""))
        assertEquals(2, analytics.answerCalls.size)
        assertEquals(mapOf("q1" to listOf("b")), analytics.answerCalls[1].answers)
    }

    @Test
    fun screenViewedReportsAnswersForTheScreenJustLeft() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest(answerUrl("screen_viewed", "s2", """{"q1":["a"]}"""))
        assertEquals("s1", analytics.answerCalls.first().screenId)
    }

    @Test
    fun flowCompletedWithoutAScreenReportsAnswersForTheCurrentScreen() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest(answerUrl("screen_viewed", "s2", "{}"))
        runtime.handleNavigationRequest(answerUrl("flow_completed", "", """{"q2":["x"]}"""))
        assertEquals("s2", analytics.answerCalls.last().screenId)
        assertEquals(mapOf("q2" to listOf("x")), analytics.answerCalls.last().answers)
    }

    @Test
    fun answersAreHeldUntilTheVersionIsNotedThenReportedAgain() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime, null)
        val url = answerUrl("action_tapped", "s1", """{"q1":["a"]}""")
        runtime.handleNavigationRequest(url)
        // Reported once while pending, and the same value is not reported again
        assertEquals(1, analytics.answerCalls.size)
        runtime.handleNavigationRequest(url)
        assertEquals(1, analytics.answerCalls.size)
        // A reload that learns the version reports the pending answer again on the next event
        build(runtime, 5)
        runtime.handleNavigationRequest(url)
        assertEquals(2, analytics.answerCalls.size)
        assertEquals("s1", analytics.answerCalls[1].screenId)
        assertEquals(mapOf("q1" to listOf("a")), analytics.answerCalls[1].answers)
        runtime.handleNavigationRequest(url)
        assertEquals(2, analytics.answerCalls.size)
    }

    @Test
    fun resumedAnswersAreNotReportedAgain() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        runtime.buildShellHtml(graph(3), "f1", "s2", mapOf("q1" to listOf("a")), "")
        runtime.handleNavigationRequest(answerUrl("action_tapped", "s2", """{"q1":["a"]}"""))
        assertTrue(analytics.answerCalls.isEmpty())
    }

    @Test
    fun anAnswerForAScreenWithoutHtmlIsNotReported() = runTest {
        val analytics = RecordingFlowAnalytics()
        val runtime = runtime(analytics)
        build(runtime)
        runtime.handleNavigationRequest(answerUrl("action_tapped", "unknown", """{"q1":["a"]}"""))
        assertTrue(analytics.answerCalls.isEmpty())
    }

    @Test
    fun showPaywallNotesTheRequestBeforeTheHostCallback() = runTest {
        val analytics = RecordingFlowAnalytics()
        var seenByHost: List<FlowCall> = emptyList()
        val runtime = runtime(analytics, onShowPaywall = { seenByHost = analytics.calls.toList() })
        build(runtime)
        runtime.handleNavigationRequest("coproduct-action:showPaywall?paywallId=pw_9")
        assertTrue(seenByHost.contains(FlowCall.NotePaywallRequested("pw_9")))
    }

    @Test
    fun failingAnalyticsNeverReachesTheHost() = runTest {
        val analytics = RecordingFlowAnalytics().apply { failEveryCall = true }
        val hostEvents = mutableListOf<String>()
        val runtime = runtime(analytics, onEvent = { event, _, _ -> hostEvents.add(event) })
        build(runtime)
        val decision = runtime.handleNavigationRequest(answerUrl("action_tapped", "s1", """{"q1":["a"]}"""))
        assertEquals(FlowNavigationDecision.PREVENT, decision)
        assertEquals(listOf("action_tapped"), hostEvents)
    }

    @Test
    fun aCustomClientDefaultsToNoFlowAnalytics() {
        assertNull(PlainClient().flowAnalytics)
    }
}
