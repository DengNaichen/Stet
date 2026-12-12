import Foundation
import os
import StetCore

public extension RewriteProviderConfiguration {
    nonisolated var minimumEffortForGlossaryLearning: RewriteProviderConfiguration {
        let minimumLevel: RewriteThinkingLevel?
        switch provider {
        case .deepSeek:
            minimumLevel = .off
        case .openAI:
            minimumLevel = .minimal
        case .google:
            minimumLevel = .low
        default:
            minimumLevel = nil
        }

        return RewriteProviderConfiguration(
            provider: provider,
            model: model,
            backend: backend,
            thinkingLevel: minimumLevel
        )
    }
}

public struct CloudGlossaryLearningService: GlossaryLearningService {
    public static let defaultTimeoutInterval: TimeInterval = 10
    private static let logger = Logger(subsystem: "NaichengDeng.Stet", category: "GlossaryLearning")

    private let configuration: RewriteProviderConfiguration
    private let session: URLSession
    private let timeoutInterval: TimeInterval
    private let usageRecorder: any APIUsageRecording

    public nonisolated init(
        configuration: RewriteProviderConfiguration,
        session: URLSession = .shared,
        timeoutInterval: TimeInterval = CloudGlossaryLearningService.defaultTimeoutInterval,
        usageRecorder: any APIUsageRecording = APIUsageStore.shared
    ) {
        self.configuration = configuration.minimumEffortForGlossaryLearning
        self.session = session
        self.timeoutInterval = timeoutInterval
        self.usageRecorder = usageRecorder
    }

    public func extractTerms(from pair: CorrectionEditPair) async throws -> [String] {
        let start = ProcessInfo.processInfo.systemUptime
        Self.logger.notice(
            "GlossaryLearning request provider=\(configuration.provider.rawValue, privacy: .public) model=\(configuration.model, privacy: .public) thinkingLevel=\(configuration.thinkingLevel?.rawValue ?? "none", privacy: .public) originalChars=\(pair.original.count, privacy: .public) editedChars=\(pair.edited.count, privacy: .public)"
        )

        do {
            if case .appleIntelligence = configuration.backend { return [] }
            let transport = CloudProviderTransport(
                configuration: configuration, session: session, usageRecorder: usageRecorder)
            let rawOutput = try await transport.send(
                .init(
                    feature: .glossaryLearning, model: configuration.model,
                    system: GlossaryLearningPrompt.systemPrompt, user: GlossaryLearningPrompt.userPrompt(for: pair),
                    cacheKey: GlossaryLearningPrompt.cacheAffinityKey, timeout: timeoutInterval))
            let evaluation = try GlossaryLearningOutputDecoder.decodeEvaluation(from: rawOutput, pair: pair)
            let durationMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
            Self.logger.notice(
                "GlossaryLearning response provider=\(configuration.provider.rawValue, privacy: .public) model=\(configuration.model, privacy: .public) durationMs=\(durationMs, privacy: .public) decision=\(evaluation.decision.rawValue, privacy: .public) candidates=\(evaluation.candidateCount, privacy: .public) accepted=\(evaluation.acceptedTerms.count, privacy: .public) reason=\(evaluation.reason, privacy: .private)"
            )
            return evaluation.acceptedTerms
        } catch {
            let durationMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
            Self.logger.warning(
                "GlossaryLearning failed provider=\(configuration.provider.rawValue, privacy: .public) model=\(configuration.model, privacy: .public) durationMs=\(durationMs, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
            )
            throw error
        }
    }
}
