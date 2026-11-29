import Foundation
import StetCore
import StetRewrite

public struct GoogleRewriteService: TextRewriteService {
    private static let prewarmTimeoutInterval: TimeInterval = 10

    private let apiKey: String
    private let model: String
    private let session: URLSession
    private let thinkingLevel: RewriteThinkingLevel?
    private let usageRecorder: any APIUsageRecording

    public nonisolated init(
        apiKey: String,
        model: String,
        thinkingLevel: RewriteThinkingLevel?,
        session: URLSession,
        usageRecorder: any APIUsageRecording = APIUsageStore.shared
    ) {
        self.apiKey = apiKey
        self.model = model
        self.session = session
        self.thinkingLevel = thinkingLevel
        self.usageRecorder = usageRecorder
    }

    public func prewarm(_ request: TextRewriteRequest) async {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty,
            let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models?key=\(trimmedKey)")
        else { return }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "GET"
        urlRequest.timeoutInterval = Self.prewarmTimeoutInterval
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")

        _ = try? await session.data(for: urlRequest)
    }

    public func rewrite(_ request: TextRewriteRequest) async throws -> String {
        let prepared = PreparedCloudRewritePayload(request: request)

        let resolvedModel = request.model ?? self.model
        do {
            return try await withRetry(attempts: 3) {
                try await performRewrite(
                    model: resolvedModel,
                    systemPrompt: prepared.systemPrompt,
                    userPrompt: prepared.userPrompt
                )
            }
        } catch {
            APIUsageParser.recordFailure(
                to: usageRecorder,
                error: error,
                provider: .google,
                modelID: resolvedModel,
                feature: .rewrite
            )
            throw error
        }
    }

    private func performRewrite(
        model: String,
        systemPrompt: String,
        userPrompt: String
    ) async throws -> String {
        let urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)"
        guard let url = URL(string: urlString) else {
            throw GoogleError.invalidURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let body = GoogleGeminiRequest(
            contents: [
                GoogleContent(role: "user", parts: [GooglePart(text: userPrompt)])
            ],
            systemInstruction: GoogleContent(role: nil, parts: [GooglePart(text: systemPrompt)]),
            generationConfig: GoogleGenerationConfig(thinkingLevel: thinkingLevel)
        )
        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, response) = try await session.data(for: urlRequest)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleError.invalidResponse
        }

        guard httpResponse.statusCode == 200 else {
            let errorDetail = try? JSONDecoder().decode(GoogleErrorResponse.self, from: data)
            throw GoogleError.apiError(
                statusCode: httpResponse.statusCode,
                message: errorDetail?.error.message ?? "Unknown error"
            )
        }

        let result = try JSONDecoder().decode(GoogleGeminiResponse.self, from: data)
        guard let text = result.candidates.first?.content.parts.first?.text else {
            throw GoogleError.missingContent
        }

        do {
            let decoded = try StructuredRewriteOutputDecoder.decodeText(from: text)
            APIUsageParser.recordSuccess(
                to: usageRecorder,
                responseData: data,
                provider: .google,
                modelID: model,
                feature: .rewrite
            )
            return decoded
        } catch StructuredRewriteOutputError.emptyText {
            throw GoogleError.missingContent
        } catch {
            throw GoogleError.invalidStructuredOutput
        }
    }

    private func withRetry<T>(
        attempts: Int,
        operation: @escaping () async throws -> T
    ) async throws -> T {
        try await CloudRewriteRetryExecutor.execute(
            attempts: attempts,
            shouldRetry: { (failure: GoogleError) in failure.shouldRetry },
            operation: operation
        )
    }
}

private struct GoogleGeminiRequest: Encodable {
    let contents: [GoogleContent]
    let systemInstruction: GoogleContent?
    let generationConfig: GoogleGenerationConfig

    enum CodingKeys: String, CodingKey {
        case contents
        case systemInstruction = "system_instruction"
        case generationConfig
    }
}

private struct GoogleContent: Encodable {
    let role: String?
    let parts: [GooglePart]
}

private struct GooglePart: Encodable, Decodable {
    let text: String
}

private struct GoogleGenerationConfig: Encodable {
    struct ThinkingConfig: Encodable {
        let thinkingLevel: String
    }

    let maxOutputTokens: Int = 4096
    let responseMimeType = "application/json"
    let responseJsonSchema = StructuredRewriteOutput.jsonSchema
    let thinkingConfig: ThinkingConfig?

    init(thinkingLevel: RewriteThinkingLevel?) {
        if let thinkingLevel, [.low, .medium, .high].contains(thinkingLevel) {
            thinkingConfig = ThinkingConfig(thinkingLevel: thinkingLevel.rawValue)
        } else {
            thinkingConfig = nil
        }
    }
}

private struct GoogleGeminiResponse: Decodable {
    struct Candidate: Decodable {
        struct Content: Decodable {
            let parts: [GooglePart]
        }
        let content: Content
    }
    let candidates: [Candidate]
}

private struct GoogleErrorResponse: Decodable {
    struct ErrorDetail: Decodable {
        let message: String
    }
    let error: ErrorDetail
}

public enum GoogleError: Error, LocalizedError, Equatable {
    case invalidURL
    case invalidResponse
    case invalidStructuredOutput
    case apiError(statusCode: Int, message: String)
    case missingContent
    case unknown

    public var shouldRetry: Bool {
        switch self {
        case .apiError(let statusCode, _):
            return statusCode == 429 || (statusCode >= 500 && statusCode <= 599)
        case .invalidResponse:
            return true
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .apiError(let code, let msg):
            return "Google API Error (\(code)): \(msg)"
        case .missingContent:
            return "Gemini response missing text content"
        case .invalidStructuredOutput:
            return "Gemini response did not match the rewrite output schema"
        default:
            return "Google Gemini service encountered an error"
        }
    }
}
