# Changelog

## [1.2.0](https://github.com/coproducthq/coproduct-client-sdks/compare/ios-v1.1.0...ios-v1.2.0) (2026-12-16)


### Features

* log an assignment event for every flag read, and send events without a paywall or onboarding ([#109](https://github.com/coproducthq/coproduct-client-sdks/issues/109)) ([01553b7](https://github.com/coproducthq/coproduct-client-sdks/commit/01553b720f8f5b3b6a5e8dc14a66320c650f82c7))

## [1.1.0](https://github.com/coproducthq/coproduct-client-sdks/compare/ios-v1.0.0...ios-v1.1.0) (2026-12-04)


### Features

* **flutter:** record paywall and onboarding analytics events ([#94](https://github.com/coproducthq/coproduct-client-sdks/issues/94)) ([6d8d1af](https://github.com/coproducthq/coproduct-client-sdks/commit/6d8d1afa170d0baff294c51e2c07f6c87c9c0901))
* record analytics events in the iOS, Android and React Native SDKs and respect App Tracking Transparency ([#95](https://github.com/coproducthq/coproduct-client-sdks/issues/95)) ([2ce9777](https://github.com/coproducthq/coproduct-client-sdks/commit/2ce9777cc1e0480d961bec81b9d78f72d45e39ea))

## 1.0.0 - 2026-12-03

The first public release of the Coproduct iOS SDK, installed with Swift Package
Manager from https://github.com/coproducthq/coproduct-ios-sdk. It evaluates
feature flags on the device, renders the onboarding flows and paywalls you
author in Coproduct, and targets users by attribute, segment, and percentage
rollout. The notes below cover what changed since the pre-release builds.

The SDK no longer uses a saved location after a user turns location off for
the app. At launch, it restores the saved location only when
`Coproduct.registerLocationSupport()` was called before `initialize` and
permission isn't denied or restricted. Once the SDK sees that permission is
denied or restricted, it deletes the saved location.

Added the `CoproductLocation` product. Location support moved into it, so apps
that never use location no longer link CoreLocation. GPS geo-fencing and the
onboarding location step both need it. To use location, add the product,
import `CoproductLocation`, and call `Coproduct.registerLocationSupport()` once
at launch, before `initialize`.
`enableLocation()`, `setLocationUpdateInterval(_:)`, and `refreshLocation()`
now live in `CoproductLocation`. Without registration, an onboarding location
step answers "denied" and the SDK logs a message naming the product and the
call to add. Only apps that use `CoproductLocation` need
`NSLocationWhenInUseUsageDescription` in their `Info.plist`.

Added privacy manifests. The SDK declares device ID, user ID, and purchase
history as collected for app functionality and linked to the user, with no
tracking, along with its `UserDefaults` access reason. The native framework
declares its file timestamp access reason.

Added `Coproduct.captureAttribution(url:)`, which saves UTM parameters from a
link and sets first-touch and last-touch attributes for targeting rules.

Added `CoproductOnboardingFlow`, a SwiftUI view that resolves and renders an
authored onboarding flow, with native permission bridging and local progress
persistence.

Added `CoproductPaywall`, a SwiftUI view that resolves and renders an authored
paywall. It supports StoreKit2-backed purchase of subscription, consumable,
and lifetime packages, and restore of subscriptions and lifetime purchases.

`ProviderState` no longer carries a `reconciling` case. `state` never returned
it, so the case described a condition a caller could not observe. Reconciliation
remains observable as a lifecycle event.

The `invalidSdkKey(reason:)` text no longer quotes any part of a rejected key.

Flag observations now hold a value from the moment they are created.
Subscribing returns an observation that already holds the current value and
then receives each later value in order. If several updates arrive close
together, the observation may skip straight to the latest value. A single-flag
observation reports the caller's default for a key that has no usable value. A
multi-key observation (`observe(keys:)`) has no defaults and leaves such a key
out of its dictionary until a value arrives. To stop observing, release the
`FlagObservation` or `FlagBundleObservation` you received and cancel any
subscription to its `publisher` or `values`, because a subscriber keeps the
observation alive. Its deinitializer then ends the underlying subscription.
