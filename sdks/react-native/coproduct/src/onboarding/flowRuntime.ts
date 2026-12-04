import {
  GuardedFlowAnalytics,
  type FlowAnalytics,
} from '../paywall/paywallAnalytics';
import { parseCoproductAction, type CoproductAction } from './coproductAction';
import type { CoproductClient } from './coproductClient';
import { LocalProgressStore } from './localProgressStore';
import type { OnboardingFlowGraph } from './models/onboardingFlowGraph';
import { defaultRequestPermission } from './permissions';
import type { PermissionRequestFn } from './permissions';
import { assembleShell } from './shellAssembler';

export type { PermissionRequestFn };

// The track events the platform script sends that are reported as onboarding
// events. Any other track event reaches only the host's onEvent callback
const REPORTED_EVENTS = new Set([
  'screen_viewed',
  'action_tapped',
  'flow_completed',
  'flow_dismissed',
]);

function sameValues(a: string[] | undefined, b: string[] | undefined): boolean {
  if (a == null || b == null) return a === b;
  return a.length === b.length && a.every((value, i) => value === b[i]);
}

export type FlowNavigationDecision = 'prevent' | 'navigate';

export type EventCallback = (
  event: string,
  screenId: string,
  answers: Record<string, string[]>
) => Promise<void>;
export type PermissionCallback = (permission: string) => Promise<void>;
export type OpenUrlCallback = (url: string) => Promise<void>;
export type PaywallCallback = (paywallId: string) => Promise<void>;
export type NativeOperationCallback = (
  operation: string,
  params: Record<string, string>
) => Promise<Record<string, string>>;
export type ResolveRequestFn = (
  requestId: string,
  response: Record<string, string>
) => Promise<void>;

// Owns everything native does in the flow-runtime split: assembling the
// shell, intercepting coproduct-action: navigation, persisting progress
// before the host callback fires, and dispatching native-capability
// actions. Deliberately does not construct or hold a WebView instance
// itself, so this logic stays unit-testable without a real WebView.
// Mirrors sdks/flutter/coproduct/lib/src/onboarding/flow_runtime.dart.
export class FlowRuntime {
  private readonly client: CoproductClient;
  private readonly progressStore: LocalProgressStore;
  private readonly flowId?: string;
  private readonly flowVersion?: number;
  private readonly onEvent?: EventCallback;
  private readonly onRequestPermission?: PermissionCallback;
  private readonly onOpenUrl?: OpenUrlCallback;
  private readonly onShowPaywall?: PaywallCallback;
  private readonly onNativeOperation?: NativeOperationCallback;
  private readonly requestPermissionFn: PermissionRequestFn;
  private resolveRequestFn?: ResolveRequestFn;
  private readonly analytics?: GuardedFlowAnalytics;
  private readonly sessionId?: string;
  private reportedFlowId?: string;
  private started = false;
  private screenHtml = new Map<string, string>();
  // The values last reported for each question, so an answer is reported once
  // and again only when the user changes it
  private readonly reportedAnswers = new Map<string, string[]>();
  // Whether the flow document's version was noted. The core records an answer
  // only when it knows the flow version
  private versionNoted = false;
  // Answers handed over before the version was noted, by question, with the
  // screen they were given on. They stay pending, so the first event after the
  // version is noted reports them again
  private readonly pendingAnswers = new Map<
    string,
    { screenId: string; values: string[] }
  >();
  // The screen the user is on, from the latest screen_viewed
  private currentScreenId = '';

  constructor(args: {
    client: CoproductClient;
    progressStore: LocalProgressStore;
    flowId?: string;
    flowVersion?: number;
    onEvent?: EventCallback;
    onRequestPermission?: PermissionCallback;
    onOpenUrl?: OpenUrlCallback;
    onShowPaywall?: PaywallCallback;
    onNativeOperation?: NativeOperationCallback;
    requestPermission?: PermissionRequestFn;
    /** Where the flow session's events go. Undefined records nothing. */
    analytics?: FlowAnalytics;
  }) {
    this.client = args.client;
    this.progressStore = args.progressStore;
    this.flowId = args.flowId;
    this.flowVersion = args.flowVersion;
    this.onEvent = args.onEvent;
    this.onRequestPermission = args.onRequestPermission;
    this.onOpenUrl = args.onOpenUrl;
    this.onShowPaywall = args.onShowPaywall;
    this.onNativeOperation = args.onNativeOperation;
    this.requestPermissionFn =
      args.requestPermission ?? defaultRequestPermission;
    if (args.analytics != null) {
      this.analytics = new GuardedFlowAnalytics(args.analytics);
      this.sessionId = this.analytics.beginSession();
    }
  }

  // Wired by CoproductOnboardingFlow once its WebView ref exists, so this
  // class never has to import react-native-webview or hold a ref itself.
  attachResolver(resolveRequest: ResolveRequestFn): void {
    this.resolveRequestFn = resolveRequest;
  }

  buildShellHtml(args: {
    graph: OnboardingFlowGraph;
    flowId: string;
    initialScreenId?: string;
    initialAnswers?: Record<string, string[]>;
    platformScriptJs?: string;
  }): string {
    const initialScreenId =
      args.initialScreenId != null && args.initialScreenId.length > 0
        ? args.initialScreenId
        : args.graph.startScreenId;
    this.reportedFlowId = args.flowId;
    // Noted on every load and before flow_started, so each event of the run
    // carries the version even when the snapshot does not list the flow
    const version = args.graph.version;
    if (version != null) {
      this.analytics?.noteFlowVersion(args.flowId, version);
      this.versionNoted = true;
    }
    if (!this.started) {
      this.started = true;
      // A resumed flow restores answers an earlier run already reported
      for (const [key, values] of Object.entries(args.initialAnswers ?? {})) {
        this.reportedAnswers.set(key, values);
      }
      this.currentScreenId = initialScreenId;
      this.report('flow_started');
    }
    this.screenHtml = new Map(args.graph.screens.map((s) => [s.id, s.html]));
    return assembleShell({
      graph: args.graph,
      sdkContextAttributes: this.client.sdkContextAttributes,
      sdkContextSegmentKeys: this.client.sdkContextSegmentKeys,
      initialAnswers: args.initialAnswers ?? {},
      initialScreenId,
      platformScriptJs: args.platformScriptJs ?? '',
    });
  }

  async handleNavigationRequest(url: string): Promise<FlowNavigationDecision> {
    const action = parseCoproductAction(url);
    if (action == null) return 'navigate';

    switch (action.type) {
      case 'track':
        if (this.flowId != null && this.flowVersion != null) {
          await this.progressStore.save({
            flowId: this.flowId,
            version: this.flowVersion,
            screenId: action.screenId,
            answers: action.answers,
          });
        }
        // Answers first, so the flush that follows the event sends them too
        if (REPORTED_EVENTS.has(action.event)) {
          this.reportNewAnswers(action);
          this.report(action.event, action.screenId);
        }
        await this.onEvent?.(action.event, action.screenId, action.answers);
        break;
      case 'requestPermission':
        await this.onRequestPermission?.(action.permission);
        break;
      case 'openUrl':
        await this.onOpenUrl?.(action.url);
        break;
      case 'showPaywall':
        // Noted before the host shows the paywall, so its impression records
        // that the user reached it from onboarding
        this.analytics?.notePaywallRequested(action.paywallId);
        await this.onShowPaywall?.(action.paywallId);
        break;
      case 'request':
        // Deliberately not awaited: the decision below must return
        // immediately without waiting for a slow native operation or
        // permission prompt to resolve, matching Dart's unawaited(...).
        // eslint-disable-next-line no-void
        void this.handleRequestAction(action);
        break;
      case 'dismiss':
      case 'complete':
        // dismiss/complete are reported via the track action that precedes
        // them (flow_dismissed / flow_completed) -- nothing further to do here
        break;
    }

    return 'prevent';
  }

  // Reports the flow and the screen only. The user's answers never reach track
  private report(eventType: string, screenId?: string): void {
    const analytics = this.analytics;
    const sessionId = this.sessionId;
    const flowId = this.reportedFlowId;
    if (analytics == null || sessionId == null || flowId == null) return;
    analytics.track({ eventType, sessionId, flowId, screenId });
    analytics.flush();
  }

  // Every track event carries the whole flow's answers so far. The script
  // reports a tap and the next screen_viewed in one go, and the WebView can
  // deliver only the last of the two, so any of the four events can be the
  // first to carry a new answer. Each event reports only the questions whose
  // values changed since the last report, for the screen they were answered
  // on: the tapped screen, the screen the user just left, or the screen the
  // flow ends on
  private reportNewAnswers(
    action: Extract<CoproductAction, { type: 'track' }>
  ): void {
    let answeredOn: string;
    if (action.event === 'screen_viewed') {
      answeredOn =
        this.currentScreenId === '' ? action.screenId : this.currentScreenId;
      this.currentScreenId = action.screenId;
    } else if (action.event === 'action_tapped' || action.screenId !== '') {
      answeredOn = action.screenId;
    } else {
      answeredOn = this.currentScreenId;
    }

    if (this.versionNoted) this.reportPendingAnswers();

    const changed: Record<string, string[]> = {};
    for (const [key, values] of Object.entries(action.answers)) {
      if (
        !sameValues(this.reportedAnswers.get(key), values) &&
        !sameValues(this.pendingAnswers.get(key)?.values, values)
      ) {
        changed[key] = values;
      }
    }
    const keys = Object.keys(changed);
    if (keys.length === 0) return;
    this.reportAnswers(answeredOn, changed);
    for (const key of keys) {
      const values = changed[key]!;
      if (this.versionNoted) {
        this.reportedAnswers.set(key, values);
      } else {
        this.pendingAnswers.set(key, { screenId: answeredOn, values });
      }
    }
  }

  // Reports the pending answers again, each for the screen it was given on,
  // now that the core knows the flow version
  private reportPendingAnswers(): void {
    if (this.pendingAnswers.size === 0) return;
    const byScreen = new Map<string, Record<string, string[]>>();
    for (const [key, pending] of this.pendingAnswers) {
      const group = byScreen.get(pending.screenId) ?? {};
      group[key] = pending.values;
      byScreen.set(pending.screenId, group);
    }
    this.pendingAnswers.clear();
    for (const [screenId, answers] of byScreen) {
      this.reportAnswers(screenId, answers);
      for (const [key, values] of Object.entries(answers)) {
        this.reportedAnswers.set(key, values);
      }
    }
  }

  // Answers travel only through trackAnswers, and the core keeps only the
  // values the screen's html authors as choice options
  private reportAnswers(
    screenId: string,
    answers: Record<string, string[]>
  ): void {
    const analytics = this.analytics;
    const flowId = this.reportedFlowId;
    const screenHtml = this.screenHtml.get(screenId);
    if (analytics == null || flowId == null || screenHtml == null) return;
    analytics.trackAnswers({ flowId, screenId, screenHtml, answers });
  }

  private async handleRequestAction(action: {
    operation: string;
    requestId: string;
    params: Record<string, string>;
  }): Promise<void> {
    const response = await this.computeRequestResponse(action);
    await this.resolveRequestFn?.(action.requestId, response);
  }

  private async computeRequestResponse(action: {
    operation: string;
    params: Record<string, string>;
  }): Promise<Record<string, string>> {
    if (action.operation === 'requestPermission') {
      try {
        return await this.requestPermissionFn(action.params.permission ?? '');
      } catch (error) {
        return { status: 'error', message: String(error) };
      }
    }
    const handler = this.onNativeOperation;
    if (handler == null) {
      return {
        status: 'error',
        message: `No handler registered for operation "${action.operation}"`,
      };
    }
    try {
      return await handler(action.operation, action.params);
    } catch (error) {
      return { status: 'error', message: String(error) };
    }
  }
}
