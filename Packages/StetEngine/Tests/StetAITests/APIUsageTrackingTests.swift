import Foundation
import StetAI
import StetCore
import Testing

private final class InMemoryAPIUsageCloudStore: APIUsageCloudStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    func set(_ value: Data?, forKey key: String) {
        lock.withLock { storage[key] = value }
    }

    func synchronize() -> Bool { true }
}

private final class MockBalanceURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ block: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.withLock { handler = block }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let current = Self.lock.withLock { Self.handler }
        guard let current else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try current(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

struct APIUsageTrackingTests {
    @Test func parsesOpenAIResponsesUsageWithoutDoubleCounting() {
        let json = """
            {
              "usage": {
                "input_tokens": 1000,
                "input_tokens_details": { "cached_tokens": 750 },
                "output_tokens": 220,
                "output_tokens_details": { "reasoning_tokens": 80 }
              }
            }
            """
        let metrics = APIUsageParser.parse(from: Data(json.utf8), provider: .openAI)
        #expect(
            metrics
                == APIUsageMetrics(
                    inputTokens: 250,
                    cachedInputTokens: 750,
                    outputTokens: 140,
                    thinkingTokens: 80
                )
        )
    }

    @Test func parsesDeepSeekPromptCacheHitAndMissTokens() {
        let json = """
            {
              "usage": {
                "prompt_tokens": 900,
                "completion_tokens": 110,
                "prompt_cache_hit_tokens": 700,
                "prompt_cache_miss_tokens": 200
              }
            }
            """
        let metrics = APIUsageParser.parse(from: Data(json.utf8), provider: .deepSeek)
        #expect(
            metrics
                == APIUsageMetrics(
                    inputTokens: 200,
                    cachedInputTokens: 700,
                    outputTokens: 110,
                    thinkingTokens: 0
                )
        )
    }

    @Test func parsesGoogleGeminiUsageMetadata() {
        let json = """
            {
              "usageMetadata": {
                "promptTokenCount": 820,
                "cachedContentTokenCount": 600,
                "candidatesTokenCount": 95,
                "thoughtsTokenCount": 40
              }
            }
            """
        let metrics = APIUsageParser.parse(from: Data(json.utf8), provider: .google)
        #expect(
            metrics
                == APIUsageMetrics(
                    inputTokens: 220,
                    cachedInputTokens: 600,
                    outputTokens: 95,
                    thinkingTokens: 40
                )
        )
    }

    @Test func parsesOpenRouterReportedCost() {
        let json = """
            {
              "usage": {
                "prompt_tokens": 500,
                "completion_tokens": 60,
                "cost": 0.00042
              }
            }
            """
        let metrics = APIUsageParser.parse(from: Data(json.utf8), provider: .custom)
        #expect(metrics?.reportedCost == 0.00042)
        #expect(metrics?.reportedCostCurrency == "USD")
        #expect(metrics?.inputTokens == 500)
        #expect(metrics?.outputTokens == 60)
    }

    @Test func classifiesQuotaAndRateLimitHealthErrors() {
        #expect(APIUsageParser.classifyHealthStatus(statusCode: 402, message: "Insufficient Balance") == .quotaExhausted)
        #expect(
            APIUsageParser.classifyHealthStatus(
                statusCode: 429,
                message: "You exceeded your current quota, please check your plan and billing details."
            ) == .quotaExhausted
        )
        #expect(APIUsageParser.classifyHealthStatus(statusCode: 429, message: "Rate limit reached") == .rateLimited)
        #expect(APIUsageParser.classifyHealthStatus(statusCode: 500, message: "Internal error") == nil)
    }

    @Test func storePersistsAndMergesCrossPlatformCloudBucketsWithoutConflict() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = InMemoryAPIUsageCloudStore()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 12))!

        let macStore = APIUsageStore(
            storageURL: dir.appendingPathComponent("mac.json"),
            cloudStore: cloud,
            platform: .macOS,
            calendar: calendar
        )
        let iosStore = APIUsageStore(
            storageURL: dir.appendingPathComponent("ios.json"),
            cloudStore: cloud,
            platform: .iOS,
            calendar: calendar
        )

        macStore.recordSuccess(
            provider: .deepSeek,
            modelID: "deepseek-flash",
            feature: .rewrite,
            metrics: APIUsageMetrics(inputTokens: 200, cachedInputTokens: 800, outputTokens: 100),
            at: now
        )
        iosStore.recordSuccess(
            provider: .deepSeek,
            modelID: "deepseek-flash",
            feature: .rewrite,
            metrics: APIUsageMetrics(inputTokens: 100, cachedInputTokens: 400, outputTokens: 50),
            at: now
        )

        let combined = macStore.allBuckets(now: now)
        #expect(combined.count == 2)

        let summaryAll = APIUsageSummaryBuilder.build(
            buckets: combined,
            provider: .deepSeek,
            activeModelID: "deepseek-flash",
            catalog: .bundled,
            period: .today,
            deviceScope: .all,
            now: now,
            calendar: calendar
        )
        #expect(summaryAll.callCount == 2)
        #expect(summaryAll.cachedInputTokens == 1200)
        #expect(summaryAll.inputTokens == 300)
        #expect(summaryAll.outputTokens == 150)
        #expect(summaryAll.currency == "CNY")
        #expect(abs(summaryAll.cacheHitRate - 0.8) < 0.0001)

        // Expected DeepSeek cost: 300 * 2.0/1M + 1200 * 0.5/1M + 150 * 3.0/1M = 0.00165 CNY
        let spend = try #require(summaryAll.estimatedSpend)
        #expect(abs(spend - 0.00165) < 0.000001)
        // Expected cache savings: 1200 * (2.0 - 0.5)/1M = 0.0018 CNY
        let savings = try #require(summaryAll.estimatedCacheSavings)
        #expect(abs(savings - 0.0018) < 0.000001)

        let summaryMacOnly = APIUsageSummaryBuilder.build(
            buckets: combined,
            provider: .deepSeek,
            activeModelID: "deepseek-flash",
            catalog: .bundled,
            period: .today,
            deviceScope: .macOS,
            now: now,
            calendar: calendar
        )
        #expect(summaryMacOnly.callCount == 1)
        #expect(summaryMacOnly.cachedInputTokens == 800)
    }

    @Test func balanceServiceFetchesDeepSeekBalanceAndReportsCapabilities() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockBalanceURLProtocol.self]
        let session = URLSession(configuration: config)
        let service = ProviderBalanceService(session: session)

        if case .supported = service.capability(for: .deepSeek) {
            // expected
        } else {
            Issue.record("Expected DeepSeek balance capability to be supported")
        }

        if case .unsupported(_, let billingURL) = service.capability(for: .openAI) {
            #expect(billingURL != nil)
        } else {
            Issue.record("Expected OpenAI balance capability to be unsupported")
        }

        if case .unsupported(_, let billingURL) = service.capability(for: .google) {
            #expect(billingURL != nil)
        } else {
            Issue.record("Expected Google balance capability to be unsupported")
        }

        if case .supported = service.capability(for: .custom, customBaseURL: "https://openrouter.ai/api/v1") {
            // expected
        } else {
            Issue.record("Expected OpenRouter custom URL to support balance")
        }

        MockBalanceURLProtocol.setHandler { request in
            #expect(request.url?.absoluteString == "https://api.deepseek.com/user/balance")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
            let body = """
                {
                  "is_available": true,
                  "balance_infos": [
                    {
                      "currency": "CNY",
                      "total_balance": "48.62",
                      "granted_balance": "6.62",
                      "topped_up_balance": "42.00"
                    }
                  ]
                }
                """
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }

        let snapshot = try await service.fetchBalance(for: .deepSeek, apiKey: "sk-test")
        #expect(snapshot.currency == "CNY")
        #expect(snapshot.totalBalance == 48.62)
        #expect(snapshot.toppedUpBalance == 42.00)
        #expect(snapshot.grantedBalance == 6.62)
        #expect(snapshot.isAvailable == true)
        #expect(snapshot.isLowBalance == false)
    }

    @Test func bundledCatalogContainsValidPricing() throws {
        let catalog = RewriteModelCatalog.bundled
        #expect(catalog.revision >= 4)
        let deepSeekPricing = try #require(catalog.pricing(for: .deepSeek, modelID: "deepseek-flash"))
        #expect(deepSeekPricing.currency == "CNY")
        #expect(deepSeekPricing.cachedInputPerMillion < deepSeekPricing.inputPerMillion)

        let openAIPricing = try #require(catalog.pricing(for: .openAI, modelID: "gpt-5.6-luna"))
        #expect(openAIPricing.currency == "USD")

        let googlePricing = try #require(catalog.pricing(for: .google, modelID: "gemini-3.8-flash"))
        #expect(googlePricing.currency == "USD")
    }
}
