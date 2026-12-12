import Foundation
import StetCore

public struct GoogleRewriteService: TextRewriteService {
    private let transport: CloudProviderTransport

    public nonisolated init(
        apiKey: String,
        model: String,
        thinkingLevel: RewriteThinkingLevel?,
        session: URLSession,
        usageRecorder: any APIUsageRecording = APIUsageStore.shared
    ) {
        transport = CloudProviderTransport(
            configuration: .init(
                provider: .google, model: model, backend: .google(apiKey: apiKey), thinkingLevel: thinkingLevel),
            session: session, usageRecorder: usageRecorder)
    }

    public func prewarm(_ request: TextRewriteRequest) async {
        try? await transport.validateModels()
    }

    public func rewrite(_ request: TextRewriteRequest) async throws -> String {
        try await transport.rewrite(request)
    }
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
