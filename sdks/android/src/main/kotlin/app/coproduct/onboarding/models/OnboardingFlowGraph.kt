package app.coproduct.onboarding.models

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonPrimitive

/**
 * A parsed onboarding flow.
 *
 * [version] is the published version of the flow this graph came from, when
 * the document names one. The core records an answer only when it knows the
 * flow version, so the runtime notes it before reporting answers.
 */
data class OnboardingFlowGraph(
    val startScreenId: String,
    val screens: List<Screen>,
    val version: Int? = null,
) {
    fun screenById(id: String): Screen? = screens.firstOrNull { it.id == id }

    companion object {
        /**
         * Parses a graph. A non-negative integer `version` key is read as the
         * flow's version, and any other value is ignored.
         */
        fun fromJson(json: JsonObject): OnboardingFlowGraph = OnboardingFlowGraph(
            startScreenId = json["startScreenId"]!!.jsonPrimitive.content,
            screens = (json["screens"] as JsonArray).map { Screen.fromJson(it as JsonObject) },
            version = readVersion(json["version"]),
        )

        private fun readVersion(element: kotlinx.serialization.json.JsonElement?): Int? {
            val primitive = element as? JsonPrimitive ?: return null
            if (primitive.isString) return null
            return primitive.content.toIntOrNull()?.takeIf { it >= 0 }
        }
    }
}
