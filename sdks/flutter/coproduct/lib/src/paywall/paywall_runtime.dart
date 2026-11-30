import 'models/entitlement.dart';
import 'models/paywall_snapshot.dart';
import 'native_paywall_bridge.dart';
import 'paywall_action.dart';
import 'paywall_analytics.dart';
import 'paywall_client.dart';

/// A native-side decision about a WebView navigation request. Deliberately
/// not webview_flutter's own NavigationDecision type, mirroring
/// coproduct_onboarding's FlowNavigationDecision -- keeps this class
/// testable without importing a plugin that needs a real platform channel.
enum PaywallNavigationDecision { prevent, navigate }

enum PaywallPurchaseErrorReason {
  unresolvedProduct,
  serverRejected,
  networkError,
}

class PaywallPurchaseError {
  final PaywallPurchaseErrorReason reason;
  final String? serverCode;
  const PaywallPurchaseError(this.reason, {this.serverCode});
}

typedef SetPackagesCallback =
    Future<void> Function(
      Map<String, PaywallPackageRuntime> packagesByPackageKey,
    );
// entitlements is the resolved set after this purchase/restore landed --
// empty for a cancelled/pending outcome, since nothing was recorded server-side
typedef PurchaseResultCallback =
    void Function(PurchaseResult result, List<Entitlement> entitlements);
typedef PurchaseErrorCallback = void Function(PaywallPurchaseError error);

/// Owns everything native does for one paywall session: resolving and
/// injecting prices after load, and intercepting purchase/restore/dismiss
/// taps. Deliberately does not construct or hold a WebViewController itself,
/// so this logic stays unit-testable without a real WebView -- mirrors
/// coproduct_onboarding's FlowRuntime.
class PaywallRuntime {
  final NativePaywallBridge bridge;
  final PaywallClient client;
  final String appUserId;
  final String platform;
  final SetPackagesCallback setPackages;
  final PurchaseResultCallback? onPurchaseResult;
  final PurchaseErrorCallback? onPurchaseError;
  final void Function()? onDismiss;

  /// Where the session's paywall events go. Null records nothing
  final PaywallAnalytics? analytics;

  /// The placement flag the paywall was resolved from, recorded on the
  /// impression so the core can tag the view with the variation it served
  final String? placementFlag;

  PaywallSnapshot? _snapshot;
  PaywallPresentation? _presentation;
  final Stopwatch _onScreen = Stopwatch();
  bool _began = false;
  bool _closed = false;

  PaywallRuntime({
    required this.bridge,
    required this.client,
    required this.appUserId,
    required this.setPackages,
    this.onPurchaseResult,
    this.onPurchaseError,
    this.onDismiss,
    this.platform = 'IOS',
    this.analytics,
    this.placementFlag,
  });

  /// Resolves which product id this platform's store purchases, and which
  /// PaywallPackageRef.kind to purchase it as. Android reads
  /// androidProductId; every other platform (today, only iOS) reads
  /// iosProductId -- webProductId has no purchasing path on any platform yet.
  String? _productIdFor(PaywallPackageRef? ref) =>
      platform == 'ANDROID' ? ref?.androidProductId : ref?.iosProductId;

  /// Resolves a package (price plus eligible intro offer) for every cta with
  /// a known product id, then hands the whole map to setPackages in one
  /// call. Resolution runs concurrently, since each native lookup awaits the
  /// store, so a multi-cta paywall reveals as fast as its slowest product
  /// rather than the sum of all of them. A cta with no resolvable product id
  /// (snapshot.packages has no entry, or this platform's bridge is
  /// unavailable), or whose packageFor call fails, is silently skipped --
  /// the server never renders a price for it either, so the skeleton's price
  /// span simply stays blank.
  ///
  /// The first call also records the paywall impression and starts timing the
  /// view. A later call, such as a page that finishes loading again, is the
  /// same view and records no second impression
  Future<void> onSnapshotLoaded(PaywallSnapshot snapshot) async {
    _snapshot = snapshot;
    if (!_began) {
      _began = true;
      _onScreen.start();
      _presentation = analytics?.beginPresentation(
        paywallId: snapshot.paywallId,
        paywallVersion: snapshot.version,
        placementFlag: placementFlag,
      );
    }
    final resolved = await Future.wait(
      snapshot.content.ctas.map((cta) async {
        final ref = snapshot.packages[cta.packageKey];
        final productId = _productIdFor(ref);
        if (productId == null) return null;
        try {
          final kind = ref?.kind ?? PackageKind.subscription;
          final b = bridge;
          // A bridge that resolves full packages (price + eligible intro
          // offer) implements PackageResolvingBridge. One that only knows
          // prices falls back to a price-only package with no intro -- so a
          // custom bridge written before packages existed keeps working
          // unchanged.
          final pkg = b is PackageResolvingBridge
              ? await b.packageFor(productId, kind)
              : PaywallPackageRuntime(price: await b.priceFor(productId, kind));
          return MapEntry(cta.packageKey, pkg);
        } catch (_) {
          // One product's pricing failure (plugin unavailable, or a native
          // store error for this specific product) must not abort pricing
          // for the rest of the ctas in this snapshot
          return null;
        }
      }),
    );
    final packages = Map<String, PaywallPackageRuntime>.fromEntries(
      resolved.whereType<MapEntry<String, PaywallPackageRuntime>>(),
    );
    if (packages.isNotEmpty) await setPackages(packages);
  }

  Future<PaywallNavigationDecision> handleNavigationRequest(String url) async {
    final action = PaywallAction.parse(url);
    if (action == null) return PaywallNavigationDecision.navigate;

    switch (action) {
      case PurchaseAction():
        _report(
          'paywall_action_tapped',
          PaywallEventDetail(
            actionId: 'purchase',
            packageKey: action.packageKey,
          ),
        );
        await _handlePurchase(action.packageKey);
      case RestoreAction():
        _report(
          'paywall_action_tapped',
          const PaywallEventDetail(actionId: 'restore'),
        );
        await _handleRestore();
      case DismissAction():
        _report(
          'paywall_action_tapped',
          const PaywallEventDetail(actionId: 'dismiss'),
        );
        close();
        onDismiss?.call();
    }
    return PaywallNavigationDecision.prevent;
  }

  Future<void> _handlePurchase(String packageKey) async {
    final ref = _snapshot?.packages[packageKey];
    final productId = _productIdFor(ref);
    if (productId == null) {
      _report(
        'purchase_result',
        PaywallEventDetail(purchaseResult: 'fail', packageKey: packageKey),
      );
      onPurchaseError?.call(
        const PaywallPurchaseError(
          PaywallPurchaseErrorReason.unresolvedProduct,
        ),
      );
      return;
    }

    final kind = ref?.kind ?? PackageKind.subscription;
    final bridge = this.bridge;
    final PurchaseResult result;
    try {
      result = bridge is UserBoundPurchaseBridge
          ? await bridge.purchaseForUser(productId, kind, appUserId)
          : await bridge.purchase(productId, kind);
    } catch (_) {
      _report(
        'purchase_result',
        PaywallEventDetail(
          purchaseResult: 'fail',
          packageKey: packageKey,
          productId: productId,
        ),
      );
      rethrow;
    }
    // A pending purchase has no result yet, so it reports none
    final storeResult = switch (result.outcome) {
      PurchaseOutcome.success => 'success',
      PurchaseOutcome.cancelled => 'cancel',
      PurchaseOutcome.pending => null,
    };
    if (storeResult != null) {
      _report(
        'purchase_result',
        PaywallEventDetail(
          purchaseResult: storeResult,
          packageKey: packageKey,
          productId: productId,
          transactionId: result.transactionId,
        ),
      );
    }
    if (result.outcome != PurchaseOutcome.success) {
      onPurchaseResult?.call(result, const []);
      return;
    }

    final List<Entitlement> entitlements;
    try {
      entitlements = await _record(
        storeProductId: productId,
        storeTransactionId: result.transactionId!,
        purchaseDate: result.purchaseDate!,
        expiresDate: result.expirationDate,
        signedTransaction: result.signedTransaction,
        purchaseToken: result.purchaseToken,
        attribution: _attribution,
      );
    } on PaywallServerError catch (e) {
      onPurchaseError?.call(
        PaywallPurchaseError(
          PaywallPurchaseErrorReason.serverRejected,
          serverCode: e.code,
        ),
      );
      return;
    } catch (_) {
      // StoreKit already charged the user by this point (outcome ==
      // success, above) -- a transport failure reporting that purchase
      // must still surface a terminal callback, not propagate uncaught and
      // leave the paywall UI with no signal after a real charge
      onPurchaseError?.call(
        const PaywallPurchaseError(PaywallPurchaseErrorReason.networkError),
      );
      return;
    }
    // Outside the try: a throwing onPurchaseResult callback must never be
    // misattributed as a networkError by the catch above
    onPurchaseResult?.call(result, entitlements);
  }

  // Sends the paywall view and the store's proof when the client can carry
  // them. A client written before attribution existed sends the proof alone,
  // and one written before proofs existed records the purchase by id alone
  Future<List<Entitlement>> _record({
    required String storeProductId,
    required String storeTransactionId,
    required DateTime purchaseDate,
    DateTime? expiresDate,
    String? signedTransaction,
    String? purchaseToken,
    PurchaseAttribution? attribution,
  }) {
    final client = this.client;
    if (attribution != null && client is AttributedPaywallClient) {
      return client.recordPurchaseWithAttribution(
        appUserId: appUserId,
        platform: platform,
        storeProductId: storeProductId,
        storeTransactionId: storeTransactionId,
        purchaseDate: purchaseDate,
        expiresDate: expiresDate,
        signedTransaction: signedTransaction,
        purchaseToken: purchaseToken,
        attribution: attribution,
      );
    }
    if (client is StoreProofPaywallClient) {
      return client.recordPurchaseWithProof(
        appUserId: appUserId,
        platform: platform,
        storeProductId: storeProductId,
        storeTransactionId: storeTransactionId,
        purchaseDate: purchaseDate,
        expiresDate: expiresDate,
        signedTransaction: signedTransaction,
        purchaseToken: purchaseToken,
      );
    }
    return client.recordPurchase(
      appUserId: appUserId,
      platform: platform,
      storeProductId: storeProductId,
      storeTransactionId: storeTransactionId,
      purchaseDate: purchaseDate,
      expiresDate: expiresDate,
    );
  }

  PurchaseAttribution? get _attribution {
    final presentation = _presentation;
    if (presentation == null) return null;
    return PurchaseAttribution(
      paywallId: presentation.paywallId,
      paywallVersion: presentation.paywallVersion,
      presentationId: presentation.presentationId,
      variationKey: presentation.variationKey,
      experimentId: presentation.experimentId,
    );
  }

  /// Reports paywall_closed once, with the time the paywall was on screen.
  /// Safe to call more than once, and does nothing before the impression
  void close() {
    if (_closed || _presentation == null) return;
    _closed = true;
    _onScreen.stop();
    _report(
      'paywall_closed',
      PaywallEventDetail(durationMs: _onScreen.elapsedMilliseconds),
    );
  }

  void _report(String eventType, PaywallEventDetail detail) {
    final analytics = this.analytics;
    final presentation = _presentation;
    if (analytics == null || presentation == null) return;
    analytics.track(presentation, eventType, detail);
    analytics.flush();
  }

  // Restores are not attributed: they recover an earlier purchase rather than
  // one this paywall view produced
  Future<void> _handleRestore() async {
    final transactions = await bridge.restore();
    if (transactions.isEmpty) {
      // Nothing to restore is a legitimate, successful outcome -- distinct
      // from every found transaction failing to record, below
      onPurchaseResult?.call(
        const PurchaseResult(outcome: PurchaseOutcome.success),
        const [],
      );
      return;
    }
    // recordPurchase recomputes and returns this appUserId's FULL
    // entitlement set from every active transaction on each call (not an
    // incremental diff), so the last successful call's result already
    // reflects every transaction recorded earlier in this loop -- no
    // merging across calls needed
    List<Entitlement> entitlements = const [];
    var anyRecorded = false;
    for (final tx in transactions) {
      try {
        entitlements = await _record(
          storeProductId: tx.productId,
          storeTransactionId: tx.transactionId,
          purchaseDate: tx.purchaseDate,
          expiresDate: tx.expirationDate,
          signedTransaction: tx.signedTransaction,
          purchaseToken: tx.purchaseToken,
        );
        anyRecorded = true;
      } catch (_) {
        // One restored transaction failing (server rejection or a
        // transport error) doesn't abort the rest -- each is reported
        // independently
        continue;
      }
    }
    if (!anyRecorded) {
      // Transactions existed but none recorded -- reporting success with an
      // empty entitlement list here would be indistinguishable from a user
      // who genuinely has nothing to restore, hiding a real prior purchase
      // whose restore never reached the server
      onPurchaseError?.call(
        const PaywallPurchaseError(PaywallPurchaseErrorReason.networkError),
      );
      return;
    }
    onPurchaseResult?.call(
      const PurchaseResult(outcome: PurchaseOutcome.success),
      entitlements,
    );
  }
}
