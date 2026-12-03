# consumer-tests/ios

Fresh iOS app that consumes the native iOS SDK as a **packaged release fixture** rather than through `XCLocalSwiftPackageReference "../../sdks/ios"`. Catches the class of bugs that only appears at publish/install time (binary-target resolution, Swift wrapper compiling against the packaged xcframework rather than the workspace one, podfile-free SwiftPM consumption) that `examples/ios-demo/` cannot surface because it source-links the SDK.

This slot is the iOS counterpart to `consumer-tests/{react-native,flutter,android}/`.

## Build the release fixture

From `coproduct-client-sdks/`:

```bash
./scripts/package/ios-spm-fixture.sh
```

This builds the release `coproduct_ffi_uniffiFFI.xcframework` from Rust source with `scripts/package/ios-release-xcframework.sh`, stages the mirror tree with `scripts/release/ios/stage-mirror.sh`, and copies the staged local package to `build/ios-spm/`. It holds:

- `Package.swift` — the same manifest the mirror ships, declaring the `Coproduct` and `CoproductLocation` libraries, except that the binary target points at the xcframework on disk instead of the release download
- `coproduct_ffi_uniffiFFI.xcframework` — the dynamic framework a release zips and uploads as its asset
- `Sources/Coproduct/`, `Sources/CoproductLocation/` — snapshots of the Swift wrapper targets in `sdks/ios/Sources/`
- `Sources/CoproductFFI/` — a separate target holding the UniFFI-generated bindings from the same build as the framework. It is not a product, so apps never import it directly

The fixture is regenerated each time the script runs. `build/` is gitignored.

## Wire the Xcode consumer app

The app `CoproductConsumerIOS/` was generated from Xcode's iOS App template (SwiftUI), then customized:

- Bundle Identifier: `app.coproduct.consumer.ios`
- Display Name: `Coproduct consumer (iOS)`
- Deployment Target: iOS 15.0, matching the native iOS SDK package minimum
- SwiftPM dependency added via **Add Local…** pointing at `build/ios-spm` (the fixture), NOT at `../../sdks/ios`. After running the fixture script, refresh package resolution if Xcode complains: **File -> Packages -> Reset Package Caches**.
- `ContentView.swift` drives the public API against the default host implementations (`URLSessionTransport` plus `KeychainSecureStore`): `initialize`, the typed getters, `snapshot`, `observe`, and `identify`, identically to `examples/ios-demo/`, then logs the canonical status line:

```text
COPRODUCT_IOS_CONSUMER_STATUS ready=true state=ready getBool=false observerRegistered=true
```

## Verifying green

Run the app on a simulator. The indicator UI should read:

- Coproduct iOS consumer
- SDK ready: yes
- getBool: false (default until a live snapshot arrives)
- Observer registered: yes

The same `COPRODUCT_IOS_CONSUMER_STATUS` tagged line appears via public `OSLog` and is grep-able from `xcrun simctl spawn <udid> log stream` or Xcode's console.

After the status line, the app asks for the location permission the way an onboarding location step does and logs the answer:

```text
COPRODUCT_IOS_PERMISSION_STATUS location=denied
```

This app doesn't link `CoproductLocation`, so the answer is always `denied`.

## Point the app at a local server

With no overrides the app uses a dummy SDK key and the production endpoints. A gate that serves fixtures locally sets these launch environment variables, for example through `SIMCTL_CHILD_` variables on `xcrun simctl launch`:

- `COPRODUCT_SDK_KEY` replaces the dummy key
- `COPRODUCT_API_BASE_URL` sets `CoproductConfig.apiBaseUrl`
- `COPRODUCT_ENDPOINT` sets `CoproductConfig.endpoint`

Each app has an `Info.plist` that Xcode merges with its generated one. It sets `NSAppTransportSecurity` → `NSAllowsLocalNetworking` so the app can reach a plain `http://127.0.0.1` server.

## The location twin

`consumer-tests/ios-location/CoproductConsumerIOSLocation/` is a copy of this app that also links the `CoproductLocation` product:

- Bundle Identifier: `app.coproduct.consumer.ios.location`
- Display Name: `Coproduct consumer (iOS, location)`
- `NSLocationWhenInUseUsageDescription` is set in its build settings
- `ContentView.swift` imports `CoproductLocation` and calls `Coproduct.registerLocationSupport()` before `initialize`, as the SDK README tells developers to

It logs the same status lines. With location granted to it (`xcrun simctl privacy <udid> grant location app.coproduct.consumer.ios.location`), it logs `location=granted`. Keep the two apps' `ContentView.swift` files the same apart from those location lines.

## What this fixture proves, and what it does not

**Proves**: the wrapper Swift compiles cleanly against the binary as packaged, the SwiftPM resolver wires a binary target from a local `.xcframework`, and the app embeds the `coproduct_ffi_uniffiFFI` dynamic framework and loads it at launch.

**Does not prove**: the `https://`-URL-plus-checksum binary fetch path that SwiftPM uses for remote `binaryTarget(url:checksum:)`. The fixture uses `binaryTarget(path:)` against the xcframework on disk because SwiftPM rejects `file://` URLs for binary targets. Only a package resolved from the published mirror exercises the URL and checksum.

This is the same shape as the Flutter consumer test's `path:`-vs-pub.dev gap.
