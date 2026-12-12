import Foundation
import OpenAI
import StetCore

struct CloudProviderTransport: Sendable {
    let configuration: RewriteProviderConfiguration
    let session: URLSession
    let usageRecorder: any APIUsageRecording
    var anthropicURL = URL(string: "https://api.anthropic.com/v1/messages")!

    private var provider: DictationProvider { configuration.provider }
    private var thinkingLevel: RewriteThinkingLevel? { configuration.thinkingLevel }

    struct Payload {
        let feature: APIUsageFeature
        let model: String
        let system: String
        let user: String
        let cacheKey: String
        let timeout: TimeInterval?

        var tokenLimit: Int { feature == .glossaryLearning ? 256 : 4096 }
        var schemaName: String {
            feature == .glossaryLearning ? GlossaryLearningOutput.schemaName : StructuredRewriteOutput.schemaName
        }
        var schemaDescription: String {
            feature == .glossaryLearning
                ? GlossaryLearningOutput.schemaDescription : StructuredRewriteOutput.schemaDescription
        }
        var schema: Schema { Schema(feature: feature) }

        struct Schema: Encodable, Sendable {
            let feature: APIUsageFeature
            func encode(to encoder: Encoder) throws {
                switch feature {
                case .glossaryLearning: try GlossaryLearningOutput.jsonSchema.encode(to: encoder)
                case .rewrite: try StructuredRewriteOutput.jsonSchema.encode(to: encoder)
                case .hotwordLearning: throw HotwordLearningJudgeError.unsupportedBackend
                }
            }
        }
    }

    func rewrite(_ request: TextRewriteRequest) async throws -> String {
        let prepared = PreparedCloudRewritePayload(request: request)
        return try await send(
            Payload(
                feature: .rewrite, model: request.model ?? configuration.model,
                system: prepared.systemPrompt, user: prepared.userPrompt, cacheKey: prepared.cacheAffinityKey,
                timeout: nil))
    }

    func send(_ payload: Payload) async throws -> String {
        do {
            let (text, data) = try await execute(payload)
            let result = payload.feature == .rewrite ? try decodeRewrite(text) : text
            APIUsageParser.recordSuccess(
                to: usageRecorder, responseData: data, provider: provider, modelID: payload.model,
                feature: payload.feature)
            return result
        } catch {
            APIUsageParser.recordFailure(
                to: usageRecorder, error: error, provider: provider, modelID: payload.model, feature: payload.feature)
            throw error
        }
    }

    private func decodeRewrite(_ text: String) throws -> String {
        do {
            return try StructuredRewriteOutputDecoder.decodeText(from: text)
        } catch {
            let empty = error as? StructuredRewriteOutputError == .emptyText
            switch provider {
            case .google: throw empty ? GoogleError.missingContent : GoogleError.invalidStructuredOutput
            case .anthropic: throw empty ? AnthropicError.missingContent : AnthropicError.invalidStructuredOutput
            default: throw empty ? OpenAIError.missingRewriteText : OpenAIError.invalidResponse(provider: provider)
            }
        }
    }

    private typealias ResultBody = (String, Data?)

    private func execute(_ payload: Payload) async throws -> ResultBody {
        if case .remote(let endpoint) = configuration.backend, payload.feature != .hotwordLearning {
            return try await sdkRequest(payload, endpoint: endpoint)
        }
        let request = try makeRequest(payload)
        // Learning has its own deadline and retry policy. Only native cloud rewrites retry here.
        var attempt = 1
        while true {
            do {
                return try await perform(request, feature: payload.feature)
            } catch {
                guard payload.feature == .rewrite, attempt < 3, !(error is CancellationError),
                    (error as? URLError)?.code != .cancelled
                else { throw error }
                let retryable = (error as? GoogleError)?.shouldRetry ?? (error as? AnthropicError)?.shouldRetry
                guard retryable != false else { throw error }
                try await Task.sleep(for: .seconds(retryable == nil ? 1 : 1 << attempt))
                attempt += 1
            }
        }
    }

    func validateModels(timeout: TimeInterval = 10) async throws {
        let request = try authorizedRequest(timeout: timeout)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw OpenAIError.invalidResponse(provider: provider) }
        guard (200...299).contains(http.statusCode) else {
            throw OpenAIError.api(
                provider: provider, statusCode: http.statusCode,
                message: Self.errorMessage(data) ?? HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
    }

    private func authorizedRequest(model: String? = nil, timeout: TimeInterval?) throws -> URLRequest {
        var request: URLRequest
        let key: String
        switch configuration.backend {
        case .remote(let endpoint):
            key = endpoint.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            request = URLRequest(
                url: endpoint.baseURL.appendingPathComponent(model == nil ? "models" : "chat/completions"))
            if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
            if provider == .openAI {
                for (field, value) in [
                    ("OpenAI-Organization", endpoint.organizationID), ("OpenAI-Project", endpoint.projectID),
                ] {
                    if let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                        request.setValue(value, forHTTPHeaderField: field)
                    }
                }
            }
        case .google(let apiKey):
            key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            var url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models")!
            if let model { url.appendPathComponent("\(model):generateContent") }
            request = URLRequest(url: url.appending(queryItems: [.init(name: "key", value: key)]))
        case .anthropic(let apiKey):
            key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            request = URLRequest(
                url: model == nil
                    ? anthropicURL.deletingLastPathComponent().appendingPathComponent("models") : anthropicURL)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .appleIntelligence: throw HotwordLearningJudgeError.unsupportedBackend
        }
        guard !key.isEmpty || provider == .custom else { throw OpenAIError.missingAPIKey(provider: provider) }
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = model == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: model == nil ? "Accept" : "Content-Type")
        return request
    }

    private func makeRequest(_ payload: Payload) throws -> URLRequest {
        var request = try authorizedRequest(model: payload.model, timeout: payload.timeout)
        let hotwords = payload.feature == .hotwordLearning
        let encoder = JSONEncoder()
        switch configuration.backend {
        case .remote:
            // The hot-word judge always uses Chat Completions, including for OpenAI.
            struct Chat: Encodable {
                let model: String
                let messages: [[String: String]]
                let response_format = ["type": "json_object"]
                let thinking: [String: String]?
                let max_tokens: Int
            }
            request.httpBody = try encoder.encode(
                Chat(
                    model: payload.model,
                    messages: [
                        ["role": "system", "content": payload.system], ["role": "user", "content": payload.user],
                    ],
                    thinking: provider == .deepSeek ? ["type": "disabled"] : nil, max_tokens: payload.tokenLimit))
        case .google:
            request.httpBody = try encoder.encode(GoogleRequest(payload: payload, thinking: thinkingLevel))
        case .anthropic:
            struct Messages: Encodable {
                struct Format: Encodable {
                    let type = "json_schema"
                    let schema: Payload.Schema
                }
                let model: String
                let system: String
                let messages: [[String: String]]
                let max_tokens: Int
                let output_config: [String: Format]?
            }
            request.httpBody = try encoder.encode(
                Messages(
                    model: payload.model, system: payload.system,
                    messages: [["role": "user", "content": payload.user]], max_tokens: payload.tokenLimit,
                    output_config: hotwords ? nil : ["format": .init(schema: payload.schema)]))
        case .appleIntelligence: throw HotwordLearningJudgeError.unsupportedBackend
        }
        return request
    }

    private struct GoogleRequest: Encodable {
        let payload: Payload
        let thinking: RewriteThinkingLevel?

        enum Keys: String, CodingKey { case contents, systemInstruction, system_instruction, generationConfig }
        struct Content: Encodable {
            let role: String?
            let parts: [[String: String]]
        }
        struct Config: Encodable {
            let maxOutputTokens: Int
            let responseMimeType = "application/json"
            let responseJsonSchema: Payload.Schema?
            let thinkingConfig: [String: String]?
        }
        func encode(to encoder: Encoder) throws {
            var body = encoder.container(keyedBy: Keys.self)
            let hotwords = payload.feature == .hotwordLearning
            try body.encode(
                [Content(role: hotwords ? nil : "user", parts: [["text": payload.user]])], forKey: .contents)
            try body.encode(
                Content(role: nil, parts: [["text": payload.system]]),
                forKey: hotwords ? .systemInstruction : .system_instruction)
            let level = thinking.flatMap {
                [.low, .medium, .high].contains($0) && !hotwords ? ["thinkingLevel": $0.rawValue] : nil
            }
            try body.encode(
                Config(
                    maxOutputTokens: payload.tokenLimit, responseJsonSchema: hotwords ? nil : payload.schema,
                    thinkingConfig: level), forKey: .generationConfig)
        }
    }

    static func errorMessage(_ data: Data?) -> String? {
        guard let data, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let error = object["error"] as? [String: Any],
            let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !message.isEmpty
        else { return nil }
        return message
    }

    private func perform(_ request: URLRequest, feature: APIUsageFeature) async throws -> ResultBody {
        let (data, response) = try await session.data(for: request)
        let hotwords = feature == .hotwordLearning
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            if hotwords { throw HotwordLearningJudgeError.invalidResponse }
            if provider == .google { throw GoogleError.invalidResponse }
            throw AnthropicError.invalidResponse
        }
        guard hotwords ? (200...299).contains(status) : status == 200 else {
            let message = Self.errorMessage(data) ?? HTTPURLResponse.localizedString(forStatusCode: status)
            if hotwords { throw HotwordLearningJudgeError.api(statusCode: status, message: message) }
            if provider == .google { throw GoogleError.apiError(statusCode: status, message: message) }
            throw AnthropicError.apiError(statusCode: status, message: message)
        }
        do {
            switch configuration.backend {
            case .remote:
                return (try ChatCompletionsCompatibility.recoverText(from: data, provider: provider), data)
            case .google:
                let response = try JSONDecoder().decode(GoogleGeminiResponse.self, from: data)
                guard let text = response.candidates.first?.content.parts.first?.text else {
                    throw GoogleError.missingContent
                }
                return (text, data)
            case .anthropic:
                let response = try JSONDecoder().decode(AnthropicResponse.self, from: data)
                guard let text = response.content.first(where: { $0.type == "text" })?.text else {
                    throw AnthropicError.missingContent
                }
                return (text, data)
            case .appleIntelligence: throw HotwordLearningJudgeError.unsupportedBackend
            }
        } catch  where hotwords {
            throw HotwordLearningJudgeError.invalidResponse
        }
    }
}

private extension CloudProviderTransport {
    private func sdkRequest(_ payload: Payload, endpoint: OpenAICompatibleProviderEndpointConfiguration) async throws
        -> ResultBody
    {
        let factory = OpenAISDKClientFactory(endpoint: endpoint, session: session)
        let missing =
            payload.feature == .rewrite
            ? OpenAIError.missingRewriteText : OpenAIError.invalidResponse(provider: provider)
        if provider == .openAI {
            let context = try factory.makeRequestContext(timeoutInterval: payload.timeout)
            let messages: [InputItem] = [
                .inputMessage(EasyInputMessage(role: .system, content: .textInput(payload.system))),
                .inputMessage(EasyInputMessage(role: .user, content: .textInput(payload.user))),
            ]
            do {
                let response = try await context.client.responses.createResponse(
                    query: CreateModelResponseQuery(
                        input: .inputItemList(messages), model: payload.model,
                        reasoning: .init(effort: openAIReasoningEffort),
                        store: configuration.supportsResponsesStore ? false : nil,
                        text: .jsonSchema(
                            .init(
                                name: payload.schemaName, schema: .dynamicJsonSchema(payload.schema),
                                description: payload.schemaDescription, strict: true)),
                        user: payload.cacheKey))
                if let text = response.stetOutputText { return (text, context.responseData) }
            } catch {
                guard error is DecodingError, let text = context.responseData.flatMap(Self.extractOutputText) else {
                    throw context.mapError(error)
                }
                return (text, context.responseData)
            }
            guard let text = context.responseData.flatMap(Self.extractOutputText) else { throw missing }
            return (text, context.responseData)
        }

        let context = try factory.makeRequestContext(
            additionalHeaders: ["Accept": "application/json"],
            additionalMiddlewares: [
                ChatCompletionsCompatibility(
                    provider: provider, thinkingLevel: thinkingLevel,
                    baseURL: endpoint.baseURL, cacheAffinityKey: payload.cacheKey)
            ],
            timeoutInterval: payload.timeout)
        let format: ChatQuery.ResponseFormat
        if provider == .groq, payload.model.lowercased().hasPrefix("openai/gpt-oss-") {
            format = .jsonSchema(
                .init(
                    name: payload.schemaName, description: payload.schemaDescription,
                    schema: .dynamicJsonSchema(payload.schema), strict: true))
        } else {
            format = .jsonObject
        }
        let response: ChatResult
        do {
            response = try await context.client.chats(
                query: ChatQuery(
                    messages: [
                        .system(.init(content: .textContent(payload.system))),
                        .user(.init(content: .string(payload.user))),
                    ],
                    model: payload.model, reasoningEffort: deepSeekReasoningEffort,
                    responseFormat: format, user: payload.cacheKey))
        } catch {
            if context.responseStatusCode != nil {
                try ChatCompletionsCompatibility.validateResponse(context, provider: provider)
            }
            if error is DecodingError || error is APIErrorResponse {
                return (
                    try ChatCompletionsCompatibility.recoverText(from: context.responseData, provider: provider),
                    context.responseData
                )
            }
            throw context.mapError(error)
        }
        try ChatCompletionsCompatibility.validateResponse(context, provider: provider)
        for choice in response.choices {
            if let text = choice.message.content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return (text, context.responseData)
            }
        }
        throw missing
    }

    private var openAIReasoningEffort: Components.Schemas.ReasoningEffort? {
        switch thinkingLevel {
        case .minimal: return .minimal
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        default: return nil
        }
    }

    private var deepSeekReasoningEffort: ChatQuery.ReasoningEffort? {
        guard provider == .deepSeek, thinkingLevel != .off else { return nil }
        switch thinkingLevel {
        case .low: return .low
        case .high: return .high
        case .max: return .customValue("max")
        default: return nil
        }
    }

    private static func extractOutputText(from responseData: Data) -> String? {
        guard let payload = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
            let output = payload["output"] as? [[String: Any]]
        else {
            return nil
        }

        for item in output {
            guard let content = item["content"] as? [[String: Any]] else {
                continue
            }

            for block in content {
                guard let type = block["type"] as? String,
                    type == "output_text",
                    let text = block["text"] as? String
                else {
                    continue
                }

                let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedText.isEmpty {
                    return trimmedText
                }
            }
        }

        return nil
    }
}

private struct GooglePart: Decodable { let text: String }

private struct GoogleGeminiResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            let parts: [GooglePart]
        }
        let content: Content
    }
    let candidates: [Candidate]
}

private struct AnthropicResponse: Decodable {
    struct Content: Decodable {
        let type: String
        let text: String?
    }
    let content: [Content]
}

extension ResponseObject {
    nonisolated var stetOutputText: String? {
        for item in output {
            guard case .outputMessage(let message) = item else {
                continue
            }

            for content in message.content {
                guard case .outputTextContent(let outputText) = content else {
                    continue
                }

                let text = outputText.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return text
                }
            }
        }

        return nil
    }
}
