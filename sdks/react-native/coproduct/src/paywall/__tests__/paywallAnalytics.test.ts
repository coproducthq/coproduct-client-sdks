import {
  FfiFlowAnalytics,
  FfiPaywallAnalytics,
  GuardedFlowAnalytics,
  GuardedPaywallAnalytics,
  type FlowAnalytics,
  type PaywallAnalytics,
} from '../paywallAnalytics';
import type { CoproductClientLike } from '../../generated/coproduct_ffi_uniffi';
import { FAKE_PRESENTATION } from '../__fixtures__/recordingAnalytics';

function throwing(): never {
  throw new Error('boom');
}

describe('GuardedPaywallAnalytics', () => {
  it('swallows failures, yields no presentation and reports each through onError', () => {
    const onError = jest.fn();
    const inner: PaywallAnalytics = {
      beginPresentation: throwing,
      track: throwing,
      flush: throwing,
    };
    const guarded = new GuardedPaywallAnalytics(inner, onError);

    expect(
      guarded.beginPresentation({ paywallId: 'p', paywallVersion: 1 })
    ).toBeUndefined();
    expect(() => guarded.track(FAKE_PRESENTATION, 'e', {})).not.toThrow();
    expect(() => guarded.flush()).not.toThrow();
    expect(onError.mock.calls.map((c) => c[0])).toEqual([
      'beginPresentation',
      'track',
      'flush',
    ]);
  });

  it('logs through console.warn by default and survives a failing sink', () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const inner: PaywallAnalytics = {
      beginPresentation: throwing,
      track: throwing,
      flush: throwing,
    };
    new GuardedPaywallAnalytics(inner).flush();
    expect(warn).toHaveBeenCalledTimes(1);
    new GuardedPaywallAnalytics(inner, throwing).flush();
    warn.mockRestore();
  });

  it('passes a healthy result through', () => {
    const inner: PaywallAnalytics = {
      beginPresentation: () => FAKE_PRESENTATION,
      track: jest.fn(),
      flush: jest.fn(),
    };
    expect(
      new GuardedPaywallAnalytics(inner).beginPresentation({
        paywallId: 'p',
        paywallVersion: 1,
      })
    ).toBe(FAKE_PRESENTATION);
  });
});

describe('GuardedFlowAnalytics', () => {
  it('swallows every failure and yields no session', () => {
    const onError = jest.fn();
    const inner: FlowAnalytics = {
      beginSession: throwing,
      track: throwing,
      noteFlowVersion: throwing,
      notePaywallRequested: throwing,
      notePlacementRead: throwing,
      trackAnswers: throwing,
      flush: throwing,
    };
    const guarded = new GuardedFlowAnalytics(inner, onError);

    expect(guarded.beginSession()).toBeUndefined();
    guarded.track({ eventType: 'e', sessionId: 's' });
    guarded.noteFlowVersion('f', 1);
    guarded.notePaywallRequested('p');
    guarded.notePlacementRead('flag');
    guarded.trackAnswers({
      flowId: 'f',
      screenId: 's',
      screenHtml: '',
      answers: {},
    });
    guarded.flush();
    expect(onError).toHaveBeenCalledTimes(7);
  });
});

function fakeNative(overrides: Partial<CoproductClientLike> = {}) {
  return {
    beginFlowSession: jest.fn(() => 'sess'),
    trackFlowEvent: jest.fn(),
    trackFlowAnswers: jest.fn(),
    noteFlowVersion: jest.fn(),
    notePaywallRequested: jest.fn(),
    notePlacementRead: jest.fn(),
    beginPaywallPresentation: jest.fn(() => FAKE_PRESENTATION),
    trackPaywallEvent: jest.fn(),
    flushEvents: jest.fn(async () => {}),
    ...overrides,
  } as unknown as CoproductClientLike & Record<string, jest.Mock>;
}

describe('version clamping', () => {
  it('clamps versions to the int32 range before the native call', () => {
    const native = fakeNative();
    const paywall = new FfiPaywallAnalytics(() => native);
    paywall.beginPresentation({ paywallId: 'p', paywallVersion: 2 ** 40 });
    expect(native.beginPaywallPresentation).toHaveBeenCalledWith(
      'p',
      2147483647,
      undefined
    );
    new FfiFlowAnalytics(() => native).noteFlowVersion('f', -(2 ** 40));
    expect(native.noteFlowVersion).toHaveBeenCalledWith('f', -2147483648);
  });
});

describe('FfiPaywallAnalytics', () => {
  it('is a no-op until the SDK is initialized', () => {
    const analytics = new FfiPaywallAnalytics(() => undefined);
    expect(
      analytics.beginPresentation({ paywallId: 'p', paywallVersion: 1 })
    ).toBeUndefined();
    analytics.track(FAKE_PRESENTATION, 'e', {});
    analytics.flush();
  });

  it('forwards the presentation, the placement flag and the event detail', () => {
    const native = fakeNative();
    const analytics = new FfiPaywallAnalytics(() => native);

    const presentation = analytics.beginPresentation({
      paywallId: 'p-1',
      paywallVersion: 3,
      placementFlag: 'main_paywall',
    });
    expect(native.beginPaywallPresentation).toHaveBeenCalledWith(
      'p-1',
      3,
      'main_paywall'
    );
    expect(presentation).toEqual(FAKE_PRESENTATION);

    analytics.track(FAKE_PRESENTATION, 'purchase_result', {
      purchaseResult: 'success',
      packageKey: 'monthly',
      durationMs: 1234.4,
    });
    expect(native.trackPaywallEvent).toHaveBeenCalledWith(
      FAKE_PRESENTATION,
      'purchase_result',
      expect.objectContaining({
        purchaseResult: 'success',
        packageKey: 'monthly',
        durationMs: 1234,
      })
    );
  });

  it('clamps a duration to the unsigned 32-bit range', () => {
    const native = fakeNative();
    const analytics = new FfiPaywallAnalytics(() => native);
    analytics.track(FAKE_PRESENTATION, 'paywall_closed', { durationMs: -5 });
    analytics.track(FAKE_PRESENTATION, 'paywall_closed', {
      durationMs: 2 ** 40,
    });
    const calls = (native.trackPaywallEvent as unknown as jest.Mock).mock
      .calls as unknown[][];
    const durations = calls.map(
      (c) => (c[2] as { durationMs: number }).durationMs
    );
    expect(durations).toEqual([0, 4294967295]);
  });

  it('flushes in the background and drops a rejection', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const native = fakeNative({
      flushEvents: jest.fn(async () => {
        throw new Error('offline');
      }),
    });
    new FfiPaywallAnalytics(() => native).flush();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(native.flushEvents).toHaveBeenCalledTimes(1);
    expect(warn).toHaveBeenCalledTimes(1);
    warn.mockRestore();
  });
});

describe('FfiFlowAnalytics', () => {
  it('is a no-op until the SDK is initialized', () => {
    const analytics = new FfiFlowAnalytics(() => undefined);
    expect(analytics.beginSession()).toBeUndefined();
    analytics.noteFlowVersion('f', 1);
    analytics.flush();
  });

  it('forwards every call, turning answers into a map', () => {
    const native = fakeNative();
    const analytics = new FfiFlowAnalytics(() => native);

    expect(analytics.beginSession()).toBe('sess');
    analytics.track({
      eventType: 'screen_viewed',
      sessionId: 'sess',
      flowId: 'f',
      screenId: 's',
    });
    analytics.noteFlowVersion('f', 4);
    analytics.notePaywallRequested('p');
    analytics.notePlacementRead('flag');
    analytics.trackAnswers({
      flowId: 'f',
      screenId: 's',
      screenHtml: '<p/>',
      answers: { goal: ['a', 'b'] },
    });

    expect(native.trackFlowEvent).toHaveBeenCalledWith(
      'screen_viewed',
      'sess',
      'f',
      's'
    );
    expect(native.noteFlowVersion).toHaveBeenCalledWith('f', 4);
    expect(native.notePaywallRequested).toHaveBeenCalledWith('p');
    expect(native.notePlacementRead).toHaveBeenCalledWith('flag');
    expect(native.trackFlowAnswers).toHaveBeenCalledWith(
      'f',
      's',
      '<p/>',
      new Map([['goal', ['a', 'b']]])
    );
  });
});
