import Foundation
import StetCore

public protocol ProviderCredentialValidating: Sendable {
    func validateCredential(apiKey: String, provider: DictationProvider) async throws
}

public struct ProviderCredentialValidationService: ProviderCredentialValidating, Sendable {
    private let session: URLSession
    private let timeoutInterval: TimeInterval

    public init(
        session: URLSession = .shared,
        timeoutInterval: TimeInterval = 15
    ) {
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    public func validateCredential(apiKey: String, provider: DictationProvider) async throws {
        let backend: RewriteExecutionBackend
        switch provider {
        case .custom, .appleIntelligence: return
        case .google: backend = .google(apiKey: apiKey)
        case .anthropic: backend = .anthropic(apiKey: apiKey)
        default: backend = .remote(.init(provider: provider, apiKey: apiKey))
        }
        let transport = CloudProviderTransport(
            configuration: .init(provider: provider, model: "", backend: backend),
            session: session, usageRecorder: APIUsageStore.shared)
        try await transport.validateModels(timeout: timeoutInterval)
    }
}
