import Foundation
import StetCore
import Testing

@testable import Stet
@testable import StetAI

@MainActor
@Suite("Provider Credential Validation", .serialized)
struct ProviderCredentialValidationServiceTests {
    @Test(arguments: [
        (DictationProvider.openAI, "sk-openai", "api.openai.com", "/v1/models"),
        (.groq, "gsk-live", "api.groq.com", "/openai/v1/models"),
        (.deepSeek, "dsk-live", "api.deepseek.com", "/v1/models"),
    ])
    func validatesThroughModelsEndpoint(provider: DictationProvider, key: String, host: String, path: String)
        async throws
    {
        let session = URLProtocolStub.makeSession { request in
            let requestURL = try #require(request.url)
            let components = try #require(URLComponents(url: requestURL, resolvingAgainstBaseURL: false))
            #expect(request.httpMethod == "GET")
            #expect(components.scheme == "https")
            #expect(components.host == host)
            #expect(components.path == path)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
            #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")

            let response = HTTPURLResponse(url: requestURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"object":"list","data":[]}"#.utf8))
        }
        let service = ProviderCredentialValidationService(session: session)

        try await service.validateCredential(apiKey: key, provider: provider)
    }

    @Test func validationRejectsMissingKeyBeforeMakingRequest() async {
        let service = ProviderCredentialValidationService(session: URLProtocolStub.makeSession())

        await #expect(throws: OpenAIError.missingAPIKey(provider: .openAI)) {
            try await service.validateCredential(apiKey: "   ", provider: .openAI)
        }
    }

    @Test func validationMapsProviderStatusCode() async {
        let session = URLProtocolStub.makeSession { request in
            let response = HTTPURLResponse(
                url: try #require(request.url),
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data(#"{"error":{"message":"bad key"}}"#.utf8))
        }
        let service = ProviderCredentialValidationService(session: session)

        await #expect(throws: OpenAIError.api(provider: .openAI, statusCode: 401, message: "bad key")) {
            try await service.validateCredential(apiKey: "sk-bad", provider: .openAI)
        }
    }
}
