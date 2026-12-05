package app.coproduct.onboarding

import app.coproduct.onboarding.models.OnboardingFlowGraph
import app.coproduct.paywall.FlowCall
import app.coproduct.paywall.RecordingFlowAnalytics
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import uniffi.coproduct_ffi_uniffi.ContextValue

private class PlacementClient(private val flowId: String?) : CoproductClient {
    override fun resolveStringFlag(flagKey: String): String? = flowId
    override suspend fun fetchOnboardingFlow(flowId: String): OnboardingFlowGraph? = null
    override val sdkContextAttributes: Map<String, ContextValue> = emptyMap()
    override val sdkContextSegmentKeys: Set<String> = emptySet()
    override suspend fun refresh() {}
}

class OnboardingPlacementReadTest {
    @Test
    fun notesThePlacementFlagAndReturnsTheFlowId() {
        val analytics = RecordingFlowAnalytics()
        assertEquals("flow-1", resolveFlowId(PlacementClient("flow-1"), "onboarding", analytics))
        assertEquals(listOf<FlowCall>(FlowCall.NotePlacementRead("onboarding")), analytics.calls)
    }

    @Test
    fun notesThePlacementFlagWhenItServesNoFlow() {
        val analytics = RecordingFlowAnalytics()
        assertNull(resolveFlowId(PlacementClient(null), "onboarding", analytics))
        assertEquals(listOf<FlowCall>(FlowCall.NotePlacementRead("onboarding")), analytics.calls)
    }

    @Test
    fun anAnalyticsFailureStillReturnsTheFlowId() {
        val analytics = RecordingFlowAnalytics().apply { failEveryCall = true }
        assertEquals("flow-1", resolveFlowId(PlacementClient("flow-1"), "onboarding", analytics))
    }
}
