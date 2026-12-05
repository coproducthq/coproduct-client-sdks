package app.coproduct.paywall

import app.coproduct.paywall.models.Entitlement
import app.coproduct.paywall.models.PaywallSnapshot

/**
 * Thrown by any PaywallClient method whose HTTP response is not 2xx.
 * Carries the server's own error code when the response body has one, so
 * PaywallRuntime can distinguish e.g. unknown_product from an unrelated
 * failure. Mirrors sdks/flutter/coproduct/lib/src/paywall/paywall_client.dart's
 * PaywallServerError and sdks/react-native/coproduct/src/paywall/paywallClient.ts's.
 */
class PaywallServerError(
    val statusCode: Int,
    val code: String?,
    message: String,
) : Exception(message)

/**
 * The HTTP contract CoproductPaywall/PaywallRuntime drive. An interface, not
 * a concrete HTTP client, so PaywallRuntime stays unit-testable against a
 * fake -- the same testability property onboarding's CoproductClient gives
 * FlowRuntime.
 */
interface PaywallClient {
    /** Returns null when the paywall isn't resolved for this environment (404) -- the caller decides the fallback UI. */
    suspend fun fetchPaywall(paywallId: String): PaywallSnapshot?

    /** POST /v1/purchases. Throws PaywallServerError on a non-2xx response. */
    suspend fun recordPurchase(
        appUserId: String,
        platform: String,
        storeProductId: String,
        storeTransactionId: String,
        purchaseDateIso: String,
        expiresDateIso: String?,
    ): List<Entitlement>

    /**
     * POST /v1/purchases with the store's own proof of the purchase
     * (`signed_transaction` on iOS, `purchase_token` on Android) when present,
     * so the server can check the purchase with the store instead of taking
     * the app's word. Throws PaywallServerError on a non-2xx response.
     * Defaults to [recordPurchase], dropping the proof, so existing
     * conformers keep working; the server then falls back to what it can
     * verify from the transaction id alone.
     */
    suspend fun recordPurchaseWithProof(
        appUserId: String,
        platform: String,
        storeProductId: String,
        storeTransactionId: String,
        purchaseDateIso: String,
        expiresDateIso: String?,
        signedTransaction: String? = null,
        purchaseToken: String? = null,
    ): List<Entitlement> = recordPurchase(
        appUserId = appUserId,
        platform = platform,
        storeProductId = storeProductId,
        storeTransactionId = storeTransactionId,
        purchaseDateIso = purchaseDateIso,
        expiresDateIso = expiresDateIso,
    )

    /** GET /v1/entitlements. Throws PaywallServerError on a non-2xx response. */
    suspend fun getEntitlements(appUserId: String): List<Entitlement>

    /** POST /v1/identify. Throws PaywallServerError on a non-2xx response. */
    suspend fun identify(appUserId: String, targetingKey: String)
}

/**
 * A paywall client that can send the paywall view a purchase came from along
 * with the store's proof. The built-in [HttpPaywallClient] implements it. A
 * client that does not is driven through
 * [PaywallClient.recordPurchaseWithProof], and the purchase carries no
 * attribution.
 *
 * A separate interface, not a new member of [PaywallClient], so existing
 * implementers keep compiling.
 */
interface AttributedPaywallClient : PaywallClient {
    /**
     * POST /v1/purchases with the store's proof and, when [attribution] is
     * set, the paywall view the purchase came from. Throws
     * [PaywallServerError] on a non-2xx response.
     */
    suspend fun recordPurchaseWithAttribution(
        appUserId: String,
        platform: String,
        storeProductId: String,
        storeTransactionId: String,
        purchaseDateIso: String,
        expiresDateIso: String?,
        signedTransaction: String?,
        purchaseToken: String?,
        attribution: PurchaseAttribution?,
    ): List<Entitlement>
}
