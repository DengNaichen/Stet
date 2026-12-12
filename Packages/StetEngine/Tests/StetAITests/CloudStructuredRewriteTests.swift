import Foundation
import os
@testable import StetAI
import StetCore
import Testing

@Suite("Cloud Structured Rewrite", .serialized)
struct CloudStructuredRewriteTests {
    @Test func openAIRequestsStrictSchemaAndExtractsText() async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            #expect(request.url?.absoluteString == "https://api.example.com:443/v1/responses")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
            #expect(request.timeoutInterval == 60)
            #expect(body["model"] as? String == RewriteModelCatalog.bundled.provider(.openAI)?.defaultModelID)
            #expect(body["store"] as? Bool == false)
            #expect(body["user"] as? String == "stet-rewrite-human")
            let textConfiguration = try #require(body["text"] as? [String: Any])
            let format = try #require(textConfiguration["format"] as? [String: Any])
            #expect(format["type"] as? String == "json_schema")
            #expect(format["name"] as? String == "rewrite_output")
            #expect(format["strict"] as? Bool == true)
            let schema = try #require(format["schema"] as? [String: Any])
            TestHTTP.expectTextSchema(schema)
            let reasoning = try #require(body["reasoning"] as? [String: Any])
            #expect(reasoning["effort"] as? String == "minimal")

            return try TestHTTP.response(
                for: request,
                body: #"{"output":[{"content":[{"type":"output_text","text":"{\"text\":\"OpenAI rewrite\"}"}]}]}"#
            )
        }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: .openAI), session: session)

        let text = try await service.rewrite(.cleanup("hello"))

        #expect(text == "OpenAI rewrite")
    }

    @Test(arguments: [401, 429, 500, 503])
    func openAIPreservesHTTPError(statusCode: Int) async {
        await expectFailure(
            .openAI, body: #"{"error":{"message":"provider failure","type":"server_error","param":null,"code":null}}"#,
            status: statusCode, error: .api(provider: .openAI, statusCode: statusCode, message: "provider failure")
        )
    }

    private func expectFailure(_ provider: DictationProvider, body: String, status: Int = 200, error: OpenAIError) async {
        let session = URLProtocolStub.makeSession { try TestHTTP.response(for: $0, body: body, statusCode: status) }
        defer { session.invalidateAndCancel() }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: provider), session: session)
        await #expect(throws: error) { try await service.rewrite(.cleanup("hello")) }
    }

    @Test(arguments: [
        (DictationProvider.openAI, "not JSON", OpenAIError.invalidResponse(provider: .openAI)),
        (.openAI, #"{"output":[{"content":[{"type":"output_text","text":"{\"text\":\"\"}"}]}]}"#, .missingRewriteText),
        (.deepSeek, #"{"choices":[{"message":{"content":"plain text"}}]}"#, .invalidResponse(provider: .deepSeek)),
    ])
    func rejectsMalformedOrEmptyOutput(provider: DictationProvider, body: String, error: OpenAIError) async {
        await expectFailure(provider, body: body, error: error)
    }

    @Test func deepSeekRequestsJSONObjectAndExtractsText() async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            let responseFormat = try #require(body["response_format"] as? [String: Any])
            #expect(responseFormat["type"] as? String == "json_object")
            let thinking = try #require(body["thinking"] as? [String: Any])
            #expect(thinking["type"] as? String == "disabled")
            #expect(body["reasoning_effort"] == nil)
            #expect(body["user"] as? String == "stet-rewrite-ai")
            #expect(body["prompt_cache_key"] as? String == "stet-rewrite-ai")
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect((messages.last?["content"] as? String)?.contains("Return exactly one JSON object") == true)

            return try TestHTTP.response(
                for: request,
                body: #"{"choices":[{"message":{"content":"{\"text\":\"DeepSeek rewrite\"}"}}]}"#
            )
        }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: .deepSeek), session: session)

        let text = try await service.rewrite(.cleanup("hello", audience: .ai))

        #expect(text == "DeepSeek rewrite")
    }

    @Test func groqGPTOSSRequestsStrictSchema() async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            let responseFormat = try #require(body["response_format"] as? [String: Any])
            #expect(responseFormat["type"] as? String == "json_schema")
            let jsonSchema = try #require(responseFormat["json_schema"] as? [String: Any])
            #expect(jsonSchema["strict"] as? Bool == true)
            #expect(jsonSchema["name"] as? String == "rewrite_output")
            let schema = try #require(jsonSchema["schema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            TestHTTP.expectTextSchema(schema)
            let properties = try #require(schema["properties"] as? [String: [String: String]])
            #expect(properties["text"]?["type"] == "string")

            return try TestHTTP.response(
                for: request,
                body: #"{"choices":[{"message":{"content":"{\"text\":\"Groq rewrite\"}"}}]}"#
            )
        }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: .groq), session: session)

        let text = try await service.rewrite(.init(text: "hello", model: "openai/gpt-oss-20b"))

        #expect(text == "Groq rewrite")
    }

    @Test func googleRequestsSchemaAndExtractsText() async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            let generationConfig = try #require(body["generationConfig"] as? [String: Any])
            #expect(generationConfig["responseMimeType"] as? String == "application/json")
            let thinkingConfig = try #require(generationConfig["thinkingConfig"] as? [String: Any])
            #expect(thinkingConfig["thinkingLevel"] as? String == "low")
            let schema = try #require(generationConfig["responseJsonSchema"] as? [String: Any])
            TestHTTP.expectTextSchema(schema)

            return try TestHTTP.response(
                for: request,
                body: #"{"candidates":[{"content":{"parts":[{"text":"{\"text\":\"Gemini rewrite\"}"}]}}]}"#
            )
        }
        let service = GoogleRewriteService(
            apiKey: "test-key",
            model: "gemini-test",
            thinkingLevel: .low,
            session: session
        )

        let text = try await service.rewrite(.cleanup("hello"))

        #expect(text == "Gemini rewrite")
    }

    @Test func anthropicRequestsSchemaAndExtractsText() async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            let outputConfig = try #require(body["output_config"] as? [String: Any])
            let format = try #require(outputConfig["format"] as? [String: Any])
            #expect(format["type"] as? String == "json_schema")
            let schema = try #require(format["schema"] as? [String: Any])
            TestHTTP.expectTextSchema(schema)

            return try TestHTTP.response(
                for: request,
                body: #"{"content":[{"type":"text","text":"{\"text\":\"Claude rewrite\"}"}]}"#
            )
        }
        let service = AnthropicRewriteService(
            apiKey: "test-key",
            model: "claude-test",
            session: session
        )

        let text = try await service.rewrite(.cleanup("hello"))

        #expect(text == "Claude rewrite")
    }

    @Test func rewriteCatalogUsesCurrentFastTierModels() {
        let catalog = RewriteModelCatalog.bundled
        #expect(catalog.resolvedModelID(for: .google, preferredID: nil) == "gemini-3.8-flash")
        #expect(catalog.resolvedModelID(for: .deepSeek, preferredID: nil) == "deepseek-flash")
        #expect(!catalog.isProviderEnabled(.qwen))
        #expect(catalog.resolvedThinkingLevel(for: .deepSeek, modelID: nil, preferredLevel: .medium) == .low)
        #expect(catalog.resolvedThinkingLevel(for: .deepSeek, modelID: nil, preferredLevel: nil) == .low)
        #expect(catalog.resolvedThinkingLevel(for: .deepSeek, modelID: nil, preferredLevel: .off) == .off)
    }

    @Test func customEndpointRequestsJSONObjectWithoutThinking() async throws {
        let session = URLProtocolStub.makeSession { request in
            #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let body = try TestHTTP.jsonBody(from: request)
            #expect(body["model"] as? String == "llama3.1")
            #expect(body["thinking"] == nil)
            #expect(body["reasoning_effort"] == nil)
            #expect(body["user"] as? String == "stet-rewrite-human")
            #expect(body["prompt_cache_key"] == nil)
            let responseFormat = try #require(body["response_format"] as? [String: Any])
            #expect(responseFormat["type"] as? String == "json_object")

            return try TestHTTP.response(
                for: request,
                body: #"{"choices":[{"message":{"content":"{\"text\":\"Custom rewrite\"}"}}]}"#
            )
        }
        let service = OpenAIRewriteService(
            configuration: DictationProviderConfigurationResolver.transportConfiguration(
                provider: .custom,
                apiKey: "",
                model: "llama3.1",
                baseURL: URL(string: "http://127.0.0.1:11434/v1")!
            ),
            session: session
        )

        let text = try await service.rewrite(.cleanup("hello"))

        #expect(text == "Custom rewrite")
    }

    @Test func customModelProbeListsModelsWithoutRequiringAPIKey() async throws {
        let session = URLProtocolStub.makeSession { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.absoluteString == "https://openrouter.ai/api/v1/models")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-live")

            return try TestHTTP.response(
                for: request,
                body: #"{"data":[{"id":"openrouter/auto"},{"id":"gpt-4o-mini"}]}"#
            )
        }
        let probe = OpenAICompatibleModelProbe(session: session)

        let models = try await probe.listModels(
            baseURL: URL(string: "https://openrouter.ai/api/v1")!,
            apiKey: "sk-live"
        )

        #expect(models == ["gpt-4o-mini", "openrouter/auto"])
    }

    @Test(arguments: [
        (DictationProvider.groq, "https://api.groq.com/openai/v1/chat/completions"),
        (.deepSeek, "https://api.deepseek.com/v1/chat/completions"),
        (.qwen, "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions"),
        (.glm, "https://open.bigmodel.cn/api/paas/v4/chat/completions"),
        (.doubao, "https://ark.cn-beijing.volces.com/api/v3/chat/completions"),
    ])
    func compatibleProviderRequests(provider: DictationProvider, url: String) async throws {
        let session = URLProtocolStub.makeSession { request in
            #expect(request.url?.absoluteString == url)
            #expect(request.httpMethod == "POST")
            #expect(request.timeoutInterval == 60)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let body = try TestHTTP.jsonBody(from: request)
            #expect(body["model"] as? String == "override-model")
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.count == 2)
            #expect(messages.first?["role"] as? String == "system")
            #expect(messages.last?["role"] as? String == "user")
            #expect((body["response_format"] as? [String: Any])?["type"] as? String == "json_object")
            #expect(body["reasoning_effort"] == nil)
            #expect(body["user"] as? String == "stet-rewrite-human")
            #expect(body["prompt_cache_key"] as? String == (provider == .deepSeek ? "stet-rewrite-human" : nil))
            if provider != .deepSeek { #expect(body["thinking"] == nil) }
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        let configuration = DictationProviderConfigurationResolver.transportConfiguration(
            provider: provider, apiKey: " key ", model: "protocol-test"
        )
        let service = OpenAIRewriteService(configuration: configuration, session: session)
        #expect(try await service.rewrite(.init(text: "hello", model: "override-model")) == "OK")
    }

    @Test(arguments: [nil, .off, .minimal, .low, .medium, .high, .max] as [RewriteThinkingLevel?])
    func deepSeekThinkingLevels(level: RewriteThinkingLevel?) async throws {
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            let thinking = try #require(body["thinking"] as? [String: Any])
            #expect(thinking["type"] as? String == (level == nil || level == .off ? "disabled" : "enabled"))
            let effort: String? =
                switch level {
                case .low: "low"
                case .high: "high"
                case .max: "max"
                default: nil
                }
            #expect(body["reasoning_effort"] as? String == effort)
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        let configuration = DictationProviderConfigurationResolver.transportConfiguration(
            provider: .deepSeek, apiKey: "key", model: "protocol-test", thinkingLevel: level
        )
        #expect(
            try await OpenAIRewriteService(configuration: configuration, session: session)
                .rewrite(.cleanup("hello")) == "OK")
    }

    @Test(
        arguments: [
            "http://localhost:11434/nested/v1", "http://localhost:11434/nested/v1/",
            "https://example.com/v1", "https://example.com:443/v1", "http://localhost/v1",
        ],
        ["", "  ", " key "])
    func customURLAndAuthentication(baseURL: String, key: String) async throws {
        let expectedURL = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions"
        let session = URLProtocolStub.makeSession { request in
            #expect(request.url?.absoluteString == expectedURL)
            #expect(request.value(forHTTPHeaderField: "Authorization") == (key == " key " ? "Bearer key" : nil))
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        let configuration = DictationProviderConfigurationResolver.transportConfiguration(
            provider: .custom, apiKey: key, model: "local", baseURL: URL(string: baseURL)!
        )
        #expect(
            try await OpenAIRewriteService(configuration: configuration, session: session)
                .rewrite(.cleanup("hello")) == "OK")
    }

    @Test func customEndpointPreservesEncodedPathAndQuery() async throws {
        let session = URLProtocolStub.makeSession { request in
            #expect(request.url?.absoluteString == "https://example.com/proxy%20name/v1/chat/completions?tenant=one")
            #expect(request.value(forHTTPHeaderField: "OpenAI-Organization") == nil)
            #expect(request.value(forHTTPHeaderField: "OpenAI-Project") == nil)
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        let endpoint = OpenAICompatibleProviderEndpointConfiguration(
            provider: .custom, apiKey: "key",
            baseURL: URL(string: "https://example.com/proxy%20name/v1?tenant=one")!,
            organizationID: "openai-org", projectID: "openai-project"
        )
        let configuration = RewriteProviderConfiguration(provider: .custom, model: "local", backend: .remote(endpoint))
        #expect(
            try await OpenAIRewriteService(configuration: configuration, session: session)
                .rewrite(.cleanup("hello")) == "OK")
    }

    @Test(arguments: [DictationProvider.groq, .deepSeek, .qwen, .glm, .doubao, .openAI])
    func missingKeyDoesNotSendRequest(provider: DictationProvider) async {
        let session = URLProtocolStub.makeSession { request in
            Issue.record("Missing key must fail before transport")
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        let configuration = DictationProviderConfigurationResolver.transportConfiguration(
            provider: provider, apiKey: "  ", model: "protocol-test")
        await #expect(throws: OpenAIError.missingAPIKey(provider: provider)) {
            try await OpenAIRewriteService(configuration: configuration, session: session).rewrite(.cleanup("hello"))
        }
    }

    @Test(
        arguments: [401, 429, 500, 503],
        [
            #"{"error":{"message":"  rejected  "}}"#,
            #"{"error":{"message":"  rejected  ","type":"api_error","code":42}}"#,
            #"{"error":{"message":"  rejected  ","type":"api_error","code":"bad"}}"#,
            #"{"error":{"message":"  "}}"#,
            "not JSON",
            standardChatResponse,
        ])
    func chatErrorsPreserveStatusAndMessage(status: Int, body: String) async {
        let message = body.contains("rejected") ? "rejected" : HTTPURLResponse.localizedString(forStatusCode: status)
        await expectFailure(.deepSeek, body: body, status: status,
            error: .api(provider: .deepSeek, statusCode: status, message: message))
    }

    @Test(arguments: [
        "not JSON", "{}", #"{"choices":[{}]}"#,
        #"{"choices":[{"message":{"content":42}}]}"#,
        #"{"choices":[{"message":{"content":"{\"text\":\"OK\"}"}},{"message":null}]}"#,
        #"{"choices":[{"message":{"content":"invalid structured output"}}]}"#,
        #"{"error":{"message":"error in 200","type":"api_error"}}"#,
    ])
    func invalidChatResponse(body: String) async {
        await expectFailure(.deepSeek, body: body, error: .invalidResponse(provider: .deepSeek))
    }

    @Test(arguments: [
        #"{"choices":[]}"#, #"{"choices":[{"message":{}}]}"#,
        #"{"choices":[{"message":{"content":null}}]}"#,
        #"{"choices":[{"message":{"content":"  "}}]}"#,
        #"{"choices":[{"message":{"content":"{\"text\":\"  \"}"}}]}"#,
    ])
    func emptyChatResponse(body: String) async {
        await expectFailure(.deepSeek, body: body, error: .missingRewriteText)
    }

    @Test(arguments: [
        #"{"choices":[{"message":{"content":null}},{"message":{"content":"  "}},{"message":{"content":"{\"text\":\"OK\"}"}}]}"#,
        #"{"created":1,"choices":[{"index":0,"message":{"content":"{\"text\":\"OK\"}"}}]}"#,
    ])
    func partialChatResponsesPreserveFirstNonemptyText(body: String) async throws {
        let calls = RequestCounter()
        let session = URLProtocolStub.makeSession { request in
            calls.record()
            return try TestHTTP.response(for: request, body: body)
        }
        #expect(
            try await OpenAIRewriteService(configuration: makeConfiguration(provider: .deepSeek), session: session)
                .rewrite(.cleanup("hello")) == "OK")
        #expect(calls.count == 1)
    }

    @Test(arguments: [DictationProvider.openAI, .deepSeek], [URLError.timedOut, URLError.cancelled])
    func transportErrorsArePreservedWithoutRetry(provider: DictationProvider, code: URLError.Code) async {
        let calls = RequestCounter()
        let session = URLProtocolStub.makeSession { _ in
            calls.record()
            throw URLError(code)
        }
        defer { session.invalidateAndCancel() }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: provider), session: session)
        await #expect { try await service.rewrite(.cleanup("hello")) } throws: { error in
            (error as? URLError)?.code == code
        }
        #expect(calls.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingChatStopsTheUnderlyingRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingChatURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = OpenAIRewriteService(configuration: makeConfiguration(provider: .deepSeek), session: session)
        let task = Task { try await service.rewrite(.cleanup("hello")) }
        var events = PendingChatURLProtocol.events.makeAsyncIterator()
        #expect(await events.next() == "started")
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled request must fail")
        } catch {
            #expect((error as? URLError)?.code == .cancelled || error is CancellationError)
        }
        #expect(await events.next() == "stopped")
        #expect(PendingChatURLProtocol.requests.count == 1)
    }

    @Test func cloudServicesPrewarmConnectionOnSharedSessionAndIgnoreFailures() async throws {
        let seenPaths = OSAllocatedUnfairLock(initialState: [String]())
        let session = URLProtocolStub.makeSession { request in
            seenPaths.withLock { $0.append("\(request.httpMethod ?? "") \(request.url?.absoluteString ?? "")") }
            if request.url?.path.hasSuffix("/models") == true {
                #expect(request.httpMethod == "GET")
                #expect(request.timeoutInterval == 10)
                return try TestHTTP.response(for: request, body: #"{"error":{"message":"ignored"}}"#, statusCode: 503)
            }
            return try TestHTTP.response(for: request, body: Self.standardChatResponse)
        }
        defer { session.invalidateAndCancel() }

        let executor = CloudRewriteExecutor(session: session)
        let configuration = makeConfiguration(provider: .deepSeek)
        await executor.prewarm(configuration: configuration, request: .cleanup(""))
        let outcome = await executor.execute(configuration: configuration, request: .cleanup("hello"))
        #expect(outcome.didRewrite && outcome.text == "OK")
        #expect(outcome.provider == configuration.provider && outcome.model == configuration.model)
        #expect(outcome.thinkingLevel == configuration.thinkingLevel && outcome.error == nil)
        #expect(outcome.durationMs >= 0)
        for (provider, key) in [(DictationProvider.google, " g-key "), (.anthropic, " a-key "), (.deepSeek, " ")] {
            await executor.prewarm(
                configuration: DictationProviderConfigurationResolver.transportConfiguration(
                    provider: provider, apiKey: key, model: "protocol-test"), request: .cleanup(""))
        }

        #expect(
            seenPaths.withLock { $0 } == [
                "GET https://api.example.com/v1/models",
                "POST https://api.example.com/v1/chat/completions",
                "GET https://generativelanguage.googleapis.com/v1beta/models?key=g-key",
                "GET https://api.anthropic.com/v1/models",
            ]
        )
    }

    private static let standardChatResponse =
        #"{"id":"chat-test","object":"chat.completion","created":1,"model":"test","choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"{\"text\":\"OK\"}"}}]}"#

    @Test(arguments: [DictationProvider.openAI, .deepSeek, .google, .anthropic])
    func hotwordJudgmentUsesProviderEnvelopeAndRecordsOnce(provider: DictationProvider) async throws {
        let usage = APIUsageStore(storageURL: nil)
        let session = URLProtocolStub.makeSession { request in
            let body = try TestHTTP.jsonBody(from: request)
            #expect(request.timeoutInterval == 30)
            let text = #"{"version":1,"unnecessaryHotwords":["Stet"]}"#
            let response: [String: Any]
            switch provider {
            case .google:
                let config = try #require(body["generationConfig"] as? [String: Any])
                #expect(config["responseJsonSchema"] == nil)
                #expect(config["maxOutputTokens"] as? Int == 4096)
                #expect(body["systemInstruction"] != nil)
                response = ["candidates": [["content": ["parts": [["text": text]]]]]]
            case .anthropic:
                #expect(request.value(forHTTPHeaderField: "x-api-key") == "test")
                #expect(body["output_config"] == nil)
                #expect(body["max_tokens"] as? Int == 4096)
                response = ["content": [["type": "text", "text": text]]]
            default:
                #expect(request.url?.path.hasSuffix("/chat/completions") == true)
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
                #expect(body["response_format"] as? [String: String] == ["type": "json_object"])
                if provider == .deepSeek { #expect(body["thinking"] as? [String: String] == ["type": "disabled"]) }
                response = ["choices": [["message": ["content": text]]]]
            }
            let data = try JSONSerialization.data(withJSONObject: response)
            return try TestHTTP.response(for: request, body: String(decoding: data, as: UTF8.self))
        }
        defer { session.invalidateAndCancel() }
        let service = CloudHotwordLearningJudgeService(
            configuration: DictationProviderConfigurationResolver.transportConfiguration(
                provider: provider, apiKey: " test ", model: "test-model"),
            session: session, usageRecorder: usage)
        let history = HotwordLearningHistory(
            id: UUID(), hotwords: [.init(term: "Stet", source: .manual)], withHotwords: "Stet", withoutHotwords: "Stet")
        let response = try await service.judge(.init(histories: [history]))
        #expect(response.unnecessaryHotwords == ["Stet"])
        let bucket = try #require(usage.allBuckets().first)
        #expect(bucket.feature == .hotwordLearning)
        #expect(bucket.callCount == 1)
        #expect(bucket.failedCount == 0)
    }

    @Test func anthropicNonRetryableFailureIsRecordedOnce() async throws {
        let attempts = RequestCounter()
        let usage = APIUsageStore(storageURL: nil)
        let session = URLProtocolStub.makeSession { request in
            attempts.record()
            return try TestHTTP.response(for: request, body: #"{"error":{"message":"out of credits"}}"#, statusCode: 402)
        }
        defer { session.invalidateAndCancel() }
        let service = AnthropicRewriteService(apiKey: "test", model: "test-model", session: session, usageRecorder: usage)
        await #expect(throws: AnthropicError.self) { try await service.rewrite(.cleanup("hello")) }
        #expect(attempts.count == 1)
        #expect(usage.allBuckets().first?.failedCount == 1)
        #expect(usage.providerHealth(for: .anthropic)?.status == .quotaExhausted)
    }

    private func makeConfiguration(provider: DictationProvider) -> RewriteProviderConfiguration {
        let thinkingLevel: RewriteThinkingLevel? =
            switch provider {
            case .openAI: .minimal
            case .deepSeek: .off
            default: nil
            }
        return RewriteProviderConfiguration(
            provider: provider,
            model: RewriteModelCatalog.bundled.resolvedModelID(for: provider, preferredID: nil) ?? "protocol-test",
            backend: .remote(
                OpenAICompatibleProviderEndpointConfiguration(
                    provider: provider,
                    apiKey: "sk-test",
                    baseURL: URL(string: "https://api.example.com/v1")!
                )
            ),
            thinkingLevel: thinkingLevel
        )
    }
}

private enum TestHTTP {
    static func expectTextSchema(_ schema: [String: Any], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(schema["required"] as? [String] == ["text"], sourceLocation: sourceLocation)
        #expect(schema["additionalProperties"] as? Bool == false, sourceLocation: sourceLocation)
    }

    static func jsonBody(from request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let httpBody = request.httpBody {
            data = httpBody
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }

            var streamedData = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: 4_096)
                guard count >= 0 else {
                    throw stream.streamError ?? TestHTTPError.missingRequestBody
                }
                guard count > 0 else { break }
                streamedData.append(contentsOf: buffer.prefix(count))
            }
            data = streamedData
        } else {
            throw TestHTTPError.missingRequestBody
        }

        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TestHTTPError.invalidRequestBody
        }
        return body
    }

    static func response(
        for request: URLRequest,
        body: String,
        statusCode: Int = 200
    ) throws -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: try #require(request.url),
            statusCode: statusCode,
            httpVersion: nil,
            headerFields: nil
        )!
        return (response, Data(body.utf8))
    }
}

private enum TestHTTPError: Error {
    case missingRequestBody
    case invalidRequestBody
    case missingHandler
}

private final class URLProtocolStub: URLProtocol, @unchecked Sendable {
    static let sessionIdentifierHeader = "X-Stet-Test-Session-ID"

    private static let lock = NSLock()
    private static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func makeSession(handler: @escaping @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let id = UUID().uuidString
        configuration.httpAdditionalHeaders = [sessionIdentifierHeader: id]
        lock.withLock { handlers[id] = handler }
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sessionID = request.value(forHTTPHeaderField: Self.sessionIdentifierHeader)
        let handler = Self.lock.withLock { sessionID.flatMap { Self.handlers[$0] } }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: TestHTTPError.missingHandler)
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class RequestCounter: Sendable {
    private let attempts = OSAllocatedUnfairLock(initialState: 0)
    var count: Int { attempts.withLock { $0 } }
    func record() { attempts.withLock { $0 += 1 } }
}

/// Deliberately leaves the URL load pending until the owning task cancels it.
private final class PendingChatURLProtocol: URLProtocol, @unchecked Sendable {
    static let requests = RequestCounter()
    private static let channel = AsyncStream<String>.makeStream()
    static var events: AsyncStream<String> { channel.stream }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.record()
        Self.channel.continuation.yield("started")
    }
    override func stopLoading() {
        Self.channel.continuation.yield("stopped")
    }
}
