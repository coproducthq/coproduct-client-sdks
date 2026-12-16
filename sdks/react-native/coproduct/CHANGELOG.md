# Changelog

## [1.5.0](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.4.0...react-native-v1.5.0) (2026-12-16)


### Features

* log an assignment event for every flag read, and send events without a paywall or onboarding ([#109](https://github.com/coproducthq/coproduct-client-sdks/issues/109)) ([01553b7](https://github.com/coproducthq/coproduct-client-sdks/commit/01553b720f8f5b3b6a5e8dc14a66320c650f82c7))

## [1.4.0](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.3.0...react-native-v1.4.0) (2026-12-04)


### Features

* **flutter:** record paywall and onboarding analytics events ([#94](https://github.com/coproducthq/coproduct-client-sdks/issues/94)) ([6d8d1af](https://github.com/coproducthq/coproduct-client-sdks/commit/6d8d1afa170d0baff294c51e2c07f6c87c9c0901))
* record analytics events in the iOS, Android and React Native SDKs and respect App Tracking Transparency ([#95](https://github.com/coproducthq/coproduct-client-sdks/issues/95)) ([2ce9777](https://github.com/coproducthq/coproduct-client-sdks/commit/2ce9777cc1e0480d961bec81b9d78f72d45e39ea))

## [1.3.0](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.2.0...react-native-v1.3.0) (2026-11-23)


### Features

* poll every 2 seconds in development and staging environments ([#89](https://github.com/coproducthq/coproduct-client-sdks/issues/89)) ([c3a0bac](https://github.com/coproducthq/coproduct-client-sdks/commit/c3a0bac30123461f7aa3a55babcf966b11e5a48b))
* support Expo apps with a config plugin and expo-iap ([#92](https://github.com/coproducthq/coproduct-client-sdks/issues/92)) ([7cb015f](https://github.com/coproducthq/coproduct-client-sdks/commit/7cb015f3ad486062225cf3404803c3a34abb7902))

## [1.2.0](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.1.2...react-native-v1.2.0) (2026-11-18)


### Features

* add support to target flags by UTM campaign parameters ([#43](https://github.com/coproducthq/coproduct-client-sdks/issues/43)) ([55a5add](https://github.com/coproducthq/coproduct-client-sdks/commit/55a5add55c84a02192454f17d85dc40df9482668))
* Client SDK changes for server-verified purchases and user identity  ([#82](https://github.com/coproducthq/coproduct-client-sdks/issues/82)) ([5dd6e05](https://github.com/coproducthq/coproduct-client-sdks/commit/5dd6e053965ff89ef59ea5d2bd31d6fee9f1a2cd))
* configure the store's product name optional title slot ([#81](https://github.com/coproducthq/coproduct-client-sdks/issues/81)) ([16da2df](https://github.com/coproducthq/coproduct-client-sdks/commit/16da2dfbf4b539fecd7c07466433a4514e8b95c1))
* ergonomic setEvaluationListener across all SDK platforms ([#45](https://github.com/coproducthq/coproduct-client-sdks/issues/45)) ([4e6afc8](https://github.com/coproducthq/coproduct-client-sdks/commit/4e6afc87123eb11b2023598fe02612a7deb128c0))
* **geofence:** on-device GPS geo-fence targeting across all SDKs ([#47](https://github.com/coproducthq/coproduct-client-sdks/issues/47)) ([7c6e55a](https://github.com/coproducthq/coproduct-client-sdks/commit/7c6e55a8412ca968a538c60da93cdfdec0503a1e))
* number[] user-context attributes across the FFI (iOS, Android, RN, Flutter) ([#44](https://github.com/coproducthq/coproduct-client-sdks/issues/44)) ([4da8983](https://github.com/coproducthq/coproduct-client-sdks/commit/4da8983a3cb0713256415a46399d1cb879346d64))
* **paywall:** snapshot freshness cache + native webview reveal-gating across all SDKs ([#40](https://github.com/coproducthq/coproduct-client-sdks/issues/40)) ([e8b6f3a](https://github.com/coproducthq/coproduct-client-sdks/commit/e8b6f3a5bf1e6d9e0cd85599f6414458f9f7f98b))
* **react-native:** export LifecycleEvent, show init error reasons, and expand the Expo guide ([9bbd088](https://github.com/coproducthq/coproduct-client-sdks/commit/9bbd08846d5b4d7c8a8db815a7a63ff611c8d5eb))
* support interactive ui elements onboarding and paywall screens ([#73](https://github.com/coproducthq/coproduct-client-sdks/issues/73)) ([9e9c4ca](https://github.com/coproducthq/coproduct-client-sdks/commit/9e9c4ca5980c21ad30ad783fa455b375e1edfccd))
* typed list flag getters (getStringList / getNumberList) across all SDKs ([#46](https://github.com/coproducthq/coproduct-client-sdks/issues/46)) ([3841059](https://github.com/coproducthq/coproduct-client-sdks/commit/3841059cf7f21dd62dd14cac89b031c3b06709f7))


### Bug Fixes

* documentation for anonymousId and linking app userIds ([#84](https://github.com/coproducthq/coproduct-client-sdks/issues/84)) ([65b239a](https://github.com/coproducthq/coproduct-client-sdks/commit/65b239aa5bca9b440315f136d132d1eddad12d8a))
* identify links a user's purchases again after the SDK key or apiBaseUrl changes ([#87](https://github.com/coproducthq/coproduct-client-sdks/issues/87)) ([3326eea](https://github.com/coproducthq/coproduct-client-sdks/commit/3326eeadeab6b4788fb64fd78948d548b7f3e8a5))
* **paywall:** keep the snapshot cache out of the public API for ReactNative and Native Android ([#75](https://github.com/coproducthq/coproduct-client-sdks/issues/75)) ([26ccb42](https://github.com/coproducthq/coproduct-client-sdks/commit/26ccb42e7af8d2f27c511ee2dc50231fcf3cccb4))
* **react-native:** accept netinfo 12 and webview 14, and document Expo setup ([a8d6101](https://github.com/coproducthq/coproduct-client-sdks/commit/a8d6101a070e33c7122491389fa55379f30daf00))

## [1.1.2](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.1.1...react-native-v1.1.2) (2026-10-27)


### Bug Fixes

* **paywall:** remove white-flash on load with reveal-gating and prefetch ([#38](https://github.com/coproducthq/coproduct-client-sdks/issues/38)) ([20ffca5](https://github.com/coproducthq/coproduct-client-sdks/commit/20ffca50b0f9f7a7627c8c97ac19781a32ff4a7d))

## [1.1.1](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.1.0...react-native-v1.1.1) (2026-10-25)


### Bug Fixes

* **rn:** clarify the integration agent runs in the app code directory ([#34](https://github.com/coproducthq/coproduct-client-sdks/issues/34)) ([be0730f](https://github.com/coproducthq/coproduct-client-sdks/commit/be0730fa04674aaa73c534a546b62f02eaf030a5))

## [1.1.0](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.0.3...react-native-v1.1.0) (2026-10-23)


### Features

* **rn-paywall:** add Android (Google Play Billing) purchase support ([#22](https://github.com/coproducthq/coproduct-client-sdks/issues/22)) ([4b9b848](https://github.com/coproducthq/coproduct-client-sdks/commit/4b9b8480b0f7cbf2c08bf91dcd7ea60be0ed1006))


### Bug Fixes

* **rn:** point README links at the current dashboard and tool names ([#24](https://github.com/coproducthq/coproduct-client-sdks/issues/24)) ([16eb2d1](https://github.com/coproducthq/coproduct-client-sdks/commit/16eb2d16ccbe26026ac67734cf0d4a12ec0df75f))
* **rn:** ship the onboarding platform script and fix shellAssembler's $-corruption ([#31](https://github.com/coproducthq/coproduct-client-sdks/issues/31)) ([4adac27](https://github.com/coproducthq/coproduct-client-sdks/commit/4adac27c07fb6afadc8db58f33c107ccba12d2a0))
* **rn:** show the coproduct.app logo in the README on GitHub and npm ([#26](https://github.com/coproducthq/coproduct-client-sdks/issues/26)) ([7f800e8](https://github.com/coproducthq/coproduct-client-sdks/commit/7f800e84175307a384164456ead4e5ea2ab73356))

## [1.0.3](https://github.com/coproducthq/coproduct-client-sdks/compare/react-native-v1.0.2...react-native-v1.0.3) (2026-10-20)


### Bug Fixes

* **rn:** ship native libraries and refuse to pack without them ([d25ef8a](https://github.com/coproducthq/coproduct-client-sdks/commit/d25ef8af28438e93aaf110b80baa95345c9086d1))

## 1.0.2

Formatted the README, with a quick start.

## 1.0.1

Paywall purchase/restore taps now reach StoreKit: the embedded platform
script was an empty placeholder, and `IapPaywallBridge` never called
`react-native-iap`'s required `initConnection()`.

Issue resolved for purchase results.

Flag observations are now ordered and carry their value from the moment they are
created: registering an observer delivers the current value first, converging to
later values in revision order. When the host is still processing an update,
intermediate transitions may be coalesced to the latest state. A key that has no
usable value reports the caller's default rather than being skipped. Cancel an
observation by calling `cancel()` on the handle the registration returned.

A rejected SDK key is no longer quoted in any error: the `InvalidKeyType`
error's `prefix` field always reads `(redacted)`, and the `MalformedSdkKey`
reason gives the position of an invalid character but not the character.
