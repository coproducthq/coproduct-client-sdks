import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart'
    show ExternalLibrary;
import 'package:path_provider/path_provider.dart';

import 'rust/api.dart' as frb;
import 'rust/frb_generated.dart';

/// The native operations the host runtime performs, behind an interface so the
/// orchestration is unit-tested with a fake and the production path binds to
/// flutter_rust_bridge. [H] is the opaque client handle, the real FRB handle in
/// production and a stand-in in tests.
abstract interface class NativeBridge<H extends Object> {
  /// Loads the native library once per isolate generation. Idempotent.
  Future<void> ensureInitialized();

  /// The directory the core reads and writes its snapshot under.
  Future<String> cacheDirectory();

  /// Constructs the core client, resolving identity from the secure store and
  /// loading any cached snapshot. Does not poll.
  Future<H> initialize({
    required String sdkKey,
    required String userAgent,
    required frb.FfiConfig config,
    required String cacheDir,
    required FutureOr<frb.HttpResponse> Function(frb.HttpRequest)
    transportRequest,
    required FutureOr<String?> Function(String) secureRead,
    required FutureOr<void> Function(String, String) secureWrite,
  });

  /// Installs the auto-populated attributes on the core context.
  Future<void> setAutoPopulatedAttributes(
    H handle,
    Map<String, frb.FrbContextValue> attributes,
  );

  /// The current provider state, read synchronously from core memory.
  frb.ProviderState state(H handle);

  /// Performs one network poll and reports the outcome.
  Future<frb.PollOutcome> pollNow(H handle);

  /// Starts a send of the analytics events waiting on the device, without
  /// waiting for it. The core sends only when a send is due, and a failed send
  /// keeps the events for the next one. Never throws.
  void flushEvents(H handle);

  /// The interval to wait before the next normal poll, read synchronously from
  /// core memory. The core returns 2s while the held snapshot belongs to a
  /// development or staging environment, and [configured] otherwise.
  Duration effectivePollInterval(H handle, Duration configured);

  /// Turns analytics collection on or off. Off drops queued events.
  void setAnalyticsEnabled(H handle, bool enabled);

  /// Sets the core shutdown latch and tears the client down.
  Future<void> shutdown(H handle);
}

/// The production NativeBridge over flutter_rust_bridge. Owns the single-flight
/// RustLib load and the application cache directory. On iOS the podspec embeds
/// the Rust core as CoproductFFI.framework, which is opened by name: FRB's
/// default Apple loader would look for a framework named after the crate, and
/// tries a `rust_builder` framework first, which another FRB plugin in the same
/// app may provide. macOS links its own static library into the process image.
class FrbNativeBridge implements NativeBridge<frb.CoproductClientHandle> {
  bool _libraryReady = false;

  @override
  Future<void> ensureInitialized() async {
    if (_libraryReady) return;
    if (Platform.isIOS) {
      await RustLib.init(
        externalLibrary: ExternalLibrary.open(
          'CoproductFFI.framework/CoproductFFI',
        ),
      );
    } else if (Platform.isMacOS) {
      await RustLib.init(
        externalLibrary: ExternalLibrary.process(iKnowHowToUseIt: true),
      );
    } else {
      await RustLib.init();
    }
    _libraryReady = true;
  }

  @override
  Future<String> cacheDirectory() async =>
      (await getApplicationCacheDirectory()).path;

  @override
  Future<frb.CoproductClientHandle> initialize({
    required String sdkKey,
    required String userAgent,
    required frb.FfiConfig config,
    required String cacheDir,
    required FutureOr<frb.HttpResponse> Function(frb.HttpRequest)
    transportRequest,
    required FutureOr<String?> Function(String) secureRead,
    required FutureOr<void> Function(String, String) secureWrite,
  }) => frb.initialize(
    sdkKey: sdkKey,
    userAgent: userAgent,
    config: config,
    cacheDir: cacheDir,
    transportRequest: transportRequest,
    secureRead: secureRead,
    secureWrite: secureWrite,
  );

  @override
  Future<void> setAutoPopulatedAttributes(
    frb.CoproductClientHandle handle,
    Map<String, frb.FrbContextValue> attributes,
  ) => frb.setAutoPopulatedAttributes(handle: handle, attributes: attributes);

  @override
  frb.ProviderState state(frb.CoproductClientHandle handle) =>
      frb.state(client: handle);

  @override
  Future<frb.PollOutcome> pollNow(frb.CoproductClientHandle handle) =>
      frb.pollNow(client: handle);

  @override
  void flushEvents(frb.CoproductClientHandle handle) {
    // The catch keeps an unexpected bridge error from becoming an unhandled
    // asynchronous error, and the try keeps one thrown before the send starts
    // from reaching the poll that asked for it
    try {
      unawaited(frb.flushEvents(client: handle).catchError((Object _) {}));
    } catch (_) {}
  }

  @override
  Duration effectivePollInterval(
    frb.CoproductClientHandle handle,
    Duration configured,
  ) => Duration(
    microseconds: frb.effectivePollIntervalUs(
      client: handle,
      configuredUs: configured.inMicroseconds,
    ),
  );

  @override
  void setAnalyticsEnabled(frb.CoproductClientHandle handle, bool enabled) =>
      frb.setAnalyticsEnabled(client: handle, enabled: enabled);

  @override
  Future<void> shutdown(frb.CoproductClientHandle handle) =>
      frb.shutdown(client: handle);
}
