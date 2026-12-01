package app.coproduct.onboarding

import app.coproduct.onboarding.models.OnboardingFlowGraph
import app.coproduct.paywall.FlowAnalytics
import app.coproduct.paywall.GuardedFlowAnalytics

enum class FlowNavigationDecision { PREVENT, NAVIGATE }

typealias EventCallback = suspend (event: String, screenId: String, answers: Map<String, List<String>>) -> Unit
typealias OpenUrlCallback = suspend (url: String) -> Unit
typealias PaywallCallback = suspend (paywallId: String) -> Unit
typealias NativeOperationCallback = suspend (operation: String, params: Map<String, String>) -> Map<String, String>
typealias ResolveRequestFn = suspend (requestId: String, response: Map<String, String>) -> Unit

// The track events the platform script sends that are reported as onboarding
// events. Any other track event reaches only the host's onEvent callback.
private val REPORTED_EVENTS = setOf("screen_viewed", "action_tapped", "flow_completed", "flow_dismissed")

// Owns everything native does in the flow-runtime split: assembling the
// shell, intercepting coproduct-action: navigation, persisting progress
// before the host callback fires, and dispatching native-capability
// actions. Deliberately does not construct or hold a WebView itself, so
// this logic stays unit-testable without a real WebView. Mirrors
// sdks/flutter/coproduct/lib/src/onboarding/flow_runtime.dart and
// sdks/react-native/coproduct/src/onboarding/flowRuntime.ts.
class FlowRuntime(
    private val client: CoproductClient,
    private val progressStore: LocalProgressStore?,
    private val flowId: String? = null,
    private val flowVersion: Int? = null,
    private val onEvent: EventCallback? = null,
    private val onOpenUrl: OpenUrlCallback? = null,
    private val onShowPaywall: PaywallCallback? = null,
    private val onNativeOperation: NativeOperationCallback? = null,
    private val requestPermission: PermissionRequestFn? = null,
    analytics: FlowAnalytics? = null,
) {
    private var resolveRequestFn: ResolveRequestFn? = null

    // Where the flow session's events go. Null records nothing.
    private val analytics: GuardedFlowAnalytics? = analytics?.let { GuardedFlowAnalytics(it) }
    private val sessionId: String? = this.analytics?.beginSession()

    // Guards the reporting state below. Navigation callbacks and shell
    // builds can arrive on different threads, and no critical section suspends.
    private val lock = Any()
    private var reportedFlowId: String? = null
    private var started = false
    private var screenHtml: Map<String, String> = emptyMap()

    // The values last reported for each question, so an answer is reported
    // once and again only when the user changes it
    private val reportedAnswers = mutableMapOf<String, List<String>>()

    // Whether the flow document's version was noted. The core records an
    // answer only when it knows the flow version
    private var versionNoted = false

    // Answers handed over before the version was noted, by question, with the
    // screen they were given on. They stay pending, so the first event after
    // the version is noted reports them again
    private val pendingAnswers = mutableMapOf<String, PendingAnswer>()

    // The screen the user is on, from the latest screen_viewed
    private var currentScreenId = ""

    private class PendingAnswer(val screenId: String, val values: List<String>)

    // Wired by CoproductOnboardingFlow once its WebView exists, so this
    // class never has to import android.webkit.WebView or hold one itself.
    fun attachResolver(resolveRequest: ResolveRequestFn) {
        resolveRequestFn = resolveRequest
    }

    fun buildShellHtml(
        graph: OnboardingFlowGraph,
        flowId: String,
        initialScreenId: String = "",
        initialAnswers: Map<String, List<String>> = emptyMap(),
        platformScriptJs: String = "",
    ): String {
        val resolvedInitialScreenId = initialScreenId.ifEmpty { graph.startScreenId }
        beginReporting(graph, flowId, resolvedInitialScreenId, initialAnswers)
        return ShellAssembler.assemble(
            graph = graph,
            sdkContextAttributes = client.sdkContextAttributes,
            sdkContextSegmentKeys = client.sdkContextSegmentKeys,
            initialAnswers = initialAnswers,
            initialScreenId = resolvedInitialScreenId,
            platformScriptJs = platformScriptJs,
        )
    }

    suspend fun handleNavigationRequest(url: String): FlowNavigationDecision {
        val action = CoproductAction.parse(url) ?: return FlowNavigationDecision.NAVIGATE

        when (action) {
            is CoproductAction.TrackAction -> {
                if (flowId != null && flowVersion != null) {
                    progressStore?.save(flowId, flowVersion, action.screenId, action.answers)
                }
                // Answers first, so the flush that follows the event sends them too
                if (action.event in REPORTED_EVENTS) {
                    reportNewAnswers(action.event, action.screenId, action.answers)
                    report(action.event, action.screenId)
                }
                onEvent?.invoke(action.event, action.screenId, action.answers)
            }
            is CoproductAction.RequestPermissionAction -> {
                // Fire-and-forget notification only -- no response is
                // injected back for this action type. A flow that needs the
                // real OS result uses the "request" action with
                // operation="requestPermission" instead, handled below.
            }
            is CoproductAction.OpenUrlAction -> onOpenUrl?.invoke(action.url)
            is CoproductAction.ShowPaywallAction -> {
                // Noted before the host shows the paywall, so its impression
                // records that the user reached it from onboarding
                analytics?.notePaywallRequested(action.paywallId)
                onShowPaywall?.invoke(action.paywallId)
            }
            is CoproductAction.RequestAction -> handleRequestAction(action)
            is CoproductAction.DismissAction, is CoproductAction.CompleteAction -> {
                // dismiss/complete are reported via the track action that
                // precedes them (flow_dismissed / flow_completed) --
                // nothing further to do here
            }
        }

        return FlowNavigationDecision.PREVENT
    }

    // Notes the flow version on every load and before flow_started, so each
    // event of the run carries it even when the snapshot does not list the
    // flow. Reports flow_started once.
    private fun beginReporting(
        graph: OnboardingFlowGraph,
        flowId: String,
        initialScreenId: String,
        initialAnswers: Map<String, List<String>>,
    ) {
        val shouldStart = synchronized(lock) {
            reportedFlowId = flowId
            graph.version?.let {
                analytics?.noteFlowVersion(flowId, it)
                versionNoted = true
            }
            screenHtml = graph.screens.associate { it.id to it.html }
            if (started) return@synchronized false
            started = true
            // A resumed flow restores answers an earlier run already reported
            reportedAnswers.putAll(initialAnswers)
            currentScreenId = initialScreenId
            true
        }
        if (shouldStart) report("flow_started", null)
    }

    // Reports the flow and the screen only. The user's answers never reach
    // track.
    private fun report(eventType: String, screenId: String?) {
        val flowId = synchronized(lock) { reportedFlowId }
        val analytics = analytics ?: return
        val sessionId = sessionId ?: return
        if (flowId == null) return
        analytics.track(eventType, sessionId, flowId, screenId)
        analytics.flush()
    }

    // Every track event carries the whole flow's answers so far. The script
    // reports a tap and the next screen_viewed in one go, and the WebView can
    // deliver only the last of the two, so any of the four events can be the
    // first to carry a new answer. Each event reports only the questions
    // whose values changed since the last report, for the screen they were
    // answered on: the tapped screen, the screen the user just left, or the
    // screen the flow ends on.
    private fun reportNewAnswers(event: String, screenId: String, answers: Map<String, List<String>>) {
        synchronized(lock) {
            val answeredOn: String
            if (event == "screen_viewed") {
                answeredOn = currentScreenId.ifEmpty { screenId }
                currentScreenId = screenId
            } else if (event == "action_tapped" || screenId.isNotEmpty()) {
                answeredOn = screenId
            } else {
                answeredOn = currentScreenId
            }

            if (versionNoted) reportPendingAnswers()

            val changed = answers.filter { (key, values) ->
                reportedAnswers[key] != values && pendingAnswers[key]?.values != values
            }
            if (changed.isEmpty()) return
            reportAnswers(answeredOn, changed)
            if (versionNoted) {
                reportedAnswers.putAll(changed)
            } else {
                for ((key, values) in changed) pendingAnswers[key] = PendingAnswer(answeredOn, values)
            }
        }
    }

    // Reports the pending answers again, each for the screen it was given on,
    // now that the core knows the flow version. Caller holds lock.
    private fun reportPendingAnswers() {
        if (pendingAnswers.isEmpty()) return
        val byScreen = mutableMapOf<String, MutableMap<String, List<String>>>()
        for ((key, pending) in pendingAnswers) {
            byScreen.getOrPut(pending.screenId) { mutableMapOf() }[key] = pending.values
        }
        pendingAnswers.clear()
        for ((screenId, answers) in byScreen) {
            reportAnswers(screenId, answers)
            reportedAnswers.putAll(answers)
        }
    }

    // Answers travel only through trackAnswers, and the core keeps only the
    // values the screen's html authors as choice options. Caller holds lock.
    private fun reportAnswers(screenId: String, answers: Map<String, List<String>>) {
        val flowId = reportedFlowId ?: return
        val html = screenHtml[screenId] ?: return
        analytics?.trackAnswers(flowId, screenId, html, answers)
    }

    private suspend fun handleRequestAction(action: CoproductAction.RequestAction) {
        val response = computeRequestResponse(action)
        resolveRequestFn?.invoke(action.requestId, response)
    }

    private suspend fun computeRequestResponse(action: CoproductAction.RequestAction): Map<String, String> {
        if (action.operation == "requestPermission") {
            val requester = requestPermission
                ?: return mapOf("status" to "error", "message" to "No permission requester configured")
            return try {
                requester.request(action.params["permission"] ?: "")
            } catch (e: Exception) {
                mapOf("status" to "error", "message" to e.toString())
            }
        }
        val handler = onNativeOperation
            ?: return mapOf("status" to "error", "message" to "No handler registered for operation \"${action.operation}\"")
        return try {
            handler(action.operation, action.params)
        } catch (e: Exception) {
            mapOf("status" to "error", "message" to e.toString())
        }
    }
}
