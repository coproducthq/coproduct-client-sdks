import 'package:coproduct/src/analytics_consent.dart';
import 'package:flutter_test/flutter_test.dart';

AnalyticsConsent _consent(
  TrackingAuthorization Function() answer, {
  bool host = true,
  bool respects = true,
}) => AnalyticsConsent(
  hostEnabled: host,
  respectsTrackingAuthorization: respects,
  readTracking: () async => answer(),
);

void main() {
  test('is enabled when the host allows and tracking is not refused', () async {
    final consent = _consent(() => TrackingAuthorization.allowed);
    await consent.load();
    expect(consent.isEnabled, isTrue);
  });

  test('is disabled once a refusal is loaded', () async {
    final consent = _consent(() => TrackingAuthorization.refused);
    await consent.load();
    expect(consent.isEnabled, isFalse);
  });

  test('ignores a refusal when the host opts out', () async {
    final consent = _consent(
      () => TrackingAuthorization.refused,
      respects: false,
    );
    await consent.load();
    expect(consent.isEnabled, isTrue);
  });

  test(
    'keeps collection off when the host turns it on during a refusal',
    () async {
      final consent = _consent(
        () => TrackingAuthorization.refused,
        host: false,
      );
      await consent.load();
      final applied = <bool>[];
      consent.start(applied.add);

      consent.setHostEnabled(true);

      expect(applied, isEmpty);
      expect(consent.isEnabled, isFalse);
    },
  );

  test('passes on only changes', () async {
    var answer = TrackingAuthorization.allowed;
    final consent = _consent(() => answer);
    await consent.load();
    final applied = <bool>[];
    consent.start(applied.add);

    consent.setHostEnabled(true);
    answer = TrackingAuthorization.refused;
    await consent.refreshTracking();
    await consent.refreshTracking();
    answer = TrackingAuthorization.allowed;
    await consent.refreshTracking();

    expect(applied, [false, true]);
  });

  test('keeps the last answer when a read fails', () async {
    var fail = false;
    final consent = AnalyticsConsent(
      hostEnabled: true,
      respectsTrackingAuthorization: true,
      readTracking: () async {
        if (fail) throw StateError('read failed');
        return TrackingAuthorization.refused;
      },
    );
    await consent.load();
    fail = true;
    await consent.refreshTracking();
    expect(consent.isEnabled, isFalse);
  });

  test('applies nothing after stop', () async {
    var answer = TrackingAuthorization.allowed;
    final consent = _consent(() => answer);
    await consent.load();
    final applied = <bool>[];
    consent.start(applied.add);
    consent.stop();

    answer = TrackingAuthorization.refused;
    await consent.refreshTracking();
    consent.setHostEnabled(false);

    expect(applied, isEmpty);
  });
}
