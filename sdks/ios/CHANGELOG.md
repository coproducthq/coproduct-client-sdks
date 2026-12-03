## 1.0.0 - 2026-12-03

The first public release of the Coproduct iOS SDK, installed with Swift Package
Manager from https://github.com/coproducthq/coproduct-ios-sdk. It evaluates
feature flags on the device, renders the onboarding flows and paywalls you
author in Coproduct, and targets users by attribute, segment, and percentage
rollout. The changes below are the ones made since the SDK's pre-release
builds.

The saved location is no longer used after a user turns location off for the
app. At launch, the SDK restores it only when location support is registered
and permission is not denied or restricted, and deletes it when permission is
denied or restricted.

Added the `CoproductLocation` product. GPS geo-fencing moved into it, so apps
that never use location no longer link CoreLocation. Add the product, import
`CoproductLocation`, and call `Coproduct.registerLocationSupport()` once at
launch before `initialize`. `enableLocation()`, `setLocationUpdateInterval(_:)`,
and `refreshLocation()` now live in `CoproductLocation` and register support
themselves. Without registration, an onboarding location step answers "denied"
and the SDK logs the lines to add. `NSLocationWhenInUseUsageDescription` is
needed only with `CoproductLocation`.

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
paywall, with StoreKit2-backed purchase and restore for subscription,
consumable, and lifetime package kinds.

`ProviderState` no longer carries a `reconciling` case. `state` never returned
it, so the case described a condition a caller could not observe. Reconciliation
remains observable as a lifecycle event.

The `invalidSdkKey(reason:)` text no longer quotes any part of a rejected key.

Flag observations are now ordered and carry their value from the moment they are
created: subscribing returns a `FlagObservation` already holding the current
value, converging to later values in revision order. When the host is still
processing an update, intermediate transitions may be coalesced to the latest
state. A single-flag observation reports the caller's default for a key that has
no usable value. A multi-key observation (`observe(keys:)`) has no defaults and
leaves such a key out of its dictionary until a value arrives. Cancel an
observation by releasing the `FlagObservation` returned at registration. Its
deinitializer ends the underlying subscription.
