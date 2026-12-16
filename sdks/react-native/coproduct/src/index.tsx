import installer from './NativeCoproduct';
import NativeCoproductStorage from './NativeCoproductStorage';
import {
  default as generatedCoproduct,
  initialize as nativeInitialize,
  InitError,
  ProviderState,
  type FfiConfig,
  type HostSecureStore,
  type HostTransport,
  type HttpRequest,
  type HttpResponse,
} from './generated/coproduct_ffi_uniffi';
import { CoproductClient } from './client';
import { HostTimer } from './hostTimer';
import { staticDeviceAttributes } from './deviceContext';
import { readSessionAttributes } from './sessionStore';
import { readUtmAttributes } from './utmStore';
import { readLocationAttributes, writeStoredLocation } from './locationStore';
import { LocationMonitor } from './locationMonitor';
import { requestLocationPermission } from './locationSource';
import { NetworkMonitor } from './networkMonitor';
import { FetchTransport } from './defaultTransport';
import { KeychainSecureStore } from './defaultSecureStore';
import {
  AnonymousIdCapturingSecureStore,
  setSharedAnonymousIdSource,
} from './anonymousId';
import { setSharedNativeClient } from './sharedNativeClient';
import { AnalyticsConsent } from './analyticsConsent';

export { CoproductClient } from './client';
export {
  LifecycleEvent,
  ProviderState,
} from './generated/coproduct_ffi_uniffi';
export type { AttributeValue } from './attributeValue';
export type { Cancellable } from './observation';
export type { HostSecureStore, HostTransport };

type GlobalWithCoproduct = typeof globalThis & {
  __coproductRustInstalled?: boolean;
  __coproductRustInitialized?: boolean;
};

const coproductGlobal = globalThis as GlobalWithCoproduct;

/**
 * What initialize rejects with when the app was built without this SDK's
 * native code, such as in Expo Go or in a React Native app that
 * was not rebuilt after installing the SDK.
 */
const NATIVE_MODULE_MISSING_MESSAGE =
  "[coproduct] The SDK's native module is not in this build. Coproduct runs " +
  'in a development or release build of your app, not in Expo Go or on the ' +
  'web. In an Expo app, run "npx expo prebuild" and build with ' +
  '"npx expo run:ios" or "npx expo run:android". In a React Native app, run ' +
  '"pod install" in ios/ and rebuild.';

// Installed at import so the generated bindings are ready before the first
// call. Without the native module the import still succeeds, and initialize
// rejects with NATIVE_MODULE_MISSING_MESSAGE instead, so an app whose build
// lacks the SDK renders with its flag fallbacks rather than crashing at launch
if (installer != null && !coproductGlobal.__coproductRustInstalled) {
  installer.installRustCrate();
  coproductGlobal.__coproductRustInstalled = true;
}

if (
  coproductGlobal.__coproductRustInstalled &&
  !coproductGlobal.__coproductRustInitialized
) {
  generatedCoproduct.initialize();
  coproductGlobal.__coproductRustInitialized = true;
}

export async function uniffiInitAsync(): Promise<void> {
  // Native RN does synchronous module installation; this keeps parity with
  // UBRN's async web entrypoint and lets examples await a common hook.
}

function emptyJsonBody(): ArrayBuffer {
  const body = new ArrayBuffer(2);
  const bytes = new Uint8Array(body);
  bytes[0] = 123;
  bytes[1] = 125;
  return body;
}

// Validation transport used only by tests and examples that opt in
// explicitly via CoproductInitializeOptions.transport; no longer the
// implicit production default (see FetchTransport).
export class MockTransport implements HostTransport {
  requestCount = 0;
  lastRequest: HttpRequest | null = null;

  get completedHandshake(): boolean {
    return this.requestCount > 0;
  }

  async request(req: HttpRequest): Promise<HttpResponse> {
    this.requestCount += 1;
    this.lastRequest = req;

    return {
      status: 200,
      body: emptyJsonBody(),
      headers: [{ name: 'content-type', value: 'application/json' }],
    };
  }
}

// Validation secure store used only by tests and examples that opt in
// explicitly via CoproductInitializeOptions.secureStore; no longer the
// implicit production default (see KeychainSecureStore).
export class MockSecureStore implements HostSecureStore {
  readCount = 0;
  writeCount = 0;

  private values = new Map<string, string>();

  get completedHandshake(): boolean {
    return (
      this.writeCount > 0 &&
      this.readCount > 0 &&
      this.values.get('scaffold-handshake-id') === 'ok'
    );
  }

  async read(key: string): Promise<string | undefined> {
    this.readCount += 1;
    return this.values.get(key);
  }

  async write(key: string, value: string): Promise<void> {
    this.writeCount += 1;
    this.values.set(key, value);
  }
}

export const mockTransport = new MockTransport();
export const mockSecureStore = new MockSecureStore();

export type CoproductInitializeOptions = {
  transport?: HostTransport;
  secureStore?: HostSecureStore;
  pollIntervalSecs?: number;
  startupTimeoutSecs?: number;
  anonymousId?: string;
  endpoint?: string;
  /**
   * Base URL of the Coproduct API, used when identify tells the server which
   * user id this install's anonymous id belongs to. Defaults to
   * https://api.coproduct.app.
   */
  apiBaseUrl?: string;
  pollOnForeground?: boolean;
  /**
   * Send onboarding and paywall analytics events. Defaults to true. Turn it
   * off at runtime with CoproductClient.setAnalyticsEnabled. While it is off
   * the SDK keeps no events and makes no analytics request.
   */
  analyticsEnabled?: boolean;
  /**
   * Stop analytics events while the user has refused tracking in Apple's App
   * Tracking Transparency prompt, or tracking is restricted on the device.
   * Defaults to true. The SDK reads the answer and never shows the prompt. An
   * unanswered prompt does not stop events, and a new answer takes effect
   * when the app becomes active again. Has no effect on Android.
   */
  respectsTrackingAuthorization?: boolean;
  // Per-request timeout applied by the default FetchTransport. Ignored when
  // a caller supplies their own `transport`. Mirrors iOS's
  // CoproductConfig.requestTimeout (Task 9's "Interfaces" note anticipates
  // this field; this is where it's actually added).
  requestTimeoutMs?: number;
};

// A shutdown() racing an in-flight initialize() rejects that initialize()
// call with this error, rather than silently resurrecting a torn-down
// instance, matching iOS's CoproductError.cancelledByShutdown.
export class CoproductCancelledError extends Error {
  constructor() {
    super('[coproduct] initialize cancelled by shutdown');
  }
}

// User agent identifying this platform wrapper to the Coproduct backend.
const USER_AGENT = 'coproduct-rn/1.5.0'; // x-release-please-version

type Stored = {
  sdkKey: string;
  client: CoproductClient;
  timer: HostTimer;
  networkMonitor: NetworkMonitor;
  locationMonitor: LocationMonitor;
  consent: AnalyticsConsent;
};

let stored: Stored | null = null;
let inFlight: Promise<CoproductClient> | null = null;
let inFlightKey: string | null = null;
// Bumped by every shutdown. An initialize captures the generation it was
// claimed under, so a completion whose generation no longer matches knows a
// shutdown intervened and must not store or resurrect the instance.
let generation = 0;

export class Coproduct {
  static async initialize(
    sdkKey: string,
    options: CoproductInitializeOptions = {}
  ): Promise<CoproductClient> {
    if (stored) {
      if (stored.sdkKey !== sdkKey) {
        console.warn(
          '[coproduct] initialize called with different sdkKey; returning existing instance'
        );
      }
      return stored.client;
    }
    if (inFlight) {
      if (inFlightKey !== sdkKey) {
        console.warn(
          '[coproduct] initialize called with a different sdkKey while initialization is in progress; joining the in-flight initialize'
        );
      }
      return inFlight;
    }

    const claimedGeneration = generation;
    inFlightKey = sdkKey;
    const task = runInitialize(sdkKey, options, claimedGeneration);
    inFlight = task;
    try {
      return await task;
    } finally {
      if (generation === claimedGeneration) {
        inFlight = null;
        inFlightKey = null;
      }
    }
  }

  static async shutdown(): Promise<void> {
    generation += 1;
    const current = stored;
    stored = null;
    inFlight = null;
    inFlightKey = null;
    setSharedAnonymousIdSource(undefined);
    setSharedNativeClient(undefined);
    if (!current) return;

    current.timer.stop();
    current.consent.stop();
    current.networkMonitor.stop();
    current.locationMonitor.stop();
    await current.client.shutdown();
  }

  /**
   * Turn on GPS geo-fence targeting. Requests OS location permission (the first
   * and only prompt), then starts a foreground refresh loop at the default
   * 2-minute cadence, publishing `device_location` so geo-fence rules evaluate
   * live. Opt-in: nothing happens until the host calls this. Returns whether
   * permission was granted. Requires `initialize` to have completed.
   */
  static async enableLocation(): Promise<boolean> {
    const current = stored;
    if (!current) {
      console.warn('[coproduct] enableLocation called before initialize');
      return false;
    }
    const granted = await requestLocationPermission();
    if (!granted) return false;
    current.locationMonitor.enable();
    return true;
  }

  /**
   * Set the foreground refresh interval in milliseconds, enabling location if it
   * was not already. `0` takes a single fix without a repeating loop; values
   * below a 30-second floor are clamped. Returns whether permission was granted.
   */
  static async setLocationUpdateInterval(ms: number): Promise<boolean> {
    const current = stored;
    if (!current) {
      console.warn(
        '[coproduct] setLocationUpdateInterval called before initialize'
      );
      return false;
    }
    const granted = await requestLocationPermission();
    if (!granted) return false;
    current.locationMonitor.setIntervalMs(ms);
    return true;
  }

  /**
   * Read one GPS fix on demand and publish it. A no-op until location has been
   * enabled. Useful when the host wants a fresh position at a specific moment,
   * such as a screen the user just opened.
   */
  static async refreshLocation(): Promise<void> {
    const current = stored;
    if (!current) return;
    await current.locationMonitor.refreshNow();
  }
}

export default Coproduct;

async function runInitialize(
  sdkKey: string,
  options: CoproductInitializeOptions,
  claimedGeneration: number
): Promise<CoproductClient> {
  if (
    installer == null ||
    NativeCoproductStorage == null ||
    !coproductGlobal.__coproductRustInitialized
  ) {
    throw new Error(NATIVE_MODULE_MISSING_MESSAGE);
  }
  // The cache directory is platform-sandboxed and computed automatically.
  // Developers do not pick cache locations, so no override is exposed.
  const cacheDir = NativeCoproductStorage.cachesDirectoryPath();
  const transport =
    options.transport ?? new FetchTransport(options.requestTimeoutMs);
  // Wrapped so the anonymous id the core reads or writes is visible to JS;
  // the core has no getter for it.
  const secureStore = new AnonymousIdCapturingSecureStore(
    options.secureStore ?? new KeychainSecureStore()
  );
  const anonymousId = () => secureStore.anonymousId;
  const pollIntervalSecs = options.pollIntervalSecs ?? 60;
  const startupTimeoutSecs = options.startupTimeoutSecs ?? 3;
  const pollOnForeground = options.pollOnForeground ?? true;
  // The core starts with the combined decision, so a launch after the user
  // refused tracking never sends the events a previous launch left queued
  const storage = NativeCoproductStorage;
  const consent = new AnalyticsConsent({
    hostEnabled: options.analyticsEnabled ?? true,
    respectsTrackingAuthorization:
      options.respectsTrackingAuthorization ?? true,
    readTracking: () =>
      storage.trackingAuthorization() === 'refused' ? 'refused' : 'allowed',
  });

  const config: FfiConfig = {
    pollIntervalSecs: BigInt(pollIntervalSecs),
    startupTimeoutSecs: BigInt(startupTimeoutSecs),
    anonymousId: options.anonymousId,
    endpoint: options.endpoint,
    pollOnForeground,
    analyticsEnabled: consent.isEnabled,
  };

  const nativeClient = await nativeInitialize(
    sdkKey,
    USER_AGENT,
    cacheDir,
    config,
    transport,
    secureStore
  ).catch((error: unknown) => {
    throw withReason(error);
  });
  const client = new CoproductClient(
    nativeClient,
    {
      anonymousId,
      sdkKey,
      apiBaseUrl: options.apiBaseUrl,
    },
    consent
  );

  const sessionAttributes = await readSessionAttributes();
  const utmAttributes = await readUtmAttributes();
  // A stored fix seeds device_location so a geo-fence can evaluate from the last
  // known position at launch. Live acquisition starts only when the host enables
  // location, never at initialize, so no permission prompt appears here.
  const locationAttributes = await readLocationAttributes();
  await client.setAutoPopulatedAttributes({
    ...staticDeviceAttributes(),
    ...sessionAttributes,
    ...utmAttributes,
    ...locationAttributes,
  });

  const timer = new HostTimer({
    intervalSecs: pollIntervalSecs,
    // The core drops the interval to 2s while the held snapshot belongs to a
    // development or staging environment.
    currentIntervalSecs: () =>
      Number(nativeClient.effectivePollIntervalSecs(BigInt(pollIntervalSecs))),
    pollOnForeground,
    poll: async () => {
      const outcome = await client.pollNow();
      // Flag read and identify events have no screen of their own to send
      // them, so each poll also sends the events that are due. The send is
      // not awaited, so a slow one never delays a poll
      try {
        nativeClient.flushEvents().catch(() => {});
      } catch {
        // A send that could not start leaves the events for the next poll
      }
      return outcome;
    },
  });

  const networkMonitor = new NetworkMonitor((networkType) => {
    client
      .setAutoPopulatedAttributes({ network_type: networkType })
      .catch((error) => {
        console.error('[coproduct] failed to publish network_type', error);
      });
  });

  // Constructed but NOT enabled: location is opt-in. Each fix publishes
  // device_location (so a geo-fence re-evaluates through the observer fanout) and
  // persists for the next launch's seed.
  const locationMonitor = new LocationMonitor({
    onFix: ([lat, lng]) => {
      client
        .setAutoPopulatedAttributes({ device_location: [lat, lng] })
        .catch((error) => {
          console.error('[coproduct] failed to publish device_location', error);
        });
      writeStoredLocation(lat, lng).catch(() => {});
    },
  });

  // A shutdown that ran during the construct above must not resurrect this
  // instance: tear the orphan down and report the cancellation so the caller
  // never sees initialize succeed against a torn-down SDK.
  if (generation !== claimedGeneration) {
    await client.shutdown();
    throw new CoproductCancelledError();
  }

  stored = {
    sdkKey,
    client,
    timer,
    networkMonitor,
    locationMonitor,
    consent,
  };
  setSharedAnonymousIdSource(anonymousId);
  setSharedNativeClient(nativeClient);
  consent.start((enabled) => client.applyAnalyticsEnabled(enabled));
  timer.start();
  networkMonitor.start();

  await waitForFirstPoll(client, startupTimeoutSecs, claimedGeneration);

  if (generation !== claimedGeneration) {
    throw new CoproductCancelledError();
  }
  return client;
}

// A generated error's message names only its variant, such as
// InitError.MalformedSdkKey, and keeps any detail in inner.reason. Appending
// the detail to the message shows it wherever the error is logged. The error
// itself is rethrown unchanged otherwise, so its tag, inner, and the generated
// instanceOf checks keep working
function withReason(error: unknown): unknown {
  if (!(error instanceof Error)) return error;
  const reason = (error as { inner?: { reason?: unknown } }).inner?.reason;
  const detail =
    typeof reason === 'string'
      ? reason
      : InitError.InvalidKeyType.instanceOf(error)
        ? 'expected a Coproduct mobile SDK key (cpk_mob_)'
        : undefined;
  if (detail) error.message = `${error.message}: ${detail}`;
  return error;
}

// Waits up to startupTimeoutSecs for the first poll to move the provider off
// NotReady, so a fast network resolves initialize as ready while a slow or
// unreachable one still returns within the deadline. Reads served during and
// after the wait fall back to cache or developer defaults.
async function waitForFirstPoll(
  client: CoproductClient,
  startupTimeoutSecs: number,
  claimedGeneration: number
): Promise<void> {
  if (startupTimeoutSecs <= 0) return;
  const deadline = Date.now() + startupTimeoutSecs * 1000;
  while (client.state === ProviderState.NotReady && Date.now() < deadline) {
    if (generation !== claimedGeneration) return;
    await new Promise((resolve) => setTimeout(resolve, 25));
  }
}
