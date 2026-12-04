package app.coproduct.paywall

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class GuardedAnalyticsTest {
    @Test
    fun `a failing paywall seam yields no presentation and no-op calls, logging each failure`() {
        val errors = mutableListOf<String>()
        val inner = RecordingPaywallAnalytics().apply { failEveryCall = true }
        val guarded = GuardedPaywallAnalytics(inner) { call, _ -> errors.add(call) }

        assertNull(guarded.beginPresentation("p-1", 1, null))
        guarded.track(inner.presentationToReturn!!, "paywall_impression", PaywallEventDetail())
        guarded.flush()

        assertEquals(listOf("beginPresentation", "track", "flush"), errors)
    }

    @Test
    fun `a failing flow seam yields no session and no-op calls`() {
        val errors = mutableListOf<String>()
        val guarded = GuardedFlowAnalytics(RecordingFlowAnalytics().apply { failEveryCall = true }) { call, _ -> errors.add(call) }

        assertNull(guarded.beginSession())
        guarded.track("e", "s", "f", null)
        guarded.noteFlowVersion("f", 1)
        guarded.notePaywallRequested("p")
        guarded.notePlacementRead("flag")
        guarded.trackAnswers("f", "s", "<p/>", emptyMap())
        guarded.flush()

        assertEquals(
            listOf("beginSession", "track", "noteFlowVersion", "notePaywallRequested", "notePlacementRead", "trackAnswers", "flush"),
            errors,
        )
    }

    @Test
    fun `the default logger never throws, even where android logging is unavailable`() {
        val guarded = GuardedFlowAnalytics(RecordingFlowAnalytics().apply { failEveryCall = true })
        assertNull(guarded.beginSession())
    }

    @Test
    fun `FFI seams are no-ops before the SDK is initialized`() {
        val flow = FfiFlowAnalytics()
        assertNull(flow.beginSession())
        flow.track("e", "s", "f", null)
        flow.flush()
        val paywall = FfiPaywallAnalytics()
        assertNull(paywall.beginPresentation("p", 1, null))
        paywall.flush()
    }
}
