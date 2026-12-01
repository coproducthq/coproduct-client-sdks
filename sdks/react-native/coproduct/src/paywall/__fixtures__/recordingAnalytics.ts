import type {
  FlowAnalytics,
  PaywallAnalytics,
  PaywallEventDetail,
  PaywallPresentation,
} from '../paywallAnalytics';

/** A presentation a fake hands back, with the tags the core would assign. */
export const FAKE_PRESENTATION: PaywallPresentation = {
  presentationId: 'pres-1',
  paywallId: 'p-1',
  paywallVersion: 1,
  variationKey: 'control',
  experimentId: 'exp-1',
  entrySource: 'direct',
};

/** Records every paywall analytics call, in order. */
export class RecordingPaywallAnalytics implements PaywallAnalytics {
  calls: string[] = [];
  begun: Array<{
    paywallId: string;
    paywallVersion: number;
    placementFlag?: string;
  }> = [];
  tracked: Array<{ eventType: string; detail: PaywallEventDetail }> = [];
  flushes = 0;
  presentation: PaywallPresentation | undefined = FAKE_PRESENTATION;

  beginPresentation(args: {
    paywallId: string;
    paywallVersion: number;
    placementFlag?: string;
  }): PaywallPresentation | undefined {
    this.calls.push('begin');
    this.begun.push(args);
    return this.presentation;
  }

  track(
    _presentation: PaywallPresentation,
    eventType: string,
    detail: PaywallEventDetail
  ): void {
    this.calls.push(`track:${eventType}`);
    this.tracked.push({ eventType, detail });
  }

  flush(): void {
    this.calls.push('flush');
    this.flushes += 1;
  }

  eventTypes(): string[] {
    return this.tracked.map((t) => t.eventType);
  }
}

/** Records every flow analytics call, in order. */
export class RecordingFlowAnalytics implements FlowAnalytics {
  calls: string[] = [];
  tracked: Array<{
    eventType: string;
    sessionId: string;
    flowId?: string;
    screenId?: string;
  }> = [];
  versions: Array<{ flowId: string; version: number }> = [];
  placementsRead: string[] = [];
  paywallsRequested: string[] = [];
  answers: Array<{
    flowId: string;
    screenId: string;
    screenHtml: string;
    answers: Record<string, string[]>;
  }> = [];
  flushes = 0;
  session: string | undefined = 'session-1';

  beginSession(): string | undefined {
    this.calls.push('beginSession');
    return this.session;
  }

  track(args: {
    eventType: string;
    sessionId: string;
    flowId?: string;
    screenId?: string;
  }): void {
    this.calls.push(`track:${args.eventType}`);
    this.tracked.push(args);
  }

  noteFlowVersion(flowId: string, version: number): void {
    this.calls.push('noteFlowVersion');
    this.versions.push({ flowId, version });
  }

  notePaywallRequested(paywallId: string): void {
    this.calls.push('notePaywallRequested');
    this.paywallsRequested.push(paywallId);
  }

  notePlacementRead(flagKey: string): void {
    this.calls.push('notePlacementRead');
    this.placementsRead.push(flagKey);
  }

  trackAnswers(args: {
    flowId: string;
    screenId: string;
    screenHtml: string;
    answers: Record<string, string[]>;
  }): void {
    this.calls.push('trackAnswers');
    this.answers.push(args);
  }

  flush(): void {
    this.calls.push('flush');
    this.flushes += 1;
  }
}
