import 'package:coproduct/src/client_backend.dart';
import 'package:coproduct/src/coproduct_client.dart';
import 'package:coproduct/src/testing/in_memory_backend.dart';
import 'package:flutter_test/flutter_test.dart';

/// A backend written before analytics existed: it implements only the base
/// contract, and every call it does not expect fails the test
final class _PlainBackend implements CoproductClientBackend {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('unexpected call ${invocation.memberName}');
}

void main() {
  group('a backend with analytics', () {
    test('setAnalyticsEnabled reaches the backend', () {
      final backend = InMemoryBackend();
      final client = createClientForBackend(backend);

      client.setAnalyticsEnabled(false);
      expect(backend.analyticsEnabled, isFalse);

      client.setAnalyticsEnabled(true);
      expect(backend.analyticsEnabled, isTrue);
    });

    test('the paywall and onboarding seams resolve to the backend', () {
      final backend = InMemoryBackend();
      final client = createClientForBackend(backend);

      expect(paywallAnalyticsOf(client), same(backend.paywallAnalytics));
      expect(flowAnalyticsOf(client), same(backend.flowAnalytics));
    });
  });

  group('a backend without analytics', () {
    test('setAnalyticsEnabled does nothing', () {
      final client = createClientForBackend(_PlainBackend());

      client.setAnalyticsEnabled(false);
    });

    test('no seam resolves, so nothing is recorded', () {
      final client = createClientForBackend(_PlainBackend());

      expect(paywallAnalyticsOf(client), isNull);
      expect(flowAnalyticsOf(client), isNull);
    });
  });

  test('no seam resolves without a client', () {
    expect(paywallAnalyticsOf(null), isNull);
    expect(flowAnalyticsOf(null), isNull);
  });
}
