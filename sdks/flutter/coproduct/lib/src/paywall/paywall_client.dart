import 'models/entitlement.dart';
import 'models/paywall_snapshot.dart';

/// Thrown by any PaywallClient method whose HTTP response is not 2xx. Carries
/// the server's own error code when the response body has one (every
/// api-worker error response is {error, code?} -- see lib/response.ts), so
/// PaywallRuntime can distinguish e.g. unknown_product from an unrelated
/// failure.
class PaywallServerError implements Exception {
  final int statusCode;
  final String? code;
  final String message;

  const PaywallServerError({
    required this.statusCode,
    this.code,
    required this.message,
  });

  @override
  String toString() =>
      'PaywallServerError($statusCode${code != null ? ', $code' : ''}): $message';
}

/// The HTTP contract CoproductPaywall/PaywallRuntime drive. An abstract
/// interface, not a concrete package:http wrapper, so PaywallRuntime stays
/// unit-testable against a fake -- the same testability property
/// coproduct_onboarding's CoproductClient gives FlowRuntime.
abstract interface class PaywallClient {
  /// GET /paywalls/:paywallId. Returns null when the paywall isn't resolved
  /// for this environment (404) -- the caller decides the fallback UI,
  /// mirroring coproduct_onboarding's fetchOnboardingFlow contract.
  Future<PaywallSnapshot?> fetchPaywall(String paywallId);

  /// POST /v1/purchases. Throws [PaywallServerError] on a non-2xx response.
  Future<List<Entitlement>> recordPurchase({
    required String appUserId,
    required String platform,
    required String storeProductId,
    required String storeTransactionId,
    required DateTime purchaseDate,
    DateTime? expiresDate,
  });

  /// GET /v1/entitlements. Throws [PaywallServerError] on a non-2xx response.
  Future<List<Entitlement>> getEntitlements(String appUserId);

  /// POST /v1/identify. Throws [PaywallServerError] on a non-2xx response.
  Future<void> identify({
    required String appUserId,
    required String targetingKey,
  });
}

/// Optional capability: a client that sends the store's own proof of a
/// purchase along with it, so the server can check the purchase with Apple or
/// Google instead of taking the app's word. The built-in [HttpPaywallClient]
/// implements it. A client that does not is driven through
/// [PaywallClient.recordPurchase], and the server falls back to what it can
/// verify from the transaction id alone.
///
/// A separate interface, not new parameters on [PaywallClient.recordPurchase],
/// because a changed signature would break every existing implementer.
abstract interface class StoreProofPaywallClient implements PaywallClient {
  /// POST /v1/purchases with `signed_transaction` (iOS) or `purchase_token`
  /// (Android) when present. Throws [PaywallServerError] on a non-2xx response.
  Future<List<Entitlement>> recordPurchaseWithProof({
    required String appUserId,
    required String platform,
    required String storeProductId,
    required String storeTransactionId,
    required DateTime purchaseDate,
    DateTime? expiresDate,
    String? signedTransaction,
    String? purchaseToken,
  });
}

/// The paywall view a purchase came from, sent with the purchase so revenue
/// can be credited to the variation the user saw
class PurchaseAttribution {
  const PurchaseAttribution({
    required this.paywallId,
    required this.paywallVersion,
    required this.presentationId,
    required this.variationKey,
    this.experimentId,
  });

  /// The paywall the user bought from
  final String paywallId;

  /// The deployed version of that paywall
  final int paywallVersion;

  /// The id of the paywall view the purchase was made in
  final String presentationId;

  /// The variation of the placement flag that served the paywall, or
  /// `default` when no placement flag served it
  final String variationKey;

  /// The experiment the user takes part in through that variation, or null
  /// when the user is not an experiment participant
  final String? experimentId;
}

/// Optional capability: a client that sends the paywall view a purchase came
/// from along with the store's proof. The built-in [HttpPaywallClient]
/// implements it. A client that does not is driven through
/// [StoreProofPaywallClient.recordPurchaseWithProof] or
/// [PaywallClient.recordPurchase], and the purchase carries no attribution.
///
/// A separate interface, not new parameters on an existing method, because a
/// changed signature would break every existing implementer.
abstract interface class AttributedPaywallClient
    implements StoreProofPaywallClient {
  /// POST /v1/purchases with the store's proof and, when [attribution] is
  /// set, the paywall view the purchase came from. Throws
  /// [PaywallServerError] on a non-2xx response.
  Future<List<Entitlement>> recordPurchaseWithAttribution({
    required String appUserId,
    required String platform,
    required String storeProductId,
    required String storeTransactionId,
    required DateTime purchaseDate,
    DateTime? expiresDate,
    String? signedTransaction,
    String? purchaseToken,
    PurchaseAttribution? attribution,
  });
}
