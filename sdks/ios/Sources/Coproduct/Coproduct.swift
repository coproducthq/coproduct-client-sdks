import Combine
import CoproductFFI
import Foundation

/// The Coproduct SDK. Every entry point is static: initialize once, then read
/// flags, identify users, and observe changes through this type.
public enum Coproduct {
    // MARK: - Initialize

    /// Initialize the SDK with the default configuration.
    ///
    /// Returns as soon as flags are available from the on-device cache, the
    /// first poll succeeds or fails, or `startupTimeout` elapses, whichever comes
    /// first. Polling then continues in the background, and reads serve cached
    /// values or the supplied defaults until flags arrive.
    ///
    /// Calling this a second time returns the existing instance, even with a
    /// different sdk key (a warning is logged); call ``shutdown()`` first to
    /// switch environments.
    ///
    /// - Throws: ``CoproductError`` for every launch failure: an out-of-range or
    ///   unrepresentable config value, a missing or malformed sdk key, or a
    ///   shutdown that races startup. A slow or unreachable first poll does not
    ///   throw.
    public static func initialize(sdkKey: String) async throws {
        _ = try await Instances.shared.initialize(sdkKey: sdkKey, config: CoproductConfig())
    }

    /// Initialize the SDK with a custom ``CoproductConfig``. See
    /// ``initialize(sdkKey:)`` for the readiness and error contract.
    public static func initialize(sdkKey: String, config: CoproductConfig) async throws {
        _ = try await Instances.shared.initialize(sdkKey: sdkKey, config: config)
    }

    // MARK: - Identity

    /// Identify the current user, optionally attaching targeting attributes.
    ///
    /// Fire-and-forget: it returns immediately and is applied in the background
    /// in call order. A failure is logged, not thrown. Called before
    /// ``initialize(sdkKey:)`` it logs and does nothing.
    ///
    /// - Parameters:
    ///   - userId: A stable identifier for the user.
    ///   - attributes: Targeting attributes to attach. Defaults to none.
    ///   - linkAnonymous: When `true`, the default, record the current anonymous
    ///     id in ``previousAnonymousId`` if none is recorded yet, and tell the
    ///     Coproduct API that ``anonymousId`` belongs to `userId` so purchases
    ///     and entitlements recorded against the anonymous id follow the user.
    ///     That request is best-effort and runs in the background: a failure is
    ///     logged and never affects identify, and it is skipped when the
    ///     anonymous id is unknown or equal to `userId`. When `false`, clear
    ///     ``previousAnonymousId`` and send nothing. Targeting uses `userId`
    ///     either way.
    public static func identify(
        userId: String,
        attributes: [String: AttributeValue] = [:],
        linkAnonymous: Bool = true
    ) {
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("identify")
            return
        }
        // Captured now so the link uses the instance this identify was called
        // against, even if a shutdown lands before the local identify applies
        let linker = Instances.shared.identityLinker()
        client.identify(userId: userId, attributes: attributes, linkAnonymous: linkAnonymous) {
            linker?.link(userId: userId, linkAnonymous: linkAnonymous)
        }
    }

    /// Turn analytics collection on or off at runtime. Turning it off discards
    /// buffered events and stops every analytics request. The SDK does not
    /// store the choice, so pass it in ``CoproductConfig/analyticsEnabled`` on
    /// each launch. Turning it on still sends nothing while the user refuses
    /// tracking, unless ``CoproductConfig/respectsTrackingAuthorization`` is
    /// false. A call before initialize logs and does nothing.
    public static func setAnalyticsEnabled(_ enabled: Bool) {
        guard let consent = Instances.shared.analyticsConsent() else {
            logIdentityBeforeInitialize("setAnalyticsEnabled")
            return
        }
        consent.setHostEnabled(enabled)
    }

    /// Clear the identified user and return to an anonymous identity.
    /// Fire-and-forget; a call before initialize logs and does nothing.
    public static func signOut() {
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("signOut")
            return
        }
        client.signOut()
    }

    /// Merge targeting attributes into the current context.
    /// Fire-and-forget; a call before initialize logs and does nothing.
    public static func updateAttributes(_ attributes: [String: AttributeValue]) {
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("updateAttributes")
            return
        }
        client.updateAttributes(attributes: attributes)
    }

    /// Remove targeting attributes by key from the current context.
    /// Fire-and-forget; a call before initialize logs and does nothing.
    public static func removeAttributes(_ keys: [String]) {
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("removeAttributes")
            return
        }
        client.removeAttributes(keys: keys)
    }

    /// Replace the targeting key and attributes for the current context.
    /// Fire-and-forget; a call before initialize logs and does nothing.
    public static func setContext(targetingKey: String, attributes: [String: AttributeValue] = [:]) {
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("setContext")
            return
        }
        client.setContext(targetingKey: targetingKey, attributes: attributes)
    }

    /// Capture UTM acquisition parameters from a URL for attribution.
    ///
    /// Parses `url` for `utm_source`, `utm_medium`, `utm_campaign`, `utm_term`,
    /// and `utm_content`. The first value ever captured per key is frozen as
    /// first-touch attribution on the bare key. Every capture also overwrites
    /// last-touch attribution on the `_last` variant of the key (for example
    /// `utm_source_last`). Call this with the launch URL or a deep link URL;
    /// a URL with none of these parameters leaves prior attribution untouched.
    /// The capture always persists, even before initialize, so a cold-start
    /// deep link is not lost. A call before initialize logs and defers applying
    /// the attributes to the client until the next initialize fold.
    public static func captureAttribution(url: String) {
        let attributes = UtmStore().capture(url: url)
        guard let client = Instances.shared.defaultInstance() else {
            logIdentityBeforeInitialize("captureAttribution")
            return
        }
        if !attributes.isEmpty {
            client.setAutoPopulated(attributes: attributes)
        }
    }

    /// The anonymous id recorded by the first linked identify since initialize or
    /// the last signOut, or `nil`. A later identify does not overwrite it, and
    /// signOut or an identify with `linkAnonymous: false` clears it. Held in
    /// memory only, and `nil` before initialize.
    public static var previousAnonymousId: String? {
        Instances.shared.defaultInstance().flatMap { $0.previousAnonymousId() }
    }

    /// This install's anonymous id: the id the SDK generates on first launch
    /// and persists in the secure store, or the `anonymousId` config override.
    /// Purchases and entitlements are keyed by it unless the app supplies its
    /// own id. `nil` before initialize, and `nil` when the secure store could
    /// not be read at launch, in which case the id in use is not known to the
    /// host.
    public static var anonymousId: String? {
        Instances.shared.anonymousId()
    }

    // The identity calls are fire-and-forget, so a call before initialize logs
    // and no-ops rather than trapping, matching the graceful reads. observe and
    // handler registration still require initialize because they return a live
    // handle the caller uses
    private static func logIdentityBeforeInitialize(_ method: String) {
        NSLog("[Coproduct] \(method) called before initialize; ignoring")
    }

    // MARK: - Evaluation getters

    // Reads never throw or trap. Before initialize, or when the SDK is not ready,
    // they return the supplied default, so a flag read never crashes the app

    /// Evaluate a boolean flag, returning `defaultValue` if the flag is missing,
    /// the wrong type, or the SDK is not ready.
    public static func getBool(_ key: String, default defaultValue: Bool) -> Bool {
        Instances.shared.defaultInstance()?.getBool(key: key, defaultValue: defaultValue) ?? defaultValue
    }

    /// Evaluate a string flag, returning `defaultValue` if the flag is missing,
    /// the wrong type, or the SDK is not ready.
    public static func getString(_ key: String, default defaultValue: String) -> String {
        Instances.shared.defaultInstance()?.getString(key: key, defaultValue: defaultValue) ?? defaultValue
    }

    /// Evaluate an integer flag, returning `defaultValue` if the flag is missing,
    /// the wrong type, or the SDK is not ready. Integers travel as the numeric
    /// flag type, so a fractional value is truncated toward zero.
    public static func getInt(_ key: String, default defaultValue: Int) -> Int {
        Int(Instances.shared.defaultInstance()?.getInt(key: key, defaultValue: Int64(defaultValue)) ?? Int64(defaultValue))
    }

    /// Evaluate a numeric flag, returning `defaultValue` if the flag is missing,
    /// the wrong type, or the SDK is not ready.
    public static func getNumber(_ key: String, default defaultValue: Double) -> Double {
        Instances.shared.defaultInstance()?.getNumber(key: key, defaultValue: defaultValue) ?? defaultValue
    }

    /// Evaluate a string-list flag, returning `defaultValue` if the flag is
    /// missing, the wrong type, or the SDK is not ready.
    public static func getStringList(_ key: String, default defaultValue: [String]) -> [String] {
        Instances.shared.defaultInstance()?.getStringList(key: key, defaultValue: defaultValue) ?? defaultValue
    }

    /// Evaluate a number-list flag, returning `defaultValue` if the flag is
    /// missing, the wrong type, or the SDK is not ready.
    public static func getNumberList(_ key: String, default defaultValue: [Double]) -> [Double] {
        Instances.shared.defaultInstance()?.getNumberList(key: key, defaultValue: defaultValue) ?? defaultValue
    }

    /// Evaluate a JSON flag and decode it into `T`, returning `defaultValue` if
    /// the flag is missing, cannot be decoded, or the SDK is not ready.
    public static func getJSON<T: Codable>(_ key: String, default defaultValue: T) -> T {
        guard let client = Instances.shared.defaultInstance() else { return defaultValue }
        let raw = client.getJson(key: key, defaultValueJson: encodeJSONDefault(defaultValue))
        let data = Data(raw.utf8)
        return (try? JSONDecoder().decode(T.self, from: data)) ?? defaultValue
    }

    // MARK: - Detail getters

    // Like the plain getters but return the resolved value plus its reason,
    // variant, and error code. Before initialize the details carry the supplied
    // default and a PROVIDER_NOT_READY error code

    /// Evaluate a boolean flag and return full ``FlagEvaluationDetails``.
    public static func getBoolDetails(_ key: String, default defaultValue: Bool) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .bool(defaultValue), flagKey: key)
        }
        return FlagEvaluationDetails(client.getBoolDetails(key: key, defaultValue: defaultValue))
    }

    /// Evaluate a string flag and return full ``FlagEvaluationDetails``.
    public static func getStringDetails(_ key: String, default defaultValue: String) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .string(defaultValue), flagKey: key)
        }
        return FlagEvaluationDetails(client.getStringDetails(key: key, defaultValue: defaultValue))
    }

    /// Evaluate an integer flag and return full ``FlagEvaluationDetails``.
    public static func getIntDetails(_ key: String, default defaultValue: Int) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .int(Int64(defaultValue)), flagKey: key)
        }
        return FlagEvaluationDetails(client.getIntDetails(key: key, defaultValue: Int64(defaultValue)))
    }

    /// Evaluate a numeric flag and return full ``FlagEvaluationDetails``.
    public static func getNumberDetails(_ key: String, default defaultValue: Double) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .number(defaultValue), flagKey: key)
        }
        return FlagEvaluationDetails(client.getNumberDetails(key: key, defaultValue: defaultValue))
    }

    /// Evaluate a string-list flag and return full ``FlagEvaluationDetails``.
    public static func getStringListDetails(_ key: String, default defaultValue: [String]) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .stringList(defaultValue), flagKey: key)
        }
        return FlagEvaluationDetails(client.getStringListDetails(key: key, defaultValue: defaultValue))
    }

    /// Evaluate a number-list flag and return full ``FlagEvaluationDetails``.
    public static func getNumberListDetails(_ key: String, default defaultValue: [Double]) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .numberList(defaultValue), flagKey: key)
        }
        return FlagEvaluationDetails(client.getNumberListDetails(key: key, defaultValue: defaultValue))
    }

    /// Evaluate a JSON flag and return full ``FlagEvaluationDetails``, with the
    /// value carried as its JSON-encoded string.
    public static func getJSONDetails<T: Codable>(_ key: String, default defaultValue: T) -> FlagEvaluationDetails {
        guard let client = Instances.shared.defaultInstance() else {
            return notReadyDetails(value: .json(encodeJSONDefault(defaultValue)), flagKey: key)
        }
        return FlagEvaluationDetails(client.getJsonDetails(key: key, defaultValueJson: encodeJSONDefault(defaultValue)))
    }

    // Details returned before initialize, carrying the supplied default plus
    // provider-not-ready metadata so a reader can tell the SDK was not ready
    private static func notReadyDetails(value: FlagDetailValue, flagKey: String) -> FlagEvaluationDetails {
        FlagEvaluationDetails(
            value: value,
            variant: nil,
            reason: "ERROR",
            errorCode: "PROVIDER_NOT_READY",
            errorMessage: "the SDK has not been initialized",
            flagKey: flagKey
        )
    }

    // MARK: - Observe

    // The observe surface backs the reactive wrappers (@CoproductFlag, the
    // Combine publisher, the async sequence). Unlike the getters it requires an
    // initialized instance and traps otherwise, because it returns a live
    // observation the caller subscribes to

    /// Observe a boolean flag. The observation holds the current value from the
    /// moment it is created and delivers later values in order. Changes that land
    /// close together may be coalesced to the latest. Requires an initialized
    /// instance.
    public static func observe(_ key: String, default defaultValue: Bool) -> FlagObservation<Bool> {
        Instances.shared.requireDefault().observeBool(key: key, defaultValue: defaultValue)
    }

    /// Observe a string flag. Requires an initialized instance.
    public static func observe(_ key: String, default defaultValue: String) -> FlagObservation<String> {
        Instances.shared.requireDefault().observeString(key: key, defaultValue: defaultValue)
    }

    /// Observe a numeric flag. Requires an initialized instance.
    public static func observe(_ key: String, default defaultValue: Double) -> FlagObservation<Double> {
        Instances.shared.requireDefault().observeNumber(key: key, defaultValue: defaultValue)
    }

    /// Observe an integer flag. Requires an initialized instance.
    public static func observe(_ key: String, default defaultValue: Int) -> FlagObservation<Int> {
        Instances.shared.requireDefault().observeInt(key: key, defaultValue: defaultValue)
    }

    /// Observe several keys at once as a ``FlagBundleObservation``. The current
    /// values are seeded at subscription time. Requires an initialized instance.
    public static func observe(keys: [String]) -> FlagBundleObservation {
        Instances.shared.requireDefault().observeMany(keys: keys)
    }

    // MARK: - Handlers / hooks

    /// Register a lifecycle handler. Retain the returned AnyCancellable for as
    /// long as the handler should stay active. Releasing it, or calling cancel,
    /// removes the handler. The result is not discardable because dropping it
    /// cancels the registration immediately, so the handler would never fire.
    ///
    /// Keep the handler fast. Handlers for an event fire serially, and identity
    /// mutations await their lifecycle events inline on the identity queue, so a
    /// slow handler delays every later identify, setContext, or signOut. Hop a
    /// queue for anything heavy rather than blocking in the handler
    public static func addHandler(
        event: LifecycleEvent,
        handler: @escaping @Sendable (LifecycleEvent) -> Void
    ) -> AnyCancellable {
        let wrapped = ClosureLifecycleHandler(closure: handler)
        let handle = Instances.shared.requireDefault().addHandler(event: event, handler: wrapped)
        return AnyCancellable { handle.cancel() }
    }

    /// Register an evaluation hook for a single stage. Retain the returned
    /// AnyCancellable for as long as the hook should stay active. Releasing it,
    /// or calling cancel, removes the hook. Not discardable for the same reason
    /// as addHandler: dropping the result cancels the hook immediately
    public static func addEvaluationHook(
        _ stage: EvaluationHookStage,
        handler: @escaping @Sendable (EvaluationHookContext) -> Void
    ) -> AnyCancellable {
        let wrapped = ClosureEvaluationHook(stage: stage, closure: handler)
        let handle = Instances.shared.requireDefault().addEvaluationHook(hook: wrapped)
        return AnyCancellable { handle.cancel() }
    }

    /// Set (or replace) the evaluation listener. Unlike addHandler/addEvaluationHook,
    /// there is only one evaluation listener slot: setting a new one replaces the
    /// previous one rather than stacking. The listener fires for every flag
    /// evaluation, after the evaluation hooks run. It fires synchronously, inline
    /// with the evaluation, so keep it cheap and non-blocking -- do not do
    /// expensive or blocking work directly in it
    public static func setEvaluationListener(
        _ onEvaluation: @escaping @Sendable (EvaluationEvent) -> Void
    ) {
        Instances.shared.requireDefault().setEvaluationListener(
            listener: ClosureEvaluationListener(closure: onEvaluation)
        )
    }

    // MARK: - State / snapshot / shutdown

    /// The current provider lifecycle state. Reports `.notReady` before initialize.
    public static var state: ProviderState {
        Instances.shared.defaultInstance()?.state() ?? .notReady
    }

    /// A diagnostic snapshot summary (version, flag count, environment). Before
    /// initialize this reports an empty snapshot with version 0; use ``state`` to
    /// tell not-ready apart from a genuinely loaded snapshot.
    public static var snapshot: CoproductSnapshot {
        Instances.shared.defaultInstance()?.snapshotView()
            ?? CoproductSnapshot(version: 0, flagCount: 0, environment: "")
    }

    /// Tear down the instance: stop polling, cancel handlers, hooks, the
    /// evaluation listener, and observations, and release the client. Existing
    /// `FlagObservation` and `FlagBundleObservation` objects keep their last
    /// value and stop updating. `@CoproductFlag` re-attaches if you initialize
    /// again. The on-disk snapshot cache is preserved for the next launch.
    public static func shutdown() async {
        await Instances.shared.shutdown()
    }
}

public enum EvaluationHookStage: Sendable, Equatable {
    case before
    case after
    case error
    case finally
}

/// Bridges a caller-supplied closure to the generated LifecycleHandler protocol.
/// UniFFI does not auto-bridge Swift closures to Rust traits, so this wrapper is needed
final class ClosureLifecycleHandler: LifecycleHandler, @unchecked Sendable {
    private let closure: @Sendable (LifecycleEvent) -> Void

    init(closure: @escaping @Sendable (LifecycleEvent) -> Void) {
        self.closure = closure
    }

    func onEvent(event: LifecycleEvent) async {
        closure(event)
    }
}

/// Bridges a stage plus closure to the generated EvaluationHook protocol.
/// The caller registers a hook for a single stage, and the wrapper dispatches
/// the closure only when the matching stage fires. The hook fires
/// synchronously around each typed getter
final class ClosureEvaluationHook: EvaluationHook, @unchecked Sendable {
    private let stage: EvaluationHookStage
    private let closure: @Sendable (EvaluationHookContext) -> Void

    init(stage: EvaluationHookStage, closure: @escaping @Sendable (EvaluationHookContext) -> Void) {
        self.stage = stage
        self.closure = closure
    }

    func onStage(stage: EvaluationStage, ctx: HookContext) {
        guard stage == bridge(self.stage) else { return }
        closure(EvaluationHookContext(ctx, stage: self.stage))
    }

    private func bridge(_ wrapper: EvaluationHookStage) -> EvaluationStage {
        switch wrapper {
        case .before: return .before
        case .after: return .after
        case .error: return .error
        case .finally: return .finally
        }
    }
}

/// Bridges a caller-supplied closure to the generated EvaluationListener protocol.
/// UniFFI does not auto-bridge Swift closures to Rust traits, so this wrapper is needed
final class ClosureEvaluationListener: EvaluationListener, @unchecked Sendable {
    private let closure: @Sendable (EvaluationEvent) -> Void

    init(closure: @escaping @Sendable (EvaluationEvent) -> Void) {
        self.closure = closure
    }

    func onEvaluation(event: EvaluationEvent) {
        closure(event)
    }
}

/// Safely convert a TimeInterval (seconds) to UInt64 seconds for FFI. Throws on
/// NaN, +/-Infinity, negatives, and values that do not fit in UInt64 as a
/// finite Double. The Rust core's validate_config then enforces business-range
/// checks on the safe value. This helper exists because UInt64(Double) traps on
/// the failure modes above instead of returning an optional
func safeUInt64Seconds(_ value: TimeInterval, field: String) throws -> UInt64 {
    guard value.isFinite, value >= 0,
          let truncated = UInt64(exactly: value.rounded(.towardZero)) else {
        throw CoproductError.invalidConfig(
            field: field,
            reason: "must be a finite non-negative number of seconds that fits in UInt64"
        )
    }
    return truncated
}

/// The single error family ``Coproduct/initialize(sdkKey:config:)`` throws. Every
/// launch failure funnels through this type, including failures the Rust core
/// detects after the FFI boundary, so a caller catches one Swift error rather
/// than a generated FFI type. Reads and fire-and-forget identity calls never throw.
public enum CoproductError: Error, Sendable {
    /// A configuration value is out of range or cannot be represented. Covers both
    /// wrapper guards (NaN, infinities, negatives, values that do not fit UInt64)
    /// and core range checks (for example a pollInterval below 30 or a
    /// startupTimeout below 1 second)
    case invalidConfig(field: String, reason: String)

    /// The sdk key is missing or is not a well-formed mobile key
    case invalidSdkKey(reason: String)

    /// shutdown was called while this initialize was still in flight, so the
    /// initialize was abandoned rather than resurrecting a torn-down instance.
    /// Callers may retry initialization
    case cancelledByShutdown

    /// A launch failure with no more specific case. The reason carries the
    /// underlying description. Present so a future core failure stays catchable as
    /// CoproductError rather than surfacing as a generated type
    case launchFailed(reason: String)
}

extension CoproductError {
    /// Fold any error thrown during initialize into the single public family. A
    /// CoproductError passes through, a core InitError maps to the matching case,
    /// and anything else becomes launchFailed
    static func from(_ error: Error) -> CoproductError {
        if let wrapper = error as? CoproductError { return wrapper }
        guard let initError = error as? InitError else {
            return .launchFailed(reason: String(describing: error))
        }
        switch initError {
        case .InvalidKeyType:
            // The rejected key may be a secret pasted by mistake, so the reason
            // is fixed and carries no part of it
            return .invalidSdkKey(reason: "expected a Coproduct mobile SDK key (cpk_mob_)")
        case let .MalformedSdkKey(reason):
            return .invalidSdkKey(reason: reason)
        case .MissingSdkKey:
            return .invalidSdkKey(reason: "the sdk key is empty")
        case let .InvalidConfig(field, reason):
            return .invalidConfig(field: field, reason: reason)
        case let .UnsupportedSchemaVersion(actual, supported):
            // A schema mismatch does not reach here: a too-old cached snapshot is
            // dropped at initialize (comes up not ready) and a live schema
            // mismatch moves the provider to a fatal state after
            // initialize returns. Mapped for exhaustiveness in case that changes
            return .launchFailed(
                reason: "snapshot schema version \(actual) is not supported (this SDK supports \(supported))"
            )
        @unknown default:
            return .launchFailed(reason: String(describing: initError))
        }
    }
}

/// Holds the single default client and serializes initialize and shutdown.
///
/// Concurrency contract. Every read and write of defaultInstance, inFlight, and
/// generation happens under lock. Two concurrent initialize calls dedup to a
/// single core init, and the owning task alone runs the post-init side effects
/// (timer, store, ready), so waiters just receive the same client. The whole
/// initialize, including those side effects, runs inside the claimed task and is
/// fenced by generation: a shutdown during initialize bumps the generation so a
/// late completion cannot resurrect the instance. The stored instance also
/// remembers the sdk key it was initialized with so a re-init with a different
/// key can warn without exporting the secret back over FFI
package final class Instances: @unchecked Sendable {
    package static let shared = Instances()
    private let lock = NSLock()

    /// A client paired with the sdk key it was initialized with. The key is
    /// kept in Swift only and never crosses FFI again. The host-driven polling
    /// timer and the network monitor are retained here so they live exactly as
    /// long as the instance and are cancelled when the instance shuts down. The
    /// location source is built on first use, so it starts nil
    private struct Stored {
        let client: CoproductFFI.CoproductClient
        let sdkKey: String
        let timer: HostTimer?
        let networkMonitor: NetworkMonitor?
        var locationSource: (any LocationSource)?
        let secureStore: AnonymousIdCapturingSecureStore
        let identityLinker: IdentityLinker
        let analyticsConsent: AnalyticsConsent
    }

    private var _defaultInstance: Stored?
    private var inFlight: Task<CoproductFFI.CoproductClient, Error>?

    // The sdk key of the in-flight initialize, kept so a concurrent initialize
    // that joins it can warn on a key mismatch, matching the post-init warning
    private var inFlightKey: String?

    // Bumped by every shutdown. An initialize captures the generation it was
    // claimed under, so a completion whose generation no longer matches knows a
    // shutdown intervened and must not store or resurrect the instance
    private var generation = 0

    func defaultInstance() -> CoproductFFI.CoproductClient? {
        lock.lock()
        defer { lock.unlock() }
        return _defaultInstance?.client
    }

    /// The live location source for the current instance, built on first use
    /// from the registered factory. Nil before initialize or when no location
    /// support is registered. Built under the instance lock so a concurrent
    /// shutdown either takes it with the instance and cancels it, or runs first
    /// and leaves nothing to build against
    package func locationSource() -> (any LocationSource)? {
        // Read the factory before taking the instance lock so the two locks
        // never nest
        guard let makeSource = LocationRegistry.registeredMakeSource() else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let stored = _defaultInstance else { return nil }
        if let existing = stored.locationSource { return existing }
        // Each fix publishes device_location so a geo-fence re-evaluates through
        // the observer fanout, and persists it for the next launch's seed. A weak
        // capture keeps the source from retaining a shut-down client. A
        // revocation deletes the saved fix so the next launch does not restore
        // it. The live attribute stays until relaunch because the core's
        // auto-populated layer has no removal path
        let source = makeSource(
            { [weak inner = stored.client] lat, lng in
                inner?.setAutoPopulated(attributes: ["device_location": .numberList([lat, lng])])
                LocationStore().write(lat: lat, lng: lng)
            },
            { LocationStore().clear() }
        )
        _defaultInstance?.locationSource = source
        return source
    }

    func anonymousId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return _defaultInstance?.secureStore.anonymousId
    }

    func analyticsConsent() -> AnalyticsConsent? {
        lock.lock()
        defer { lock.unlock() }
        return _defaultInstance?.analyticsConsent
    }

    func identityLinker() -> IdentityLinker? {
        lock.lock()
        defer { lock.unlock() }
        return _defaultInstance?.identityLinker
    }

    func requireDefault() -> CoproductFFI.CoproductClient {
        guard let inner = defaultInstance() else {
            fatalError("[Coproduct] Coproduct API called before initialize(sdkKey:). Call initialize first.")
        }
        return inner
    }

    func initialize(sdkKey: String, config: CoproductConfig) async throws -> CoproductFFI.CoproductClient {
        // Resolve under the lock in a synchronous helper: an existing instance or
        // the single claimed Task. Owner and waiters both just await that task,
        // which owns the full initialize, so the side effects run exactly once
        switch claimInit(sdkKey: sdkKey, config: config) {
        case let .existing(client):
            // Accepted behavior: a second caller that arrives after the instance
            // is stored returns immediately without repeating the readiness wait,
            // so two racing callers can see different freshness (one waited for
            // the first poll, this one did not). The instance genuinely exists,
            // and either caller can consult state or observe for readiness
            return client
        case let .pending(task):
            return try await task.value
        }
    }

    // The full initialize, run inside the claimed task so it executes once no
    // matter how many callers await it. Builds the client (fast, cache-backed),
    // installs it, starts the host timer whose first tick polls immediately, then
    // waits up to startupTimeout for that first poll to make the provider ready
    // before returning. It never throws on a slow poll: launch is bounded by
    // startupTimeout, and reads serve cache or defaults until the poll lands
    private func runInitialize(
        sdkKey: String,
        config: CoproductConfig,
        generation claimedGeneration: Int
    ) async throws -> CoproductFFI.CoproductClient {
        // Wrap whichever secure store is in use so the anonymous id the core
        // reads or writes through it is remembered for the anonymousId accessor
        let secureStore = AnonymousIdCapturingSecureStore(inner: config.secureStore ?? KeychainSecureStore())
        // The core starts with the combined decision, so a launch after the user
        // refused tracking never sends the events a previous launch left queued
        let consent = AnalyticsConsent(
            hostEnabled: config.analyticsEnabled,
            respectsTrackingAuthorization: config.respectsTrackingAuthorization
        )
        var coreConfig = config
        coreConfig.analyticsEnabled = consent.isEnabled
        let inner: CoproductFFI.CoproductClient
        do {
            inner = try await Self.doInitialize(sdkKey: sdkKey, config: coreConfig, secureStore: secureStore)
        } catch {
            // If a shutdown ran during this init, always report the same
            // cancelled error instead of whatever the cancelled work threw, so
            // the result is predictable
            guard finishInFlight(generation: claimedGeneration) else {
                throw CoproductError.cancelledByShutdown
            }
            // Fold core InitError (and anything else) into the single public error
            // family so a caller never catches a generated FFI type
            throw CoproductError.from(error)
        }

        // Drive polling from the host. The core does not poll during initialize,
        // so the timer's immediate first tick owns the first fetch as well as the
        // recurring schedule. The foreground fast path re-polls when the app
        // returns to the foreground. A weak capture avoids the timer keeping a
        // shut-down client alive
        let configuredInterval = config.pollInterval
        let configuredSecs = try safeUInt64Seconds(configuredInterval, field: "pollInterval")
        let timer = HostTimer(
            interval: configuredInterval,
            currentInterval: { [weak inner] in
                // The core drops the interval to 2s while the held snapshot
                // belongs to a development or staging environment. Any other
                // environment keeps the configured value, fractional part included
                guard let inner else { return configuredInterval }
                let effective = inner.effectivePollIntervalSecs(configuredSecs: configuredSecs)
                return effective == configuredSecs ? configuredInterval : TimeInterval(effective)
            },
            pollOnForeground: config.pollOnForeground
        ) { [weak inner] in
            // The poll outcome drives the timer's next fire, so a 429 retry-after
            // and a stale back-off are honored. A deallocated client polls nothing
            guard let inner else { return .dedupedSkipped }
            let outcome = await inner.pollNow()
            // Flag read and identify events have no screen of their own to send
            // them, so each poll also sends the events that are due. The send
            // runs apart from the timer, so a slow one never delays a poll
            Task.detached { [weak inner] in await inner?.flushEvents() }
            return outcome
        }

        // Live network classification through the injectable source seam. The
        // attribute is absent until the first path callback. Each change is
        // enqueued in identity order. A weak capture keeps the monitor from
        // retaining a shut-down client
        let networkMonitor = NetworkMonitor(
            source: NetworkMonitor.sourceOverrideForTesting ?? NWPathSource(),
            onChange: { [weak inner] type in
                inner?.setAutoPopulated(attributes: ["network_type": .string(type)])
            }
        )

        guard storeIfCurrent(
            Stored(
                client: inner,
                sdkKey: sdkKey,
                timer: timer,
                networkMonitor: networkMonitor,
                locationSource: nil,
                secureStore: secureStore,
                identityLinker: IdentityLinker(
                    client: HttpPaywallClient(
                        sdkKey: sdkKey,
                        apiBaseUrl: config.apiBaseUrl,
                        session: IdentityLinker.sessionOverrideForTesting ?? .shared
                    ),
                    anonymousId: { [secureStore] in secureStore.anonymousId }
                ),
                analyticsConsent: consent
            ),
            generation: claimedGeneration
        ) else {
            // A shutdown ran during the brief construct before the instance was
            // stored. Do not resurrect it: tear the orphan down and report the
            // cancellation so the caller never sees initialize succeed against a
            // torn-down SDK
            networkMonitor.cancel()
            await inner.shutdown()
            throw CoproductError.cancelledByShutdown
        }

        consent.start { [weak inner] enabled in
            inner?.setAnalyticsEnabled(enabled: enabled)
        }
        timer.start()
        networkMonitor.start()
        // Signal reactive surfaces that subscribed before a default instance
        // existed (such as @CoproductFlag on a view built before its .task runs)
        // so they can attach now
        NotificationCenter.default.post(name: .coproductDefaultInstanceReady, object: nil)

        // A shutdown during the readiness wait reports the same cancellation as a
        // shutdown during the construct, so the shutdown-race contract is a single
        // rule regardless of which phase it lands in
        guard await waitForFirstPoll(inner, startupTimeout: config.startupTimeout) else {
            throw CoproductError.cancelledByShutdown
        }
        return inner
    }

    // Waits up to startupTimeout for the first poll to move the provider off
    // NotReady, so a fast network resolves initialize as ready while a slow or
    // unreachable one still returns within the deadline. Returns false when a
    // shutdown replaced or cleared the instance during the wait. Uses a monotonic
    // deadline so a wall-clock jump during launch does not stretch or truncate it.
    // Reads served during and after the wait fall back to cache or developer defaults
    private func waitForFirstPoll(_ client: CoproductFFI.CoproductClient, startupTimeout: TimeInterval) async -> Bool {
        guard startupTimeout > 0, startupTimeout.isFinite else { return true }
        let deadline = DispatchTime.now() + startupTimeout
        while client.state() == .notReady, DispatchTime.now() < deadline {
            guard defaultInstance() === client else { return false }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return defaultInstance() === client
    }

    // Builds the core client. The core returns a cache-backed client without
    // touching the network, so this resolves quickly and startupTimeout only
    // bounds the host-side wait for the first poll in runInitialize. Pure function
    // so concurrent initialize callers can share a single Task
    private static func doInitialize(
        sdkKey: String,
        config: CoproductConfig,
        secureStore: any HostSecureStore
    ) async throws -> CoproductFFI.CoproductClient {
        let cacheDir = FileManager.default
            .urls(for: .cachesDirectory, in: .userDomainMask)
            .first!
            .path

        // The default transport fallback wires config.requestTimeout through so
        // the caller's setting actually reaches URLSession
        let transport: any HostTransport = config.transport
            ?? URLSessionTransport(requestTimeout: config.requestTimeout)
        let client = try await coreInitialize(
            sdkKey: sdkKey,
            cacheDir: cacheDir,
            config: config,
            transport: transport,
            secureStore: secureStore
        )

        if let listener = config.evaluationListener {
            client.setEvaluationListener(listener: listener)
        }

        // Publish the SDK-owned device and session attributes before initialize
        // resolves, so the first synchronous read evaluates against them. The
        // live network fact arrives later through NetworkMonitor
        var autoAttributes = DeviceContext.staticAttributes()
        for (key, value) in SessionStore().sessionAttributes() {
            autoAttributes[key] = value
        }
        for (key, value) in UtmStore().utmAttributes() {
            autoAttributes[key] = value
        }
        // Seed device_location from the last stored fix so a geo-fence evaluates
        // at launch. The permission check never prompts. Unregistered support or
        // a missed deadline skips the restore and keeps the fix, and a denied or
        // restricted permission deletes it. The fix is read once, before the
        // check, because nothing can save a newer one before the instance is
        // visible
        let savedLocation = LocationStore().locationAttributes()
        if !savedLocation.isEmpty {
            switch await LocationRegistry.savedLocationPermission() {
            case .permitted:
                for (key, value) in savedLocation {
                    autoAttributes[key] = value
                }
            case .revoked:
                LocationStore().clear()
            case .timedOut:
                NSLog("[Coproduct] location permission check timed out, launching without the saved location")
            case .unregistered:
                break
            }
        }
        await client.setAutoPopulatedNow(attributes: autoAttributes)

        return client
    }

    // Caller must hold lock. Returns the existing instance if any. The sdk-key
    // mismatch warning is informational only, re-initialize with a different key
    // returns the original instance. The comparison uses the stored Swift-side
    // key, never an FFI call
    private func lookupLocked(sdkKey: String) -> CoproductFFI.CoproductClient? {
        guard let existing = _defaultInstance else { return nil }
        if existing.sdkKey != sdkKey {
            NSLog("[Coproduct] initialize called with different sdkKey; returning existing instance")
        }
        return existing.client
    }

    // Result of claiming the initialize slot under the lock
    private enum InitClaim {
        case existing(CoproductFFI.CoproductClient)
        case pending(Task<CoproductFFI.CoproductClient, Error>)
    }

    // Synchronous, lock-held resolution of an initialize call: an existing
    // instance, or the single in-flight Task (the one already running, or a fresh
    // one this caller claims). Synchronous so the lock is never taken inside an
    // async method
    private func claimInit(sdkKey: String, config: CoproductConfig) -> InitClaim {
        lock.lock()
        defer { lock.unlock() }
        if let existing = lookupLocked(sdkKey: sdkKey) {
            return .existing(existing)
        }
        if let pending = inFlight {
            // Joining an in-flight initialize means this caller's key and config
            // are ignored in favor of the one already running. Warn on a key
            // mismatch so the behavior matches the post-init warning
            if inFlightKey != sdkKey {
                NSLog("[Coproduct] initialize called with a different sdkKey while initialization is in progress; joining the in-flight initialize")
            }
            return .pending(pending)
        }
        // Constructing the Task while holding the lock is safe: it only enqueues
        // the closure to the cooperative pool, it does not run it here. The task
        // captures the current generation so its completion can tell whether a
        // shutdown intervened
        let claimedGeneration = generation
        let task = Task {
            try await self.runInitialize(sdkKey: sdkKey, config: config, generation: claimedGeneration)
        }
        inFlight = task
        inFlightKey = sdkKey
        return .pending(task)
    }

    // Store the initialized instance and clear the in-flight Task, but only if no
    // shutdown has bumped the generation since this initialize was claimed.
    // Returns whether the instance was stored
    private func storeIfCurrent(_ stored: Stored, generation claimedGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard claimedGeneration == generation else { return false }
        inFlight = nil
        inFlightKey = nil
        _defaultInstance = stored
        return true
    }

    // Clear a failed in-flight Task if it is still the current one, and report
    // whether it was. Returns false when a shutdown superseded this init since it
    // was claimed, in which case the task has already been cleared and replaced
    private func finishInFlight(generation claimedGeneration: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard claimedGeneration == generation else { return false }
        inFlight = nil
        inFlightKey = nil
        return true
    }

    // Bump the generation to fence any in-flight initialize, then take the stored
    // instance and the in-flight task so the caller can tear them down
    private func teardownLocked() -> (stored: Stored?, pending: Task<CoproductFFI.CoproductClient, Error>?) {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        let stored = _defaultInstance
        _defaultInstance = nil
        let pending = inFlight
        inFlight = nil
        inFlightKey = nil
        return (stored, pending)
    }

    func shutdown() async {
        let (stored, pending) = teardownLocked()

        // Cancel any in-flight initialize. The generation bump already fences a
        // late completion from storing, this just stops the work sooner
        pending?.cancel()

        // Tell reactive surfaces bound to the default instance to detach before
        // the client is torn down, so a later initialize re-attaches them
        NotificationCenter.default.post(name: .coproductDefaultInstanceShutdown, object: nil)

        // Cancel the recurring poll before tearing down the client so no fire
        // closure races against the in-flight shutdown
        stored?.timer?.stop()
        stored?.analyticsConsent.stop()
        stored?.networkMonitor?.cancel()
        stored?.locationSource?.cancel()
        await stored?.client.shutdown()
    }
}

// User agent sent on every snapshot fetch, identifying the
// platform and the released SDK version
let coproductUserAgent = "coproduct-ios/\(coproductSDKVersion)"

// Free functions rather than members of the Coproduct namespace so the
// unqualified initialize call resolves to the generated module-level
// initialize(sdkKey:userAgent:cacheDir:config:transport:secureStore:) free
// function rather than the public static initialize overloads on Coproduct
private func coreInitialize(
    sdkKey: String,
    cacheDir: String,
    config: CoproductConfig,
    transport: any HostTransport,
    secureStore: any HostSecureStore
) async throws -> CoproductFFI.CoproductClient {
    try await initialize(
        sdkKey: sdkKey,
        userAgent: coproductUserAgent,
        cacheDir: cacheDir,
        config: try toFfiConfig(config),
        transport: transport,
        secureStore: secureStore
    )
}

/// Encode a caller-supplied JSON flag default to the JSON string the core
/// expects. A value that cannot be encoded falls back to a JSON null, which the
/// core treats as an absent default. Top-level objects and arrays always encode
func encodeJSONDefault<T: Encodable>(_ value: T) -> String {
    guard let data = try? JSONEncoder().encode(value),
          let json = String(data: data, encoding: .utf8) else {
        return "null"
    }
    return json
}

extension Notification.Name {
    // Posted once a default Coproduct instance becomes available. Reactive surfaces
    // built before initialize observe this to attach as soon as the SDK is ready
    static let coproductDefaultInstanceReady = Notification.Name("app.coproduct.defaultInstanceReady")

    // Posted when the default Coproduct instance is shut down. Reactive surfaces
    // detach so they do not keep a subscription to a torn-down client
    static let coproductDefaultInstanceShutdown = Notification.Name("app.coproduct.defaultInstanceShutdown")
}

private func toFfiConfig(_ config: CoproductConfig) throws -> FfiConfig {
    try FfiConfig(
        pollIntervalSecs: safeUInt64Seconds(config.pollInterval, field: "pollInterval"),
        startupTimeoutSecs: safeUInt64Seconds(config.startupTimeout, field: "startupTimeout"),
        anonymousId: config.anonymousId,
        endpoint: config.endpoint,
        pollOnForeground: config.pollOnForeground,
        analyticsEnabled: config.analyticsEnabled
    )
}

// MARK: - Synchronous identity bridges

/// Serializes identity mutations so they apply in the order they were called.
/// The public identity API is synchronous and fire-and-forget, so without a
/// single ordered queue two rapid calls could reach the core out of order and
/// leave the wrong final state. Each call appends to a chain that awaits the
/// previous mutation before running its own
final class IdentitySerializer: @unchecked Sendable {
    static let shared = IdentitySerializer()
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func enqueue(_ operation: @escaping @Sendable () async -> Void) {
        lock.lock()
        let previous = tail
        tail = Task {
            await previous?.value
            await operation()
        }
        lock.unlock()
    }

    // Reads the current tail under the lock. Synchronous so the lock is never
    // taken inside an async body
    private func currentTail() -> Task<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        return tail
    }

    // Awaits the work enqueued so far. Used by tests to observe the settled
    // state after a burst of fire-and-forget identity calls
    func drain() async {
        await currentTail()?.value
    }
}

// The identity API is exposed on the static Coproduct surface. These bridges are
// internal on purpose: the generated CoproductFFI.CoproductClient is reachable if a consumer
// imports the CoproductFFI target directly, and a public extension here would
// hand them a blessed-looking API that bypasses the registry, the ordered
// identity queue, and the host timer. Each call is enqueued on a single ordered
// queue and any thrown error is logged, so it is fire-and-forget yet still
// applied in call order
extension CoproductFFI.CoproductClient {
    // onSuccess runs only after the core applied the identify, never on failure
    func identify(
        userId: String,
        attributes: [String: AttributeValue],
        linkAnonymous: Bool,
        onSuccess: (@Sendable () -> Void)? = nil
    ) {
        let context = attributes.contextValues
        IdentitySerializer.shared.enqueue { [self] in
            do {
                try await identify(userId: userId, attributes: context, linkAnonymous: linkAnonymous)
                onSuccess?()
            } catch {
                NSLog("[Coproduct] identify failed: \(error)")
            }
        }
    }

    func signOut() {
        IdentitySerializer.shared.enqueue { [self] in
            // await selects the generated async signOut, not this same-named
            // wrapper. The other identity methods differ by argument type
            await signOut()
        }
    }

    func updateAttributes(attributes: [String: AttributeValue]) {
        let context = attributes.contextValues
        IdentitySerializer.shared.enqueue { [self] in
            await updateAttributes(attributes: context)
        }
    }

    func removeAttributes(keys: [String]) {
        IdentitySerializer.shared.enqueue { [self] in
            await removeAttributes(names: keys)
        }
    }

    func setContext(targetingKey: String, attributes: [String: AttributeValue]) {
        let context = attributes.contextValues
        IdentitySerializer.shared.enqueue { [self] in
            do {
                try await setContext(targetingKey: targetingKey, attributes: context)
            } catch {
                NSLog("[Coproduct] setContext failed: \(error)")
            }
        }
    }

    // Awaited variant used once during initialize, before the instance is
    // published, so the first synchronous read already evaluates against the
    // static device attributes
    func setAutoPopulatedNow(attributes: [String: AttributeValue]) async {
        await setAutoPopulatedAttributes(attributes: attributes.contextValues)
    }

    // Ordered variant for live updates after initialize. Enqueued on the same
    // serializer as the identity mutators so a network change and an identify
    // apply in call order
    func setAutoPopulated(attributes: [String: AttributeValue]) {
        let context = attributes.contextValues
        IdentitySerializer.shared.enqueue { [self] in
            await setAutoPopulatedAttributes(attributes: context)
        }
    }
}
