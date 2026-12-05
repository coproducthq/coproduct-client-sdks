import type { Entitlement } from './models/entitlement';
import type { PaywallPackageRef, PaywallSnapshot } from './models/paywallSnapshot';
import type {
  NativePaywallBridge,
  PackageKind,
  PaywallPackageRuntime,
  PurchaseResult,
} from './nativePaywallBridge';
import { parsePaywallAction } from './paywallAction';
import {
  GuardedPaywallAnalytics,
  type PaywallAnalytics,
  type PaywallEventDetail,
  type PaywallPresentation,
  type PurchaseAttribution,
} from './paywallAnalytics';
import {
  isAttributedPaywallClient,
  PaywallServerError,
  type PaywallClient,
} from './paywallClient';

// A monotonic clock for durations, so a wall-clock change mid-view cannot
// skew them. Falls back to Date.now when performance.now is unavailable
function monotonicNowMs(): number {
  const perf = (globalThis as { performance?: { now?: () => number } })
    .performance;
  return typeof perf?.now === 'function' ? perf.now() : Date.now();
}

export type PaywallNavigationDecision = 'prevent' | 'navigate';

export type PaywallPurchaseErrorReason =
  | 'unresolvedProduct'
  | 'serverRejected'
  | 'networkError';

export interface PaywallPurchaseError {
  reason: PaywallPurchaseErrorReason;
  serverCode?: string;
}

export type SetPackagesCallback = (
  packagesByPackageKey: Record<string, PaywallPackageRuntime>
) => Promise<void>;
// entitlements is the resolved set after this purchase/restore landed --
// empty for a cancelled/pending outcome, since nothing was recorded server-side
export type PurchaseResultCallback = (
  result: PurchaseResult,
  entitlements: Entitlement[]
) => void;
export type PurchaseErrorCallback = (error: PaywallPurchaseError) => void;

// Owns everything native does for one paywall session: resolving and
// injecting prices after load, and intercepting purchase/restore/dismiss
// taps. Deliberately does not construct or hold a WebView instance itself,
// so this logic stays unit-testable without a real WebView. Mirrors
// sdks/flutter/coproduct/lib/src/paywall/paywall_runtime.dart.
export class PaywallRuntime {
  private readonly bridge: NativePaywallBridge;
  private readonly client: PaywallClient;
  private readonly appUserId: string;
  private readonly platform: string;
  private readonly setPackages: SetPackagesCallback;
  private readonly onPurchaseResult?: PurchaseResultCallback;
  private readonly onPurchaseError?: PurchaseErrorCallback;
  private readonly onDismiss?: () => void;
  private readonly analytics?: GuardedPaywallAnalytics;
  private readonly placementFlag?: string;
  private snapshot: PaywallSnapshot | undefined;
  private presentation: PaywallPresentation | undefined;
  private shownAt = 0;
  private began = false;
  private closed = false;

  constructor(args: {
    bridge: NativePaywallBridge;
    client: PaywallClient;
    appUserId: string;
    setPackages: SetPackagesCallback;
    onPurchaseResult?: PurchaseResultCallback;
    onPurchaseError?: PurchaseErrorCallback;
    onDismiss?: () => void;
    platform?: string;
    /** Where the session's paywall events go. Undefined records nothing. */
    analytics?: PaywallAnalytics;
    /**
     * The placement flag the paywall was resolved from, recorded on the
     * impression so the core can tag the view with the variation it served.
     */
    placementFlag?: string;
  }) {
    this.bridge = args.bridge;
    this.client = args.client;
    this.appUserId = args.appUserId;
    this.setPackages = args.setPackages;
    this.onPurchaseResult = args.onPurchaseResult;
    this.onPurchaseError = args.onPurchaseError;
    this.onDismiss = args.onDismiss;
    this.platform = args.platform ?? 'IOS';
    this.analytics =
      args.analytics != null
        ? new GuardedPaywallAnalytics(args.analytics)
        : undefined;
    this.placementFlag = args.placementFlag;
  }

  // Resolves the store product id for this runtime's platform. 'ANDROID'
  // reads androidProductId; every other platform value (including the
  // 'IOS' default) reads iosProductId, preserving this feature's original
  // iOS-only behavior exactly for callers that never pass platform.
  private productIdFor(ref: PaywallPackageRef | undefined): string | undefined {
    return this.platform === 'ANDROID' ? ref?.androidProductId : ref?.iosProductId;
  }

  // Resolves a package's price and, when the bridge supports it, its
  // introductory offer. Falls back to a price-only result for a bridge that
  // implements only priceFor.
  private async resolvePackage(
    productId: string,
    kind: PackageKind
  ): Promise<PaywallPackageRuntime> {
    if (this.bridge.packageFor != null) return this.bridge.packageFor(productId, kind);
    return { price: await this.bridge.priceFor(productId, kind), intro: null };
  }

  // Resolves a package for every cta with a known product id, then hands
  // the whole map to setPackages in one call. Resolved in parallel rather
  // than one at a time, so a multi-cta paywall reveals as soon as the
  // slowest single lookup finishes rather than waiting on their sum. A cta
  // with no resolvable product id, or whose resolvePackage call fails, is
  // silently skipped -- the server never renders a price for it either.
  //
  // The first call also records the paywall impression and starts timing the
  // view. A later call, such as a page that finishes loading again, is the
  // same view and records no second impression
  async onSnapshotLoaded(snapshot: PaywallSnapshot): Promise<void> {
    this.snapshot = snapshot;
    if (!this.began) {
      this.began = true;
      this.shownAt = monotonicNowMs();
      this.presentation = this.analytics?.beginPresentation({
        paywallId: snapshot.paywallId,
        paywallVersion: snapshot.version,
        placementFlag: this.placementFlag,
      });
    }
    const resolved = await Promise.all(
      snapshot.content.ctas.map(async (cta) => {
        const packageRef = snapshot.packages[cta.packageKey];
        const productId = this.productIdFor(packageRef);
        if (productId == null) return null;
        try {
          const pkg = await this.resolvePackage(
            productId,
            packageRef?.kind ?? 'subscription'
          );
          return { packageKey: cta.packageKey, pkg };
        } catch {
          return null;
        }
      })
    );

    const packages: Record<string, PaywallPackageRuntime> = {};
    for (const entry of resolved) {
      if (entry != null) packages[entry.packageKey] = entry.pkg;
    }
    if (Object.keys(packages).length > 0) await this.setPackages(packages);
  }

  async handleNavigationRequest(
    url: string
  ): Promise<PaywallNavigationDecision> {
    const action = parsePaywallAction(url);
    if (action == null) return 'navigate';

    switch (action.type) {
      case 'purchase':
        this.report('paywall_action_tapped', {
          actionId: 'purchase',
          packageKey: action.packageKey,
        });
        await this.handlePurchase(action.packageKey);
        break;
      case 'restore':
        this.report('paywall_action_tapped', { actionId: 'restore' });
        await this.handleRestore();
        break;
      case 'dismiss':
        this.report('paywall_action_tapped', { actionId: 'dismiss' });
        this.close();
        this.onDismiss?.();
        break;
    }
    return 'prevent';
  }

  private async handlePurchase(packageKey: string): Promise<void> {
    const packageRef = this.snapshot?.packages[packageKey];
    const productId = this.productIdFor(packageRef);
    if (productId == null) {
      this.report('purchase_result', { purchaseResult: 'fail', packageKey });
      this.onPurchaseError?.({ reason: 'unresolvedProduct' });
      return;
    }

    const kind = packageRef?.kind ?? 'subscription';
    let result: PurchaseResult;
    try {
      result =
        this.bridge.purchaseForUser != null
          ? await this.bridge.purchaseForUser(productId, kind, this.appUserId)
          : await this.bridge.purchase(productId, kind);
    } catch (error) {
      this.report('purchase_result', {
        purchaseResult: 'fail',
        packageKey,
        productId,
      });
      throw error;
    }
    // A pending purchase has no result yet, so it reports none
    const storeResult =
      result.outcome === 'success'
        ? 'success'
        : result.outcome === 'cancelled'
          ? 'cancel'
          : undefined;
    if (storeResult != null) {
      this.report('purchase_result', {
        purchaseResult: storeResult,
        packageKey,
        productId,
        transactionId: result.transactionId,
      });
    }
    if (result.outcome !== 'success') {
      this.onPurchaseResult?.(result, []);
      return;
    }

    let entitlements: Entitlement[];
    try {
      entitlements = await this.record({
        storeProductId: productId,
        storeTransactionId: result.transactionId ?? '',
        purchaseDate: result.purchaseDate ?? new Date(),
        expiresDate: result.expirationDate,
        signedTransaction: result.signedTransaction,
        purchaseToken: result.purchaseToken,
        attribution: this.attribution(),
      });
    } catch (error) {
      if (error instanceof PaywallServerError) {
        this.onPurchaseError?.({
          reason: 'serverRejected',
          serverCode: error.code,
        });
      } else {
        // StoreKit already charged the user by this point (outcome ===
        // success, above) -- a transport failure reporting that purchase
        // must still surface a terminal callback, not propagate uncaught
        // and leave the paywall UI with no signal after a real charge
        this.onPurchaseError?.({ reason: 'networkError' });
      }
      return;
    }
    // Outside the try: a throwing onPurchaseResult callback must never be
    // misattributed as a networkError by the catch above
    this.onPurchaseResult?.(result, entitlements);
  }

  // Sends the paywall view and the store's proof when the client can carry
  // them. A client written before attribution existed sends the proof alone,
  // and one written before proofs existed records the purchase by id alone
  private record(args: {
    storeProductId: string;
    storeTransactionId: string;
    purchaseDate: Date;
    expiresDate?: Date;
    signedTransaction?: string;
    purchaseToken?: string;
    attribution?: PurchaseAttribution;
  }): Promise<Entitlement[]> {
    const { signedTransaction, purchaseToken, attribution, ...purchase } = args;
    const base = {
      appUserId: this.appUserId,
      platform: this.platform,
      ...purchase,
    };
    if (attribution != null && isAttributedPaywallClient(this.client)) {
      return this.client.recordPurchaseWithAttribution({
        ...base,
        signedTransaction,
        purchaseToken,
        attribution,
      });
    }
    if (this.client.recordPurchaseWithProof != null) {
      return this.client.recordPurchaseWithProof({
        ...base,
        signedTransaction,
        purchaseToken,
      });
    }
    return this.client.recordPurchase(base);
  }

  private attribution(): PurchaseAttribution | undefined {
    const presentation = this.presentation;
    if (presentation == null) return undefined;
    return {
      paywallId: presentation.paywallId,
      paywallVersion: presentation.paywallVersion,
      presentationId: presentation.presentationId,
      variationKey: presentation.variationKey,
      experimentId: presentation.experimentId,
    };
  }

  /**
   * Reports paywall_closed once, with the time the paywall was on screen. Safe
   * to call more than once, and does nothing before the impression.
   */
  close(): void {
    if (this.closed || this.presentation == null) return;
    this.closed = true;
    this.report('paywall_closed', {
      durationMs: Math.max(0, monotonicNowMs() - this.shownAt),
    });
  }

  // Tracks the event on the presentation and starts a background flush
  private report(eventType: string, detail: PaywallEventDetail): void {
    const analytics = this.analytics;
    const presentation = this.presentation;
    if (analytics == null || presentation == null) return;
    analytics.track(presentation, eventType, detail);
    analytics.flush();
  }

  // Restores are not attributed: they recover an earlier purchase rather than
  // one this paywall view produced
  private async handleRestore(): Promise<void> {
    const transactions = await this.bridge.restore();
    if (transactions.length === 0) {
      // Nothing to restore is a legitimate, successful outcome -- distinct
      // from every found transaction failing to record, below
      this.onPurchaseResult?.({ outcome: 'success' }, []);
      return;
    }

    // recordPurchase recomputes and returns this appUserId's FULL
    // entitlement set from every active transaction on each call (not an
    // incremental diff), so the last successful call's result already
    // reflects every transaction recorded earlier in this loop -- no
    // merging across calls needed
    let entitlements: Entitlement[] = [];
    let anyRecorded = false;
    for (const tx of transactions) {
      try {
        entitlements = await this.record({
          storeProductId: tx.productId,
          storeTransactionId: tx.transactionId,
          purchaseDate: tx.purchaseDate,
          expiresDate: tx.expirationDate,
          signedTransaction: tx.signedTransaction,
          purchaseToken: tx.purchaseToken,
        });
        anyRecorded = true;
      } catch {
        continue;
      }
    }
    if (!anyRecorded) {
      // Transactions existed but none recorded -- reporting success with
      // an empty entitlement list here would be indistinguishable from a
      // user who genuinely has nothing to restore, hiding a real prior
      // purchase whose restore never reached the server
      this.onPurchaseError?.({ reason: 'networkError' });
      return;
    }
    this.onPurchaseResult?.({ outcome: 'success' }, entitlements);
  }
}
