## Unreleased

Added onboarding and paywall event capture. `CoproductOnboardingFlow` records
`flow_started`, `screen_viewed`, `action_tapped`, `flow_completed`,
`flow_dismissed` and the choices a user selects. `CoproductPaywall` records
`paywall_impression`, `paywall_action_tapped`, `purchase_result` and
`paywall_closed`, and sends the paywall view with each purchase. Pass
`placementFlag` to `CoproductPaywall.load`, or to the Compose `CoproductPaywall`,
to tag the view with the placement it came from. Set `analyticsEnabled` on
`CoproductConfig`, or call `CoproductClient.setAnalyticsEnabled`, to turn
collection off. A custom onboarding `CoproductClient` can override
`flowAnalytics`, and a custom `PaywallClient` can implement
`AttributedPaywallClient` to receive the paywall view with each purchase. Events go to
`https://events.coproduct.app`, or to your `endpoint` instead when you set one.
The SDK does not remember the analytics choice, so pass your stored consent on
each launch. A custom onboarding adapter should set `version` on its
`OnboardingFlowGraph`, or answers are recorded only when the snapshot lists the
flow's version.

Added `captureAttribution`, which saves UTM parameters from a link and sets
first-touch and last-touch attributes for targeting rules. The SDK also reads
the Google Play install referrer automatically.

Flag observations are now ordered and carry their value from the moment they are
created: registering an observer delivers the current value first, converging to
later values in revision order. When the host is still processing an update,
intermediate transitions may be coalesced to the latest state. A key that has no
usable value reports the caller's default rather than being skipped. Cancel an
observation by calling `cancel()` on the handle the registration returned.

A rejected SDK key is no longer quoted in any error: the `InvalidKeyType`
error's `prefix` field always reads `(redacted)`, and the `MalformedSdkKey`
reason gives the position of an invalid character but not the character.
