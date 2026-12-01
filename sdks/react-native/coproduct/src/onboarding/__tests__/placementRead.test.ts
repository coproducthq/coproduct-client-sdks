jest.mock('react-native-webview', () => ({ WebView: () => null }));
jest.mock('react-native-permissions', () =>
  require('react-native-permissions/mock')
);
jest.mock('@react-native-async-storage/async-storage', () =>
  require('@react-native-async-storage/async-storage/jest/async-storage-mock')
);

import { resolveFlowId } from '../CoproductOnboardingFlow';
import type { CoproductClient } from '../coproductClient';
import { RecordingFlowAnalytics } from '../../paywall/__fixtures__/recordingAnalytics';

function clientServing(flowId: string | undefined): CoproductClient {
  return {
    resolveStringFlag: () => flowId,
  } as unknown as CoproductClient;
}

describe('resolveFlowId', () => {
  it('notes the placement flag and returns the flow id', () => {
    const analytics = new RecordingFlowAnalytics();
    expect(
      resolveFlowId(clientServing('flow-1'), 'onboarding', analytics)
    ).toBe('flow-1');
    expect(analytics.placementsRead).toEqual(['onboarding']);
  });

  it('notes the placement flag when the flag resolves no flow', () => {
    const analytics = new RecordingFlowAnalytics();
    expect(
      resolveFlowId(clientServing(undefined), 'onboarding', analytics)
    ).toBeUndefined();
    expect(analytics.placementsRead).toEqual(['onboarding']);
  });
});
