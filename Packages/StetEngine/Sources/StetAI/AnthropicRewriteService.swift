import Foundation
import StetCore

public struct AnthropicRewriteService: TextRewriteService {
    private let transport: CloudProviderTransport

    public nonisolated init(
        apiKey: String,
        model: String,
        baseURL: URL = URL(string: "https://api.anthropic.com/v1/messages")!,
        session: URLSession,
        usageRecorder: any APIUsageRecording = APIUsageStore.shared
    ) {
        transport = CloudProviderTransport(
            configuration: .init(provider: .anthropic, model: model, backend: .anthropic(apiKey: apiKey)),
            session: session, usageRecorder: usageRecorder, anthropicURL: baseURL)
    }

    public func prewarm(_ request: TextRewriteRequest) async {
        try? await transport.validateModels()
    }

    public func rewrite(_ request: TextRewriteRequest) async throws -> String {
        try await transport.rewrite(request)
    }
}

public enum AnthropicError: Error, LocalizedError {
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
            return "Anthropic API Error (\(code)): \(msg)"
        case .missingContent:
            return "Anthropic response missing text content"
        case .invalidStructuredOutput:
            return "Anthropic response did not match the rewrite output schema"
        default:
            return "Anthropic service encountered an error"
        }
    }
}
