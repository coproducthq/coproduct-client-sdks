import { AppState, type AppStateStatus } from 'react-native';
import {
  AnalyticsConsent,
  type TrackingAuthorization,
} from '../analyticsConsent';

// The preset's AppState mock does not emit, so the test calls the listener
// the gate registered, as hostTimer.test.ts does
function fireAppStateChange(nextState: AppStateStatus) {
  const calls = (AppState.addEventListener as jest.Mock).mock.calls.filter(
    ([eventName]) => eventName === 'change'
  );
  const [, listener] = calls[calls.length - 1] ?? [];
  listener?.(nextState);
}

function gate(
  tracking: { value: TrackingAuthorization },
  options: { host?: boolean; respects?: boolean } = {}
) {
  return new AnalyticsConsent({
    hostEnabled: options.host ?? true,
    respectsTrackingAuthorization: options.respects ?? true,
    readTracking: () => tracking.value,
  });
}

describe('AnalyticsConsent', () => {
  beforeEach(() => {
    (AppState.addEventListener as jest.Mock).mockClear();
  });

  it('starts enabled when the host allows and tracking is not refused', () => {
    expect(gate({ value: 'allowed' }).isEnabled).toBe(true);
  });

  it('starts disabled when the user refused tracking', () => {
    expect(gate({ value: 'refused' }).isEnabled).toBe(false);
  });

  it('starts disabled when the host turns analytics off', () => {
    expect(gate({ value: 'allowed' }, { host: false }).isEnabled).toBe(false);
  });

  it('ignores a refusal when the host opts out of tracking authorization', () => {
    expect(gate({ value: 'refused' }, { respects: false }).isEnabled).toBe(
      true
    );
  });

  it('turns collection off when a refusal is read on becoming active', () => {
    const tracking = { value: 'allowed' as TrackingAuthorization };
    const consent = gate(tracking);
    const apply = jest.fn();
    consent.start(apply);

    tracking.value = 'refused';
    fireAppStateChange('inactive');
    expect(apply).not.toHaveBeenCalled();
    fireAppStateChange('active');

    expect(apply.mock.calls).toEqual([[false]]);
    consent.stop();
  });

  it('applies an answer that changed before start', () => {
    const tracking = { value: 'allowed' as TrackingAuthorization };
    const consent = gate(tracking);
    tracking.value = 'refused';
    const apply = jest.fn();
    consent.start(apply);

    expect(apply.mock.calls).toEqual([[false]]);
    consent.stop();
  });

  it('keeps collection off when the host turns it on while tracking is refused', () => {
    const consent = gate({ value: 'refused' }, { host: false });
    const apply = jest.fn();
    consent.start(apply);

    consent.setHostEnabled(true);

    expect(apply).not.toHaveBeenCalled();
    expect(consent.isEnabled).toBe(false);
    consent.stop();
  });

  it('passes on only changes from the host switch', () => {
    const consent = gate({ value: 'allowed' });
    const apply = jest.fn();
    consent.start(apply);

    consent.setHostEnabled(true);
    consent.setHostEnabled(false);
    consent.setHostEnabled(false);
    consent.setHostEnabled(true);

    expect(apply.mock.calls).toEqual([[false], [true]]);
    consent.stop();
  });

  it('keeps the last answer when the native read throws', () => {
    let refused = true;
    const consent = new AnalyticsConsent({
      hostEnabled: true,
      respectsTrackingAuthorization: true,
      readTracking: () => {
        if (refused) return 'refused';
        throw new Error('native read failed');
      },
    });
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    consent.start(jest.fn());
    refused = false;

    consent.refreshTracking();

    expect(consent.isEnabled).toBe(false);
    warn.mockRestore();
    consent.stop();
  });

  it('applies nothing after stop', () => {
    const tracking = { value: 'allowed' as TrackingAuthorization };
    const consent = gate(tracking);
    const apply = jest.fn();
    consent.start(apply);
    consent.stop();

    tracking.value = 'refused';
    consent.refreshTracking();
    consent.setHostEnabled(false);

    expect(apply).not.toHaveBeenCalled();
  });
});
