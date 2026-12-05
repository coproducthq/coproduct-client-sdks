import {
  AppState,
  type AppStateStatus,
  type NativeEventSubscription,
} from 'react-native';

/**
 * The user's answer to Apple's App Tracking Transparency prompt, reduced to
 * whether it lets analytics events leave the device. Android has no such
 * prompt and always reports 'allowed'.
 */
export type TrackingAuthorization = 'allowed' | 'refused';

export type AnalyticsConsentOptions = {
  hostEnabled: boolean;
  respectsTrackingAuthorization: boolean;
  /** Reads the current answer. Must never show the prompt. */
  readTracking: () => TrackingAuthorization;
};

/**
 * Decides whether analytics may be sent. Events go out only while the host
 * allows analytics and, when respectsTrackingAuthorization is set, the user
 * has not refused tracking. The decision reaches the core through the apply
 * callback, which turns collection off and drops queued events whenever it
 * turns false.
 */
export class AnalyticsConsent {
  private readonly respectsTrackingAuthorization: boolean;
  private readonly readTracking: () => TrackingAuthorization;
  private hostEnabled: boolean;
  private tracking: TrackingAuthorization;
  private applied: boolean;
  private apply: ((enabled: boolean) => void) | undefined;
  private subscription: NativeEventSubscription | undefined;
  private stopped = false;

  constructor(options: AnalyticsConsentOptions) {
    this.hostEnabled = options.hostEnabled;
    this.respectsTrackingAuthorization = options.respectsTrackingAuthorization;
    this.readTracking = options.readTracking;
    this.tracking = this.respectsTrackingAuthorization
      ? this.safeRead()
      : 'allowed';
    this.applied = this.isEnabled;
  }

  /** Whether analytics may be sent right now. The core starts with this value. */
  get isEnabled(): boolean {
    return this.hostEnabled && this.tracking === 'allowed';
  }

  /**
   * Hands decisions to apply from now on, and re-checks the tracking answer
   * each time the app becomes active. Closing Apple's prompt makes the app
   * active again, so a fresh answer takes effect at once.
   */
  start(apply: (enabled: boolean) => void): void {
    if (this.stopped || this.apply) return;
    this.apply = apply;
    if (this.respectsTrackingAuthorization) {
      this.subscription = AppState.addEventListener(
        'change',
        (state: AppStateStatus) => {
          if (state === 'active') this.refreshTracking();
        }
      );
    }
    // The answer may have changed between construction and start
    this.refreshTracking();
  }

  /** Records the host's own on or off choice. */
  setHostEnabled(enabled: boolean): void {
    this.hostEnabled = enabled;
    this.publish();
  }

  /** Reads the tracking answer again and passes on any change. */
  refreshTracking(): void {
    if (!this.respectsTrackingAuthorization) return;
    this.tracking = this.safeRead();
    this.publish();
  }

  stop(): void {
    this.stopped = true;
    this.apply = undefined;
    this.subscription?.remove();
    this.subscription = undefined;
  }

  // A native read that throws keeps the last answer, so a failure never turns
  // collection back on after a refusal
  private safeRead(): TrackingAuthorization {
    try {
      return this.readTracking() === 'refused' ? 'refused' : 'allowed';
    } catch (error) {
      console.warn('[coproduct] reading tracking authorization failed', error);
      return this.tracking ?? 'allowed';
    }
  }

  // Calls apply only when the decision changed, so a repeated foreground does
  // not touch the core
  private publish(): void {
    const effective = this.isEnabled;
    if (this.stopped || !this.apply || effective === this.applied) return;
    this.applied = effective;
    this.apply(effective);
  }
}
