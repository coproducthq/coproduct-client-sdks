import XCTest
@testable import Coproduct

final class HttpPaywallClientTests: XCTestCase {
    private func makeClient(envSlug: String? = nil) -> HttpPaywallClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubJSONURLProtocol.self] + (config.protocolClasses ?? [])
        return HttpPaywallClient(sdkKey: "cpk_mob_test", envSlug: envSlug, session: URLSession(configuration: config))
    }

    override func tearDown() {
        StubJSONURLProtocol.handler = nil
        super.tearDown()
    }

    private static let snapshotJson = """
    {"paywallId":"pw_1","version":1,"templateType":"default",
     "content":{"offeringKey":"off_1","ctas":[],"html":""},"packages":{},"html":"<p>x</p>"}
    """

    func testFetchPaywallFromContentCdnUsesEnvSlugUrlAndNoAuthHeader() async {
        var requestedUrl: String?
        var authHeader: String?
        StubJSONURLProtocol.handler = { request in
            requestedUrl = request.url?.absoluteString
            authHeader = request.value(forHTTPHeaderField: "Authorization")
            return (200, Data(Self.snapshotJson.utf8))
        }
        let snapshot = await makeClient(envSlug: "production").fetchPaywall("pw_1")
        XCTAssertEqual(requestedUrl, "https://content.coproduct.app/paywalls/pw_1/production/latest.json")
        XCTAssertNil(authHeader)
        XCTAssertEqual(snapshot?.paywallId, "pw_1")
    }

    func testFetchPaywallFromContentCdnReturnsNilOnFailureWithNoFallback() async {
        StubJSONURLProtocol.handler = { _ in (404, Data()) }
        let snapshot = await makeClient(envSlug: "production").fetchPaywall("pw_1")
        XCTAssertNil(snapshot)
    }

    func testFetchPaywallFromEdgeApiUsesAuthHeaderAndUnwrapsPaywallKey() async {
        var authHeader: String?
        StubJSONURLProtocol.handler = { request in
            authHeader = request.value(forHTTPHeaderField: "Authorization")
            return (200, Data("{\"paywall\": \(Self.snapshotJson)}".utf8))
        }
        let snapshot = await makeClient().fetchPaywall("pw_1")
        XCTAssertEqual(authHeader, "Bearer cpk_mob_test")
        XCTAssertEqual(snapshot?.paywallId, "pw_1")
    }

    func testFetchPaywallFromEdgeApi404ReturnsNil() async {
        StubJSONURLProtocol.handler = { _ in (404, Data()) }
        let snapshot = await makeClient().fetchPaywall("pw_1")
        XCTAssertNil(snapshot)
    }

    func testRecordPurchaseSendsSnakeCaseBodyAndOmitsNilExpiresDate() async throws {
        var sentBody: [String: Any]?
        StubJSONURLProtocol.handler = { request in
            sentBody = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any]
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        _ = try await makeClient().recordPurchase(
            appUserId: "u1", platform: "IOS", storeProductId: "com.app.monthly",
            storeTransactionId: "t1", purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: nil
        )
        XCTAssertEqual(sentBody?["anonymous_id"] as? String, "u1")
        XCTAssertEqual(sentBody?["store_product_id"] as? String, "com.app.monthly")
        let transaction = sentBody?["transaction"] as? [String: Any]
        XCTAssertEqual(transaction?["store_transaction_id"] as? String, "t1")
        XCTAssertNil(transaction?["expires_date"])
        XCTAssertNil(transaction?["signed_transaction"])
        XCTAssertNil(transaction?["purchase_token"])
    }

    func testRecordPurchaseWithProofSendsSignedTransactionInsideTransaction() async throws {
        var sentBody: [String: Any]?
        StubJSONURLProtocol.handler = { request in
            sentBody = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any]
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        _ = try await makeClient().recordPurchaseWithProof(
            appUserId: "u1", platform: "IOS", storeProductId: "p1", storeTransactionId: "t1",
            purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: nil,
            signedTransaction: "jws-1", purchaseToken: nil
        )
        XCTAssertNil(sentBody?["signed_transaction"])
        let transaction = sentBody?["transaction"] as? [String: Any]
        XCTAssertEqual(transaction?["store_transaction_id"] as? String, "t1")
        XCTAssertEqual(transaction?["signed_transaction"] as? String, "jws-1")
        XCTAssertNil(transaction?["purchase_token"])
    }

    func testRecordPurchaseWithProofOmitsNilProofAndSendsPurchaseTokenWhenGiven() async throws {
        var sentBodies: [[String: Any]] = []
        StubJSONURLProtocol.handler = { request in
            if let body = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any] {
                sentBodies.append(body)
            }
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        let client = makeClient()
        _ = try await client.recordPurchaseWithProof(
            appUserId: "u1", platform: "IOS", storeProductId: "p1", storeTransactionId: "t1",
            purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: nil,
            signedTransaction: nil, purchaseToken: nil
        )
        _ = try await client.recordPurchaseWithProof(
            appUserId: "u1", platform: "ANDROID", storeProductId: "p1", storeTransactionId: "t2",
            purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: nil,
            signedTransaction: nil, purchaseToken: "token-1"
        )
        XCTAssertEqual(sentBodies.count, 2)
        let first = sentBodies.first?["transaction"] as? [String: Any]
        XCTAssertNil(first?["signed_transaction"])
        XCTAssertNil(first?["purchase_token"])
        let second = sentBodies.last?["transaction"] as? [String: Any]
        XCTAssertNil(second?["signed_transaction"])
        XCTAssertEqual(second?["purchase_token"] as? String, "token-1")
    }

    func testRecordPurchaseIncludesExpiresDateWhenPresent() async throws {
        var sentBody: [String: Any]?
        StubJSONURLProtocol.handler = { request in
            sentBody = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any]
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        _ = try await makeClient().recordPurchase(
            appUserId: "u1", platform: "IOS", storeProductId: "p1", storeTransactionId: "t1",
            purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: Date(timeIntervalSince1970: 1000)
        )
        let transaction = sentBody?["transaction"] as? [String: Any]
        XCTAssertNotNil(transaction?["expires_date"])
    }

    func testRecordPurchaseThrowsPaywallServerErrorOnNon2xx() async {
        StubJSONURLProtocol.handler = { _ in (422, Data(#"{"code":"unknown_product","error":"no such product"}"#.utf8)) }
        do {
            _ = try await makeClient().recordPurchase(
                appUserId: "u1", platform: "IOS", storeProductId: "p1", storeTransactionId: "t1",
                purchaseDate: Date(), expiresDate: nil
            )
            XCTFail("expected throw")
        } catch let error as PaywallServerError {
            XCTAssertEqual(error.statusCode, 422)
            XCTAssertEqual(error.code, "unknown_product")
            XCTAssertEqual(error.message, "no such product")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testRecordPurchaseFallsBackToGenericMessageOnUnparseableErrorBody() async {
        StubJSONURLProtocol.handler = { _ in (500, Data("not json".utf8)) }
        do {
            _ = try await makeClient().recordPurchase(
                appUserId: "u1", platform: "IOS", storeProductId: "p1", storeTransactionId: "t1",
                purchaseDate: Date(), expiresDate: nil
            )
            XCTFail("expected throw")
        } catch let error as PaywallServerError {
            XCTAssertEqual(error.statusCode, 500)
            XCTAssertNil(error.code)
            XCTAssertEqual(error.message, "Request failed with status 500")
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testGetEntitlementsUsesUrlEncodedQueryAndAuthHeader() async throws {
        var requestedUrl: String?
        StubJSONURLProtocol.handler = { request in
            requestedUrl = request.url?.absoluteString
            return (200, Data(#"{"entitlements":[{"entitlementId":"e1","isActive":true,"willRenew":false,"source":"app_store"}]}"#.utf8))
        }
        let entitlements = try await makeClient().getEntitlements("user with space")
        XCTAssertTrue(requestedUrl?.contains("anonymousId=user%20with%20space") ?? false)
        XCTAssertEqual(entitlements.first?.entitlementId, "e1")
    }

    func testGetEntitlementsNamesAnAnonymousIdInTheHeaderAndAnAppIdOnlyInTheQuery() async throws {
        var headers: [String: String?] = [:]
        StubJSONURLProtocol.handler = { request in
            headers[request.url?.absoluteString ?? ""] = request.value(forHTTPHeaderField: "X-Coproduct-Anonymous-Id")
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        _ = try await makeClient().getEntitlements("822e8c6b-2040-457c-95ca-c022d2edbbdf")
        _ = try await makeClient().getEntitlements("user-1")

        let anonymous = headers.first { $0.key.hasSuffix("anonymousId=822e8c6b-2040-457c-95ca-c022d2edbbdf") }
        let app = headers.first { $0.key.hasSuffix("anonymousId=user-1") }
        XCTAssertEqual(anonymous?.value, "822e8c6b-2040-457c-95ca-c022d2edbbdf")
        XCTAssertNil(app?.value ?? nil)
    }

    func testIdentifySendsSnakeCaseBody() async throws {
        var sentBody: [String: Any]?
        StubJSONURLProtocol.handler = { request in
            sentBody = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any]
            return (200, Data())
        }
        try await makeClient().identify(appUserId: "u1", targetingKey: "u1")
        XCTAssertEqual(sentBody?["anonymous_id"] as? String, "u1")
        XCTAssertEqual(sentBody?["targeting_key"] as? String, "u1")
    }

    private func sentPurchaseBody(attribution: PurchaseAttribution?) async throws -> [String: Any]? {
        var sentBody: [String: Any]?
        StubJSONURLProtocol.handler = { request in
            sentBody = try? JSONSerialization.jsonObject(with: Self.bodyData(from: request)) as? [String: Any]
            return (200, Data(#"{"entitlements":[]}"#.utf8))
        }
        _ = try await makeClient().recordPurchaseWithAttribution(
            appUserId: "u1", platform: "IOS", storeProductId: "com.app.monthly", storeTransactionId: "t1",
            purchaseDate: Date(timeIntervalSince1970: 0), expiresDate: nil, signedTransaction: nil, purchaseToken: nil,
            attribution: attribution
        )
        return sentBody
    }

    func testRecordPurchaseWithAttributionSendsPaywallViewFields() async throws {
        let body = try await sentPurchaseBody(attribution: PurchaseAttribution(
            paywallId: "pw_1", paywallVersion: 4, presentationId: "pres-1", variationKey: "var-a", experimentId: "exp-1"
        ))
        XCTAssertEqual(body?["paywall_id"] as? String, "pw_1")
        XCTAssertEqual(body?["paywall_version"] as? Int, 4)
        XCTAssertEqual(body?["presentation_id"] as? String, "pres-1")
        XCTAssertEqual(body?["variation_key"] as? String, "var-a")
        XCTAssertEqual(body?["experiment_id"] as? String, "exp-1")
    }

    func testRecordPurchaseWithAttributionOmitsNilExperimentId() async throws {
        let body = try await sentPurchaseBody(attribution: PurchaseAttribution(
            paywallId: "pw_1", paywallVersion: 4, presentationId: "pres-1", variationKey: "var-a", experimentId: nil
        ))
        XCTAssertEqual(body?["paywall_id"] as? String, "pw_1")
        XCTAssertNil(body?["experiment_id"])
    }

    func testRecordPurchaseWithNilAttributionOmitsEveryAttributionField() async throws {
        let body = try await sentPurchaseBody(attribution: nil)
        for key in ["paywall_id", "paywall_version", "presentation_id", "variation_key", "experiment_id"] {
            XCTAssertNil(body?[key], key)
        }
        XCTAssertEqual(body?["anonymous_id"] as? String, "u1")
    }

    func testHttpPaywallClientAdoptsAttributedPaywallClient() {
        XCTAssertTrue((makeClient() as PaywallClient) is AttributedPaywallClient)
    }

    private static func bodyData(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
