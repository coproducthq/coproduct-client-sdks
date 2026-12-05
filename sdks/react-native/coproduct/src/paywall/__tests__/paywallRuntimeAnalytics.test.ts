import { PaywallRuntime } from '../paywallRuntime';
import type { PaywallClient } from '../paywallClient';
import type { AttributedPaywallClient } from '../paywallClient';
import type {
  NativePaywallBridge,
  PurchaseResult,
} from '../nativePaywallBridge';
import type { PaywallSnapshot } from '../models/paywallSnapshot';
import type { Entitlement } from '../models/entitlement';
import type { PurchaseAttribution } from '../paywallAnalytics';
import { RecordingPaywallAnalytics } from '../__fixtures__/recordingAnalytics';

const snapshot: PaywallSnapshot = {
  paywallId: 'p-1',
  version: 7,
  templateType: 'hero_single_offer',
  content: {
    offeringKey: 'default',
    ctas: [{ packageKey: 'monthly', label: 'Subscribe' }],
    html: '',
  },
  packages: { monthly: { iosProductId: 'premium_monthly' } },
  html: '',
};

const entitlements: Entitlement[] = [
  {
    entitlementId: 'premium',
    isActive: true,
    willRenew: true,
    source: 'PURCHASE',
  },
];

function bridge(purchase: () => Promise<PurchaseResult>): NativePaywallBridge {
  return {
    priceFor: async () => '$1',
    purchase,
    restore: async () => [],
  };
}

class PlainClient implements PaywallClient {
  recorded = 0;
  async fetchPaywall() {
    return undefined;
  }
  async recordPurchase() {
    this.recorded += 1;
    return entitlements;
  }
  async getEntitlements() {
    return [];
  }
  async identify() {}
}

class AttributedClient extends PlainClient implements AttributedPaywallClient {
  attributions: Array<PurchaseAttribution | undefined> = [];
  async recordPurchaseWithAttribution(args: {
    attribution?: PurchaseAttribution;
  }) {
    this.attributions.push(args.attribution);
    return entitlements;
  }
}

function makeRuntime(args: {
  bridge: NativePaywallBridge;
  client?: PaywallClient;
  analytics?: RecordingPaywallAnalytics;
  placementFlag?: string;
  onDismiss?: () => void;
  onPurchaseError?: jest.Mock;
}) {
  return new PaywallRuntime({
    bridge: args.bridge,
    client: args.client ?? new PlainClient(),
    appUserId: 'user',
    setPackages: async () => {},
    analytics: args.analytics,
    placementFlag: args.placementFlag,
    onDismiss: args.onDismiss,
    onPurchaseError: args.onPurchaseError,
  });
}

const purchaseUrl = 'coproduct-action:purchase?packageKey=monthly';

describe('PaywallRuntime analytics', () => {
  it('records the impression once, with the placement flag', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics,
      placementFlag: 'main_paywall',
    });

    await runtime.onSnapshotLoaded(snapshot);
    await runtime.onSnapshotLoaded(snapshot);

    expect(analytics.begun).toEqual([
      { paywallId: 'p-1', paywallVersion: 7, placementFlag: 'main_paywall' },
    ]);
  });

  it('reports a purchase tap then a success result, and flushes after each event', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({
        outcome: 'success',
        transactionId: 'tx-1',
        purchaseDate: new Date(),
      })),
      analytics,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest(purchaseUrl);

    expect(analytics.tracked).toEqual([
      {
        eventType: 'paywall_action_tapped',
        detail: { actionId: 'purchase', packageKey: 'monthly' },
      },
      {
        eventType: 'purchase_result',
        detail: {
          purchaseResult: 'success',
          packageKey: 'monthly',
          productId: 'premium_monthly',
          transactionId: 'tx-1',
        },
      },
    ]);
    expect(analytics.flushes).toBe(2);
  });

  it('reports cancel, and reports nothing for a pending purchase', async () => {
    const cancelled = new RecordingPaywallAnalytics();
    const r1 = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics: cancelled,
    });
    await r1.onSnapshotLoaded(snapshot);
    await r1.handleNavigationRequest(purchaseUrl);
    expect(cancelled.tracked[1]?.detail.purchaseResult).toBe('cancel');

    const pending = new RecordingPaywallAnalytics();
    const r2 = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'pending' })),
      analytics: pending,
    });
    await r2.onSnapshotLoaded(snapshot);
    await r2.handleNavigationRequest(purchaseUrl);
    expect(pending.eventTypes()).toEqual(['paywall_action_tapped']);
  });

  it('reports fail for an unresolved product', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const onPurchaseError = jest.fn();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics,
      onPurchaseError,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest(
      'coproduct-action:purchase?packageKey=missing'
    );
    expect(analytics.tracked[1]).toEqual({
      eventType: 'purchase_result',
      detail: { purchaseResult: 'fail', packageKey: 'missing' },
    });
    expect(onPurchaseError).toHaveBeenCalledWith({
      reason: 'unresolvedProduct',
    });
  });

  it('reports fail for a thrown bridge call and still rethrows it', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const runtime = makeRuntime({
      bridge: bridge(async () => {
        throw new Error('store down');
      }),
      analytics,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await expect(runtime.handleNavigationRequest(purchaseUrl)).rejects.toThrow(
      'store down'
    );
    expect(analytics.tracked[1]).toEqual({
      eventType: 'purchase_result',
      detail: {
        purchaseResult: 'fail',
        packageKey: 'monthly',
        productId: 'premium_monthly',
      },
    });
  });

  it('reports the restore and dismiss taps, and closes on dismiss', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const onDismiss = jest.fn();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics,
      onDismiss,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest('coproduct-action:restore');
    await runtime.handleNavigationRequest('coproduct-action:dismiss');

    expect(analytics.eventTypes()).toEqual([
      'paywall_action_tapped',
      'paywall_action_tapped',
      'paywall_closed',
    ]);
    expect(analytics.tracked[0]?.detail.actionId).toBe('restore');
    expect(analytics.tracked[1]?.detail.actionId).toBe('dismiss');
    expect(analytics.tracked[2]?.detail.durationMs).toEqual(expect.any(Number));
    expect(onDismiss).toHaveBeenCalled();
  });

  it('close is idempotent and silent before the impression', async () => {
    const analytics = new RecordingPaywallAnalytics();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics,
    });
    runtime.close();
    expect(analytics.tracked).toEqual([]);

    await runtime.onSnapshotLoaded(snapshot);
    runtime.close();
    runtime.close();
    expect(analytics.eventTypes()).toEqual(['paywall_closed']);
  });

  it('records no event when beginPresentation yields no presentation', async () => {
    const analytics = new RecordingPaywallAnalytics();
    analytics.presentation = undefined;
    const runtime = makeRuntime({
      bridge: bridge(async () => ({ outcome: 'cancelled' })),
      analytics,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest(purchaseUrl);
    runtime.close();
    expect(analytics.tracked).toEqual([]);
  });

  it('never throws into the host when analytics fails', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const analytics = new RecordingPaywallAnalytics();
    analytics.track = () => {
      throw new Error('boom');
    };
    analytics.beginPresentation = () => {
      throw new Error('boom');
    };
    const onPurchaseResult = jest.fn();
    const runtime = new PaywallRuntime({
      bridge: bridge(async () => ({
        outcome: 'success',
        transactionId: 'tx',
        purchaseDate: new Date(),
      })),
      client: new PlainClient(),
      appUserId: 'user',
      setPackages: async () => {},
      analytics,
      onPurchaseResult,
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest(purchaseUrl);
    runtime.close();
    expect(onPurchaseResult).toHaveBeenCalled();
    warn.mockRestore();
  });

  it('sends attribution with a purchase through an attributed client', async () => {
    const client = new AttributedClient();
    const runtime = makeRuntime({
      bridge: bridge(async () => ({
        outcome: 'success',
        transactionId: 'tx',
        purchaseDate: new Date(),
      })),
      client,
      analytics: new RecordingPaywallAnalytics(),
    });
    await runtime.onSnapshotLoaded(snapshot);
    await runtime.handleNavigationRequest(purchaseUrl);
    expect(client.attributions).toEqual([
      {
        paywallId: 'p-1',
        paywallVersion: 1,
        presentationId: 'pres-1',
        variationKey: 'control',
        experimentId: 'exp-1',
      },
    ]);
  });

  it('records unattributed when analytics is off, and falls back for a plain client', async () => {
    const attributed = new AttributedClient();
    const ok = bridge(async () => ({
      outcome: 'success',
      transactionId: 'tx',
      purchaseDate: new Date(),
    }));
    const off = makeRuntime({ bridge: ok, client: attributed });
    await off.onSnapshotLoaded(snapshot);
    await off.handleNavigationRequest(purchaseUrl);
    // No presentation, so the plain proof path records the purchase
    expect(attributed.attributions).toEqual([]);
    expect(attributed.recorded).toBe(1);

    const plain = new PlainClient();
    const on = makeRuntime({
      bridge: ok,
      client: plain,
      analytics: new RecordingPaywallAnalytics(),
    });
    await on.onSnapshotLoaded(snapshot);
    await on.handleNavigationRequest(purchaseUrl);
    expect(plain.recorded).toBe(1);
  });
});
