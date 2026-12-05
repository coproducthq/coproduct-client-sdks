jest.mock('@react-native-async-storage/async-storage', () =>
  // (see localProgressStore.test.ts for why this exact subpath)
  require('@react-native-async-storage/async-storage/jest/async-storage-mock')
);
jest.mock('react-native-permissions', () =>
  require('react-native-permissions/mock')
);

import AsyncStorage from '@react-native-async-storage/async-storage';
import { FlowRuntime } from '../flowRuntime';
import { LocalProgressStore } from '../localProgressStore';
import { parseOnboardingFlowGraph } from '../models/onboardingFlowGraph';
import type { CoproductClient } from '../coproductClient';
import { RecordingFlowAnalytics } from '../../paywall/__fixtures__/recordingAnalytics';

beforeEach(async () => {
  await AsyncStorage.clear();
});

const client: CoproductClient = {
  resolveStringFlag: () => undefined,
  fetchOnboardingFlow: async () => undefined,
  sdkContextAttributes: {},
  sdkContextSegmentKeys: new Set(),
  refresh: async () => {},
};

function graphWith(version?: number) {
  return parseOnboardingFlowGraph({
    startScreenId: 'welcome',
    ...(version != null ? { version } : {}),
    screens: [
      {
        id: 'welcome',
        html: '<input type="radio" name="goal" value="a">',
        transitions: [],
        defaultNext: { type: 'screen', screenId: 'two' },
      },
      {
        id: 'two',
        html: '<p>two</p>',
        transitions: [],
        defaultNext: { type: 'complete' },
      },
    ],
  });
}

function setup(version: number | null = 5) {
  const analytics = new RecordingFlowAnalytics();
  const runtime = new FlowRuntime({
    client,
    progressStore: new LocalProgressStore(),
    flowId: 'f-1',
    flowVersion: 1,
    analytics,
  });
  const html = runtime.buildShellHtml({
    graph: graphWith(version ?? undefined),
    flowId: 'f-1',
  });
  return { analytics, runtime, html };
}

const track = (event: string, screenId: string, answers = {}) =>
  `coproduct-action:track?event=${event}&screenId=${screenId}&answers=${encodeURIComponent(
    JSON.stringify(answers)
  )}`;

describe('FlowRuntime analytics', () => {
  it('begins a session, notes the version, then reports flow_started', () => {
    const { analytics } = setup(5);
    expect(analytics.calls).toEqual([
      'beginSession',
      'noteFlowVersion',
      'track:flow_started',
      'flush',
    ]);
    expect(analytics.versions).toEqual([{ flowId: 'f-1', version: 5 }]);
    expect(analytics.tracked[0]).toMatchObject({
      eventType: 'flow_started',
      sessionId: 'session-1',
      flowId: 'f-1',
    });
  });

  it('reports flow_started once across rebuilds, but notes the version each time', () => {
    const { analytics, runtime } = setup(5);
    runtime.buildShellHtml({ graph: graphWith(5), flowId: 'f-1' });
    expect(
      analytics.calls.filter((c) => c === 'track:flow_started')
    ).toHaveLength(1);
    expect(analytics.versions).toHaveLength(2);
  });

  it('reports the four tracked events with their screen and a flush each', async () => {
    const { analytics, runtime } = setup();
    for (const event of [
      'screen_viewed',
      'action_tapped',
      'flow_completed',
      'flow_dismissed',
    ]) {
      await runtime.handleNavigationRequest(track(event, 'welcome'));
    }
    const reported = analytics.tracked.slice(1);
    expect(reported.map((t) => t.eventType)).toEqual([
      'screen_viewed',
      'action_tapped',
      'flow_completed',
      'flow_dismissed',
    ]);
    expect(reported.every((t) => t.screenId === 'welcome')).toBe(true);
    expect(analytics.flushes).toBe(5);
  });

  it('does not report an event the script sends outside the four', async () => {
    const { analytics, runtime } = setup();
    await runtime.handleNavigationRequest(track('custom_thing', 'welcome'));
    expect(analytics.tracked.map((t) => t.eventType)).toEqual(['flow_started']);
  });

  it('reports answers through trackAnswers with the screen html, once per change', async () => {
    const { analytics, runtime } = setup();
    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['a'] })
    );
    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['a'] })
    );
    expect(analytics.answers).toEqual([
      {
        flowId: 'f-1',
        screenId: 'welcome',
        screenHtml: '<input type="radio" name="goal" value="a">',
        answers: { goal: ['a'] },
      },
    ]);
    // Answers go out before the event, so its flush carries them
    const calls = analytics.calls;
    expect(calls.indexOf('trackAnswers')).toBe(
      calls.indexOf('track:action_tapped') - 1
    );

    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['b'] })
    );
    expect(analytics.answers).toHaveLength(2);
  });

  it('attributes answers to the screen the user left on screen_viewed', async () => {
    const { analytics, runtime } = setup();
    await runtime.handleNavigationRequest(
      track('screen_viewed', 'two', { goal: ['a'] })
    );
    expect(analytics.answers[0]?.screenId).toBe('welcome');
  });

  it('does not re-report answers restored from saved progress', () => {
    const analytics = new RecordingFlowAnalytics();
    const runtime = new FlowRuntime({
      client,
      progressStore: new LocalProgressStore(),
      flowId: 'f-1',
      flowVersion: 1,
      analytics,
    });
    runtime.buildShellHtml({
      graph: graphWith(5),
      flowId: 'f-1',
      initialAnswers: { goal: ['a'] },
    });
    return runtime
      .handleNavigationRequest(
        track('action_tapped', 'welcome', { goal: ['a'] })
      )
      .then(() => expect(analytics.answers).toEqual([]));
  });

  it('holds answers until the version is noted, then reports them again', async () => {
    const { analytics, runtime } = setup(null);
    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['a'] })
    );
    // Sent once while unversioned, and held as pending
    expect(analytics.answers).toHaveLength(1);

    runtime.buildShellHtml({ graph: graphWith(5), flowId: 'f-1' });
    await runtime.handleNavigationRequest(track('action_tapped', 'welcome'));
    expect(analytics.answers).toHaveLength(2);
    expect(analytics.answers[1]).toMatchObject({
      screenId: 'welcome',
      answers: { goal: ['a'] },
    });

    // Reported now, so a further identical event adds nothing
    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['a'] })
    );
    expect(analytics.answers).toHaveLength(2);
  });

  it('notes the paywall before the host callback shows it', async () => {
    const analytics = new RecordingFlowAnalytics();
    const order: string[] = [];
    const runtime = new FlowRuntime({
      client,
      progressStore: new LocalProgressStore(),
      flowId: 'f-1',
      flowVersion: 1,
      analytics,
      onShowPaywall: async () => {
        order.push(`host after ${analytics.paywallsRequested.join(',')}`);
      },
    });
    await runtime.handleNavigationRequest(
      'coproduct-action:showPaywall?paywallId=pw-9'
    );
    expect(analytics.paywallsRequested).toEqual(['pw-9']);
    expect(order).toEqual(['host after pw-9']);
  });

  it('reports no event when no session starts', async () => {
    const analytics = new RecordingFlowAnalytics();
    analytics.session = undefined;
    const runtime = new FlowRuntime({
      client,
      progressStore: new LocalProgressStore(),
      flowId: 'f-1',
      flowVersion: 1,
      analytics,
    });
    runtime.buildShellHtml({ graph: graphWith(5), flowId: 'f-1' });
    await runtime.handleNavigationRequest(track('screen_viewed', 'welcome'));
    expect(analytics.tracked).toEqual([]);
  });

  it('never throws into the host when analytics fails', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const analytics = new RecordingFlowAnalytics();
    const boom = () => {
      throw new Error('boom');
    };
    Object.assign(analytics, {
      beginSession: boom,
      track: boom,
      trackAnswers: boom,
      noteFlowVersion: boom,
      notePaywallRequested: boom,
      flush: boom,
    });
    const events: string[] = [];
    const runtime = new FlowRuntime({
      client,
      progressStore: new LocalProgressStore(),
      flowId: 'f-1',
      flowVersion: 1,
      analytics,
      onEvent: async (event) => {
        events.push(event);
      },
    });
    runtime.buildShellHtml({ graph: graphWith(5), flowId: 'f-1' });
    await runtime.handleNavigationRequest(
      track('action_tapped', 'welcome', { goal: ['a'] })
    );
    await runtime.handleNavigationRequest(
      'coproduct-action:showPaywall?paywallId=pw'
    );
    expect(events).toEqual(['action_tapped']);
    warn.mockRestore();
  });
});
