import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:coproduct/src/paywall/http_paywall_client.dart';
import 'package:coproduct/src/paywall/paywall_client.dart';

Map<String, dynamic> _paywallJson() => {
  'paywallId': 'p-1',
  'version': 1,
  'templateType': 'hero_single_offer',
  'content': {
    'offeringKey': 'default',
    'ctas': [
      {'packageKey': 'monthly', 'label': 'Subscribe'},
    ],
    'html': '<section><h1>Go Premium</h1></section>',
  },
  'packages': {
    'monthly': {'iosProductId': 'premium_monthly'},
  },
  'html': '<section></section>',
};

void main() {
  test(
    'fetchPaywall sends the Bearer sdk key and parses the paywall field',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          expect(request.method, 'GET');
          expect(
            request.url.toString(),
            'https://sdk.coproduct.app/v1/paywalls/p-1',
          );
          expect(request.headers['Authorization'], 'Bearer cpk_mob_test');
          return http.Response(jsonEncode({'paywall': _paywallJson()}), 200);
        }),
      );

      final snapshot = await client.fetchPaywall('p-1');
      expect(snapshot!.paywallId, 'p-1');
    },
  );

  test('fetchPaywall returns null on a 404', () async {
    final client = HttpPaywallClient(
      sdkKey: 'cpk_mob_test',
      httpClient: MockClient(
        (request) async =>
            http.Response(jsonEncode({'error': 'not found'}), 404),
      ),
    );

    expect(await client.fetchPaywall('missing'), isNull);
  });

  test(
    'fetchPaywall fetches straight from the content CDN when envSlug is set, bypassing the api entirely',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        envSlug: 'production',
        httpClient: MockClient((request) async {
          expect(request.method, 'GET');
          expect(
            request.url.toString(),
            'https://content.coproduct.app/paywalls/p-1/production/latest.json',
          );
          expect(request.headers['Authorization'], isNull);
          return http.Response(jsonEncode(_paywallJson()), 200);
        }),
      );

      final snapshot = await client.fetchPaywall('p-1');
      expect(snapshot!.paywallId, 'p-1');
      expect(snapshot.version, 1);
      expect(snapshot.html, '<section></section>');
    },
  );

  test(
    'fetchPaywall from the content CDN returns null on a 404 -- not deployed to this environment yet',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        envSlug: 'production',
        httpClient: MockClient(
          (request) async => http.Response('not found', 404),
        ),
      );

      expect(await client.fetchPaywall('missing'), isNull);
    },
  );

  test(
    'fetchPaywall from the content CDN returns null on any failure, with no fallback to the api',
    () async {
      var apiCalled = false;
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        envSlug: 'production',
        httpClient: MockClient((request) async {
          if (request.url.host == 'sdk.coproduct.app') apiCalled = true;
          return http.Response('server error', 500);
        }),
      );

      expect(await client.fetchPaywall('p-1'), isNull);
      expect(apiCalled, isFalse);
    },
  );

  test(
    'recordPurchase posts the snake_case transaction body and returns entitlements',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          expect(request.method, 'POST');
          expect(
            request.url.toString(),
            'https://api.coproduct.app/v1/purchases',
          );
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['anonymous_id'], 'user-1');
          expect(body['platform'], 'IOS');
          expect(body['store_product_id'], 'premium_monthly');
          expect(body['transaction']['store_transaction_id'], 'tx-1');
          return http.Response(
            jsonEncode({
              'appUserId': 'user-1',
              'entitlements': [
                {
                  'entitlementId': 'premium',
                  'isActive': true,
                  'expiresAt': null,
                  'willRenew': true,
                  'source': 'PURCHASE',
                },
              ],
            }),
            200,
          );
        }),
      );

      final entitlements = await client.recordPurchase(
        appUserId: 'user-1',
        platform: 'IOS',
        storeProductId: 'premium_monthly',
        storeTransactionId: 'tx-1',
        purchaseDate: DateTime.utc(2026, 1, 1),
      );
      expect(entitlements.single.entitlementId, 'premium');
    },
  );

  test(
    'recordPurchase throws PaywallServerError with the server\'s code on rejection',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient(
          (request) async => http.Response(
            jsonEncode({
              'error': 'Unknown product for this platform.',
              'code': 'unknown_product',
            }),
            404,
          ),
        ),
      );

      await expectLater(
        client.recordPurchase(
          appUserId: 'user-1',
          platform: 'IOS',
          storeProductId: 'nonexistent',
          storeTransactionId: 'tx-1',
          purchaseDate: DateTime.utc(2026, 1, 1),
        ),
        throwsA(
          isA<PaywallServerError>().having(
            (e) => e.code,
            'code',
            'unknown_product',
          ),
        ),
      );
    },
  );

  test(
    'getEntitlements sends the appUserId query param and parses the entitlements list',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          expect(request.method, 'GET');
          expect(
            request.url.toString(),
            'https://api.coproduct.app/v1/entitlements?anonymousId=user-1',
          );
          expect(request.headers['Authorization'], 'Bearer cpk_mob_test');
          return http.Response(
            jsonEncode({
              'appUserId': 'user-1',
              'entitlements': [
                {
                  'entitlementId': 'premium',
                  'isActive': true,
                  'expiresAt': null,
                  'willRenew': true,
                  'source': 'PURCHASE',
                },
              ],
            }),
            200,
          );
        }),
      );

      final entitlements = await client.getEntitlements('user-1');
      expect(entitlements.single.entitlementId, 'premium');
    },
  );

  test(
    'getEntitlements names an anonymous id in the header, and an app id only in the query',
    () async {
      final headers = <String, String?>{};
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          headers[request.url.queryParameters['anonymousId']!] =
              request.headers[anonymousIdHeader];
          return http.Response(jsonEncode({'entitlements': []}), 200);
        }),
      );

      await client.getEntitlements('822e8c6b-2040-457c-95ca-c022d2edbbdf');
      await client.getEntitlements('user-1');

      expect(
        headers['822e8c6b-2040-457c-95ca-c022d2edbbdf'],
        '822e8c6b-2040-457c-95ca-c022d2edbbdf',
      );
      expect(headers['user-1'], isNull);
    },
  );

  test(
    'getEntitlements throws PaywallServerError on a non-2xx response',
    () async {
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient(
          (request) async => http.Response(
            jsonEncode({'error': 'Invalid or expired SDK key.'}),
            401,
          ),
        ),
      );

      await expectLater(
        client.getEntitlements('user-1'),
        throwsA(
          isA<PaywallServerError>().having(
            (e) => e.statusCode,
            'statusCode',
            401,
          ),
        ),
      );
    },
  );

  test('identify posts the snake_case body', () async {
    final client = HttpPaywallClient(
      sdkKey: 'cpk_mob_test',
      httpClient: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.toString(), 'https://api.coproduct.app/v1/identify');
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        expect(body['anonymous_id'], 'user-1');
        expect(body['targeting_key'], 'alice@example.com');
        return http.Response(
          jsonEncode({
            'appUserId': 'user-1',
            'targetingKey': 'alice@example.com',
          }),
          200,
        );
      }),
    );

    await client.identify(
      appUserId: 'user-1',
      targetingKey: 'alice@example.com',
    );
  });

  test('identify throws PaywallServerError on a non-2xx response', () async {
    final client = HttpPaywallClient(
      sdkKey: 'cpk_mob_test',
      httpClient: MockClient(
        (request) async => http.Response(
          jsonEncode({'error': 'app_user_id is required.'}),
          400,
        ),
      ),
    );

    await expectLater(
      client.identify(appUserId: '', targetingKey: 'alice@example.com'),
      throwsA(
        isA<PaywallServerError>().having(
          (e) => e.statusCode,
          'statusCode',
          400,
        ),
      ),
    );
  });

  test(
    'recordPurchaseWithProof sends the store proof inside the transaction',
    () async {
      Map<String, dynamic>? transaction;
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          transaction =
              (jsonDecode(request.body) as Map<String, dynamic>)['transaction']
                  as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'appUserId': 'user-1', 'entitlements': []}),
            200,
          );
        }),
      );

      await client.recordPurchaseWithProof(
        appUserId: 'user-1',
        platform: 'IOS',
        storeProductId: 'premium_monthly',
        storeTransactionId: 'tx-1',
        purchaseDate: DateTime.utc(2026, 1, 1),
        signedTransaction: 'header.payload.signature',
      );
      expect(transaction!['signed_transaction'], 'header.payload.signature');
      expect(transaction!.containsKey('purchase_token'), isFalse);

      await client.recordPurchaseWithProof(
        appUserId: 'user-1',
        platform: 'ANDROID',
        storeProductId: 'premium_monthly',
        storeTransactionId: 'token-1',
        purchaseDate: DateTime.utc(2026, 1, 1),
        purchaseToken: 'token-1',
      );
      expect(transaction!['purchase_token'], 'token-1');
      expect(transaction!.containsKey('signed_transaction'), isFalse);
    },
  );

  test('recordPurchase sends no store proof', () async {
    Map<String, dynamic>? transaction;
    final client = HttpPaywallClient(
      sdkKey: 'cpk_mob_test',
      httpClient: MockClient((request) async {
        transaction =
            (jsonDecode(request.body) as Map<String, dynamic>)['transaction']
                as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'appUserId': 'user-1', 'entitlements': []}),
          200,
        );
      }),
    );

    await client.recordPurchase(
      appUserId: 'user-1',
      platform: 'IOS',
      storeProductId: 'premium_monthly',
      storeTransactionId: 'tx-1',
      purchaseDate: DateTime.utc(2026, 1, 1),
    );
    expect(transaction!.containsKey('signed_transaction'), isFalse);
    expect(transaction!.containsKey('purchase_token'), isFalse);
  });

  group('recordPurchaseWithAttribution', () {
    Future<Map<String, dynamic>> sentBody(
      Future<void> Function(HttpPaywallClient client) call,
    ) async {
      late Map<String, dynamic> body;
      final client = HttpPaywallClient(
        sdkKey: 'cpk_mob_test',
        httpClient: MockClient((request) async {
          expect(
            request.url.toString(),
            'https://api.coproduct.app/v1/purchases',
          );
          body = jsonDecode(request.body) as Map<String, dynamic>;
          return http.Response(jsonEncode({'entitlements': <Object>[]}), 200);
        }),
      );
      await call(client);
      return body;
    }

    Future<void> record(HttpPaywallClient client, PurchaseAttribution? a) =>
        client.recordPurchaseWithAttribution(
          appUserId: 'anon-1',
          platform: 'IOS',
          storeProductId: 'premium_monthly',
          storeTransactionId: 'tx-1',
          purchaseDate: DateTime.utc(2026, 11, 19),
          attribution: a,
        );

    test('sends the attribution fields', () async {
      final body = await sentBody(
        (client) => record(
          client,
          const PurchaseAttribution(
            paywallId: 'pw_1',
            paywallVersion: 4,
            presentationId: 'pres-1',
            variationKey: 'v2',
            experimentId: 'exp-1',
          ),
        ),
      );
      expect(body['anonymous_id'], 'anon-1');
      expect(body['paywall_id'], 'pw_1');
      expect(body['paywall_version'], 4);
      expect(body['presentation_id'], 'pres-1');
      expect(body['variation_key'], 'v2');
      expect(body['experiment_id'], 'exp-1');
    });

    test('omits experiment_id when there is none', () async {
      final body = await sentBody(
        (client) => record(
          client,
          const PurchaseAttribution(
            paywallId: 'pw_1',
            paywallVersion: 4,
            presentationId: 'pres-1',
            variationKey: 'default',
          ),
        ),
      );
      expect(body.containsKey('experiment_id'), isFalse);
      expect(body['variation_key'], 'default');
    });

    test('recordPurchaseWithProof sends no attribution fields', () async {
      final body = await sentBody(
        (client) => client.recordPurchaseWithProof(
          appUserId: 'anon-1',
          platform: 'IOS',
          storeProductId: 'premium_monthly',
          storeTransactionId: 'tx-1',
          purchaseDate: DateTime.utc(2026, 11, 19),
        ),
      );
      for (final key in [
        'paywall_id',
        'paywall_version',
        'presentation_id',
        'variation_key',
        'experiment_id',
      ]) {
        expect(body.containsKey(key), isFalse, reason: key);
      }
    });
  });
}
