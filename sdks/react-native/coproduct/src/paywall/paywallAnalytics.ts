import type {
  CoproductClientLike,
  PaywallEventDetail as NativePaywallEventDetail,
  PaywallPresentation as NativePaywallPresentation,
} from '../generated/coproduct_ffi_uniffi';
import { sharedNativeClient } from '../sharedNativeClient';

// The seams the paywall and onboarding runtimes report analytics through. The
// runtimes import only this module's types and guarded wrappers, so a runtime
// under test never loads the native library.

/**
 * A paywall shown to the user, kept for the life of the view. The tags also
 * ride on the purchase request.
 */
export interface PaywallPresentation {
  presentationId: string;
  paywallId: string;
  paywallVersion: number;
  placementFlag?: string;
  variationKey: string;
  experimentId?: string;
  entrySource: string;
}

/** What one paywall event adds to the presentation it belongs to. */
export interface PaywallEventDetail {
  actionId?: string;
  packageKey?: string;
  productId?: string;
  transactionId?: string;
  purchaseResult?: string;
  durationMs?: number;
}

/**
 * The paywall view a purchase came from, sent with the purchase so revenue
 * can be credited to the variation the user saw.
 */
export interface PurchaseAttribution {
  paywallId: string;
  paywallVersion: number;
  presentationId: string;
  variationKey: string;
  experimentId?: string;
}

/**
 * What a paywall session reports to. A seam so PaywallRuntime stays
 * unit-testable against a fake. Methods may throw, and the runtime reaches
 * them through GuardedPaywallAnalytics, so a failure never reaches the host.
 */
export interface PaywallAnalytics {
  /**
   * Records the paywall impression and returns the presentation later events
   * carry, or undefined when nothing is recorded.
   */
  beginPresentation(args: {
    paywallId: string;
    paywallVersion: number;
    placementFlag?: string;
  }): PaywallPresentation | undefined;

  /** Records eventType on presentation. */
  track(
    presentation: PaywallPresentation,
    eventType: string,
    detail: PaywallEventDetail
  ): void;

  /** Sends buffered events in the background. */
  flush(): void;
}

/**
 * What an onboarding flow session reports to. A seam so FlowRuntime stays
 * unit-testable against a fake. Methods may throw, and the runtime reaches
 * them through GuardedFlowAnalytics, so a failure never reaches the host.
 */
export interface FlowAnalytics {
  /** Starts a flow session and returns its id, or undefined when nothing is recorded. */
  beginSession(): string | undefined;

  /** Records eventType for the session. Never carries the user's answers. */
  track(args: {
    eventType: string;
    sessionId: string;
    flowId?: string;
    screenId?: string;
  }): void;

  /**
   * Notes the version read from flowId's own document, so the flow's events
   * carry it when the snapshot does not list the flow.
   */
  noteFlowVersion(flowId: string, version: number): void;

  /**
   * Notes that the flow asked to show paywallId, so the paywall's events
   * record that the user reached it from onboarding.
   */
  notePaywallRequested(paywallId: string): void;

  /**
   * Notes that the flow was read from the placement flag flagKey, so the
   * variation it served is logged as an assignment and carried on answers.
   */
  notePlacementRead(flagKey: string): void;

  /**
   * Records the choices the user selected on a screen. Only values that
   * screenHtml authors as choice options are sent, and never with an
   * identity.
   */
  trackAnswers(args: {
    flowId: string;
    screenId: string;
    screenHtml: string;
    answers: Record<string, string[]>;
  }): void;

  /** Sends buffered events in the background. */
  flush(): void;
}

function logIgnored(call: string, error: unknown): void {
  try {
    console.warn(`[coproduct] analytics ${call} failed and was ignored`, error);
  } catch {
    // Logging must never be the thing that throws into the host
  }
}

type ErrorSink = (call: string, error: unknown) => void;

// Runs body and returns its result, or fallback after logging once when it
// throws
function guarded<T>(
  onError: ErrorSink | undefined,
  call: string,
  fallback: T,
  body: () => T
): T {
  try {
    return body();
  } catch (error) {
    try {
      (onError ?? logIgnored)(call, error);
    } catch {
      // A failing error sink must not reach the host either
    }
    return fallback;
  }
}

/**
 * A paywall analytics seam that swallows every failure of its inner seam. A
 * failed impression yields no presentation, and every other call becomes a
 * no-op.
 */
export class GuardedPaywallAnalytics {
  constructor(
    private readonly inner: PaywallAnalytics,
    private readonly onError?: ErrorSink
  ) {}

  /** See PaywallAnalytics.beginPresentation. */
  beginPresentation(args: {
    paywallId: string;
    paywallVersion: number;
    placementFlag?: string;
  }): PaywallPresentation | undefined {
    return guarded(this.onError, 'beginPresentation', undefined, () =>
      this.inner.beginPresentation(args)
    );
  }

  /** See PaywallAnalytics.track. */
  track(
    presentation: PaywallPresentation,
    eventType: string,
    detail: PaywallEventDetail
  ): void {
    guarded(this.onError, 'track', undefined, () =>
      this.inner.track(presentation, eventType, detail)
    );
  }

  /** See PaywallAnalytics.flush. */
  flush(): void {
    guarded(this.onError, 'flush', undefined, () => this.inner.flush());
  }
}

/**
 * A flow analytics seam that swallows every failure of its inner seam. A
 * failed session yields no session id, and every other call becomes a no-op.
 */
export class GuardedFlowAnalytics {
  constructor(
    private readonly inner: FlowAnalytics,
    private readonly onError?: ErrorSink
  ) {}

  /** See FlowAnalytics.beginSession. */
  beginSession(): string | undefined {
    return guarded(this.onError, 'beginSession', undefined, () =>
      this.inner.beginSession()
    );
  }

  /** See FlowAnalytics.track. */
  track(args: {
    eventType: string;
    sessionId: string;
    flowId?: string;
    screenId?: string;
  }): void {
    guarded(this.onError, 'track', undefined, () => this.inner.track(args));
  }

  /** See FlowAnalytics.noteFlowVersion. */
  noteFlowVersion(flowId: string, version: number): void {
    guarded(this.onError, 'noteFlowVersion', undefined, () =>
      this.inner.noteFlowVersion(flowId, version)
    );
  }

  /** See FlowAnalytics.notePaywallRequested. */
  notePaywallRequested(paywallId: string): void {
    guarded(this.onError, 'notePaywallRequested', undefined, () =>
      this.inner.notePaywallRequested(paywallId)
    );
  }

  /** See FlowAnalytics.notePlacementRead. */
  notePlacementRead(flagKey: string): void {
    guarded(this.onError, 'notePlacementRead', undefined, () =>
      this.inner.notePlacementRead(flagKey)
    );
  }

  /** See FlowAnalytics.trackAnswers. */
  trackAnswers(args: {
    flowId: string;
    screenId: string;
    screenHtml: string;
    answers: Record<string, string[]>;
  }): void {
    guarded(this.onError, 'trackAnswers', undefined, () =>
      this.inner.trackAnswers(args)
    );
  }

  /** See FlowAnalytics.flush. */
  flush(): void {
    guarded(this.onError, 'flush', undefined, () => this.inner.flush());
  }
}

// The core owns the upload, so a failed flush leaves the events buffered for
// the next one. The returned promise is not awaited, and its rejection is
// logged and dropped
function flushInBackground(client: CoproductClientLike): void {
  client.flushEvents().catch((error: unknown) => logIgnored('flush', error));
}

const UINT32_MAX = 4294967295;
const INT32_MAX = 2147483647;
const INT32_MIN = -2147483648;

// Clamps a version to the signed 32-bit range the native bridge accepts, so
// an out-of-range value reaches the core clamped instead of throwing
function clampInt32(value: number): number {
  return Math.min(Math.max(Math.trunc(value), INT32_MIN), INT32_MAX);
}

/**
 * The paywall analytics seam backed by the shared Rust core, reached through
 * the shared client. Every call is a no-op until Coproduct.initialize has
 * completed.
 */
export class FfiPaywallAnalytics implements PaywallAnalytics {
  constructor(
    private readonly clientSource: () =>
      | CoproductClientLike
      | undefined = sharedNativeClient
  ) {}

  beginPresentation(args: {
    paywallId: string;
    paywallVersion: number;
    placementFlag?: string;
  }): PaywallPresentation | undefined {
    const client = this.clientSource();
    if (client == null) return undefined;
    const p = client.beginPaywallPresentation(
      args.paywallId,
      clampInt32(args.paywallVersion),
      args.placementFlag
    );
    return {
      presentationId: p.presentationId,
      paywallId: p.paywallId,
      paywallVersion: p.paywallVersion,
      placementFlag: p.placementFlag,
      variationKey: p.variationKey,
      experimentId: p.experimentId,
      entrySource: p.entrySource,
    };
  }

  track(
    presentation: PaywallPresentation,
    eventType: string,
    detail: PaywallEventDetail
  ): void {
    const client = this.clientSource();
    if (client == null) return;
    const nativePresentation: NativePaywallPresentation = { ...presentation };
    const nativeDetail: NativePaywallEventDetail = {
      actionId: detail.actionId,
      packageKey: detail.packageKey,
      productId: detail.productId,
      transactionId: detail.transactionId,
      purchaseResult: detail.purchaseResult,
      durationMs:
        detail.durationMs == null
          ? undefined
          : Math.min(Math.max(Math.round(detail.durationMs), 0), UINT32_MAX),
    };
    client.trackPaywallEvent(nativePresentation, eventType, nativeDetail);
  }

  flush(): void {
    const client = this.clientSource();
    if (client != null) flushInBackground(client);
  }
}

/**
 * The flow analytics seam backed by the shared Rust core, reached through the
 * shared client. Every call is a no-op until Coproduct.initialize has
 * completed.
 */
export class FfiFlowAnalytics implements FlowAnalytics {
  constructor(
    private readonly clientSource: () =>
      | CoproductClientLike
      | undefined = sharedNativeClient
  ) {}

  beginSession(): string | undefined {
    return this.clientSource()?.beginFlowSession();
  }

  track(args: {
    eventType: string;
    sessionId: string;
    flowId?: string;
    screenId?: string;
  }): void {
    this.clientSource()?.trackFlowEvent(
      args.eventType,
      args.sessionId,
      args.flowId,
      args.screenId
    );
  }

  noteFlowVersion(flowId: string, version: number): void {
    this.clientSource()?.noteFlowVersion(flowId, clampInt32(version));
  }

  notePaywallRequested(paywallId: string): void {
    this.clientSource()?.notePaywallRequested(paywallId);
  }

  notePlacementRead(flagKey: string): void {
    this.clientSource()?.notePlacementRead(flagKey);
  }

  trackAnswers(args: {
    flowId: string;
    screenId: string;
    screenHtml: string;
    answers: Record<string, string[]>;
  }): void {
    this.clientSource()?.trackFlowAnswers(
      args.flowId,
      args.screenId,
      args.screenHtml,
      new Map(Object.entries(args.answers))
    );
  }

  flush(): void {
    const client = this.clientSource();
    if (client != null) flushInBackground(client);
  }
}
