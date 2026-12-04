// react-test-renderer is not a dependency of this package, so the component
// runs against a minimal hooks harness: enough to boot it, take the WebView
// element it renders, and run the unmount cleanup of its mount effect
let mockHookIndex = 0;
let mockSlots: unknown[] = [];
let mockEffects: Array<() => void | (() => void)> = [];

jest.mock('react', () => {
  const actual = jest.requireActual('react');
  return {
    ...actual,
    useState: (initial: unknown) => {
      const i = mockHookIndex++;
      if (!(i in mockSlots)) mockSlots[i] = initial;
      return [
        mockSlots[i],
        (value: unknown) => {
          mockSlots[i] = value;
        },
      ];
    },
    useRef: (initial: unknown) => {
      const i = mockHookIndex++;
      if (!(i in mockSlots)) mockSlots[i] = { current: initial };
      return mockSlots[i];
    },
    useCallback: (fn: unknown) => fn,
    useEffect: (effect: () => void | (() => void)) => {
      mockHookIndex++;
      mockEffects.push(effect);
    },
  };
});
jest.mock('react-native-webview', () => ({ WebView: () => null }));

import type { ReactElement } from 'react';
import { CoproductPaywall } from '../CoproductPaywall';
import type { PaywallClient } from '../paywallClient';
import type { NativePaywallBridge } from '../nativePaywallBridge';
import type { PaywallSnapshot } from '../models/paywallSnapshot';
import { setSharedNativeClient } from '../../sharedNativeClient';
import type { CoproductClientLike } from '../../generated/coproduct_ffi_uniffi';
import { FAKE_PRESENTATION } from '../__fixtures__/recordingAnalytics';

const snapshot: PaywallSnapshot = {
  paywallId: 'p-unmount',
  version: 2,
  templateType: 'hero_single_offer',
  content: { offeringKey: 'default', ctas: [], html: '' },
  packages: {},
  html: '<section></section>',
};

function render(props: Parameters<typeof CoproductPaywall>[0]) {
  mockHookIndex = 0;
  mockEffects = [];
  return CoproductPaywall(props) as ReactElement<{
    children: Array<ReactElement<Record<string, unknown>> | false>;
  }>;
}

describe('CoproductPaywall unmount', () => {
  afterEach(() => setSharedNativeClient(undefined));

  it('reports paywall_closed with a duration when the paywall unmounts', async () => {
    mockSlots = [];
    const native = {
      beginPaywallPresentation: jest.fn(() => FAKE_PRESENTATION),
      trackPaywallEvent: jest.fn(),
      flushEvents: jest.fn(async () => {}),
    } as unknown as CoproductClientLike;
    setSharedNativeClient(native);

    const client: PaywallClient = {
      fetchPaywall: async () => snapshot,
      recordPurchase: async () => [],
      getEntitlements: async () => [],
      identify: async () => {},
    };
    const bridge: NativePaywallBridge = {
      priceFor: async () => '$1',
      purchase: async () => ({ outcome: 'cancelled' }),
      restore: async () => [],
    };
    const props = {
      paywallId: 'p-unmount',
      appUserId: 'user',
      sdkKey: 'cpk_mob_test',
      platformScriptJs: '',
      client,
      bridge,
      placementFlag: 'main_paywall',
    };

    render(props);
    const cleanup = mockEffects[0]?.();
    await new Promise((resolve) => setTimeout(resolve, 0));

    // The boot set the html, so the next render carries the WebView
    const tree = render(props);
    const webView = tree.props.children.find(
      (child) => child !== false && child?.props.onLoadEnd != null
    ) as ReactElement<{ onLoadEnd: () => void }>;
    webView.props.onLoadEnd();
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(native.beginPaywallPresentation).toHaveBeenCalledWith(
      'p-unmount',
      2,
      'main_paywall'
    );

    (cleanup as () => void)();
    (cleanup as () => void)();
    const closed = (native.trackPaywallEvent as jest.Mock).mock.calls.filter(
      (c) => c[1] === 'paywall_closed'
    );
    expect(closed).toHaveLength(1);
    expect(closed[0][2].durationMs).toEqual(expect.any(Number));
  });
});
