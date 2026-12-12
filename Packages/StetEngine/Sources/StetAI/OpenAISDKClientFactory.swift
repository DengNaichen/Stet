import Foundation
import StetCore
import OpenAI

struct OpenAISDKClientFactory: Sendable {
    private let endpoint: OpenAICompatibleProviderEndpointConfiguration
    private let session: URLSession

    nonisolated init(
        endpoint: OpenAICompatibleProviderEndpointConfiguration,
        session: URLSession = .shared
    ) {
        self.endpoint = endpoint
        self.session = session
    }

    nonisolated func makeRequestContext(
        additionalHeaders: [String: String] = [:],
        additionalMiddlewares: [any OpenAIMiddleware] = [],
        timeoutInterval: TimeInterval? = nil
    ) throws -> OpenAISDKRequestContext {
        let responseRecorder = OpenAIHTTPResponseRecorder()
        var middlewares: [any OpenAIMiddleware] = [
            OpenAILoggingMiddleware(provider: endpoint.provider),
            OpenAIResponseRecordingMiddleware(responseRecorder: responseRecorder),
        ]
        middlewares.append(contentsOf: additionalMiddlewares)

        return OpenAISDKRequestContext(
            client: OpenAI(
                configuration: try endpoint.sdkConfiguration(
                    additionalHeaders: additionalHeaders,
                    timeoutInterval: timeoutInterval
                ),
                session: session,
                middlewares: middlewares
            ),
            responseRecorder: responseRecorder,
            provider: endpoint.provider
        )
    }
}

struct OpenAISDKRequestContext {
    let client: OpenAI

    private let responseRecorder: OpenAIHTTPResponseRecorder
    private let provider: DictationProvider

    fileprivate nonisolated init(
        client: OpenAI,
        responseRecorder: OpenAIHTTPResponseRecorder,
        provider: DictationProvider
    ) {
        self.client = client
        self.responseRecorder = responseRecorder
        self.provider = provider
    }

    nonisolated func mapError(_ error: any Error) -> any Error {
        Self.map(
            error,
            responseStatusCode: responseRecorder.statusCode,
            provider: provider
        )
    }

    nonisolated var responseStatusCode: Int? {
        responseRecorder.statusCode
    }

    nonisolated var responseData: Data? {
        responseRecorder.data
    }
    nonisolated static func map(
        _ error: any Error,
        responseStatusCode: Int?,
        provider: DictationProvider
    ) -> any Error {
        if let error = error as? OpenAIError {
            return error
        }

        if let error = error as? APIErrorResponse {
            return OpenAIError.api(
                provider: provider,
                statusCode: responseStatusCode,
                message: error.error.message
            )
        }

        if error is DecodingError {
            if let responseStatusCode, responseStatusCode >= 400 {
                return OpenAIError.api(
                    provider: provider,
                    statusCode: responseStatusCode,
                    message: HTTPURLResponse.localizedString(forStatusCode: responseStatusCode)
                )
            }
            return OpenAIError.invalidResponse(provider: provider)
        }

        return error
    }
}
