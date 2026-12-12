import Foundation
import StetCore

public struct OpenAIRewriteService: TextRewriteService {
    private let transport: CloudProviderTransport

    public nonisolated init(
        configuration: RewriteProviderConfiguration,
        session: URLSession,
        usageRecorder: any APIUsageRecording = APIUsageStore.shared
    ) {
        guard case .remote = configuration.backend else {
            preconditionFailure("OpenAIRewriteService requires a remote rewrite configuration.")
        }

        transport = CloudProviderTransport(configuration: configuration, session: session, usageRecorder: usageRecorder)
    }

    public func prewarm(_ request: TextRewriteRequest) async {
        try? await transport.validateModels()
    }

    public func rewrite(_ request: TextRewriteRequest) async throws -> String {
        try await transport.rewrite(request)
    }
}
