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

Added onboarding and paywall event capture. `CoproductOnboardingFlow` records
`flow_started`, `screen_viewed`, `action_tapped`, `flow_completed`,
`flow_dismissed` and the choices a user selects. `CoproductPaywall` records
`paywall_impression`, `paywall_action_tapped`, `purchase_result` and
`paywall_closed`, and sends the paywall view with each purchase. Pass
`placementFlag:` to `CoproductPaywall` to tag the view with the placement it
came from. Set `analyticsEnabled` on `CoproductConfig`, or call
`Coproduct.setAnalyticsEnabled(_:)`, to turn collection off. Events go to
`https://events.coproduct.app`, or to your `endpoint` instead when you set one.
The SDK does not remember the choice, so pass your stored consent on each
launch. A custom onboarding `CoproductClient` records through the default
client's shared core unless it returns its own `FlowAnalytics` from
`flowAnalytics`. Its `OnboardingFlowGraph` should carry the flow `version`, or
answers are recorded only when the snapshot lists the flow's version.
A custom `PaywallClient` can conform to `AttributedPaywallClient` to receive the
paywall view with each purchase.

Analytics also follow the user's App Tracking Transparency answer. While the
user has refused tracking, or tracking is restricted, the SDK records nothing
and sends no analytics request. An unanswered prompt does not stop events, and
the SDK never shows the prompt. Set `respectsTrackingAuthorization` to `false`
on `CoproductConfig` to send events whatever the answer.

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
