import Speech
import os
import Foundation
import StetAI
import StetCore

struct DictationPipeline: Sendable {
    let transcriptionService: any AudioFileTranscriptionService
    let transcriptionLanguageCode: String?
    let promptProvider: (@Sendable () async -> String?)?
    let rewriteExecutor: CloudRewriteExecutor
    let rewriteConfiguration: RewriteProviderConfiguration?
    var rewriteProvider: DictationProvider? { rewriteConfiguration?.provider }
    let preferredSpellings: [String]
    let recordsNoHotwordTranscript: Bool
    let injectedHotwords: [HotwordLearningTerm]
}

struct DictationPipelineFactory: Sendable {
    var makeLocalTranscriptionService: @Sendable () throws -> any AudioFileTranscriptionService
    var recordsNoHotwordTranscript: Bool?
    private let rewriteExecutor: CloudRewriteExecutor

    init(
        makeLocalTranscriptionService: @escaping @Sendable () throws -> any AudioFileTranscriptionService,
        makeRewriteService:
            @escaping @Sendable (
                RewriteProviderConfiguration,
                URLSession
            ) -> any TextRewriteService,
        recordsNoHotwordTranscript: Bool? = false,
        networkSession: URLSession = URLSession(configuration: .ephemeral)
    ) {
        self.makeLocalTranscriptionService = makeLocalTranscriptionService
        self.rewriteExecutor = CloudRewriteExecutor(session: networkSession, makeService: makeRewriteService)
        self.recordsNoHotwordTranscript = recordsNoHotwordTranscript
    }

    static func live(configuration: any ModelStorageConfiguration = UserDefaultsModelStorage()) -> Self {
        DictationPipelineFactory(
            makeLocalTranscriptionService: {
                try Self.makeLiveLocalTranscriptionService(configuration: configuration)
            },
            makeRewriteService: Self.makeLiveRewriteService,
            recordsNoHotwordTranscript: nil
        )
    }

    nonisolated static func makeLiveRewriteService(_ configuration: RewriteProviderConfiguration, _ session: URLSession)
        -> any TextRewriteService
    {
        CloudRewriteServiceFactory.make(configuration: configuration, session: session) {
            if #available(macOS 26.0, *) {
                return AppleIntelligenceRewriteService()
            } else {
                return UnavailableRewriteService(message: "Apple Intelligence requires macOS 26.0 or newer.")
            }
        }
    }

    func makePipeline(
        from snapshot: DictationSettingsSnapshot
    ) async throws -> DictationPipeline {
        let transcriptionService = try makeLocalTranscriptionService()
        let preferredSpellings = snapshot.personalDictionary
        let rawRecords =
            snapshot.personalDictionaryRecords.isEmpty
            ? FunASRNanoHotwordPrompt.records(from: preferredSpellings)
            : snapshot.personalDictionaryRecords
        let rankedRecords = DictionaryTermRanker.rankedActiveRecords(
            from: rawRecords,
            stats: snapshot.personalDictionaryTermStats
        )
        let excludedHotwordKeys = Set(HotwordLearningReviewStore().excludedTerms().map { $0.lowercased() })
        let injectableRecords = rankedRecords.filter { !excludedHotwordKeys.contains($0.term.lowercased()) }
        let injectedHotwords: [HotwordLearningTerm] =
            snapshot.transcriptionEngine == .funASRNano
            ? FunASRNanoHotwordPrompt.selectedRecords(
                from: injectableRecords,
                preservingOrder: true
            ).map {
                HotwordLearningTerm(term: $0.term, source: $0.source)
            } : []
        let promptProvider = Self.makePromptProvider(
            records: injectableRecords,
            engine: snapshot.transcriptionEngine,
            preservingOrder: true
        )
        return DictationPipeline(
            transcriptionService: transcriptionService,
            transcriptionLanguageCode: snapshot.transcriptionPrimaryLanguage,
            promptProvider: promptProvider,
            rewriteExecutor: rewriteExecutor,
            rewriteConfiguration: snapshot.isRewriteEnabled ? snapshot.rewriteProviderConfiguration : nil,
            preferredSpellings: preferredSpellings,
            recordsNoHotwordTranscript: recordsNoHotwordTranscript
                ?? (snapshot.transcriptionEngine == .funASRNano),
            injectedHotwords: injectedHotwords
        )
    }

    /// Instantiates the local engine selected in settings.
    nonisolated static func makeLiveLocalTranscriptionService(
        configuration: any ModelStorageConfiguration = UserDefaultsModelStorage()
    ) throws -> any AudioFileTranscriptionService {
        let stored = configuration.transcriptionEngine
        let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
            category: "PipelineFactory"
        )
        logger.info("DictationPipelineFactory selected local engine=\(stored.rawValue)")

        switch stored {
        case .appleSpeech:
            if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
                return AppleSpeechTranscriptionService()
            }
            logger.warning("Apple Speech is unavailable; falling back to Fun-ASR Nano.")
            return try FunASRNanoTranscriptionService()
        case .fluidAudio:
            do {
                return try FluidAudioTranscriptionService()
            } catch {
                logger.warning(
                    "Selected transcription engine unavailable (\(error.localizedDescription)); falling back to Fun-ASR Nano."
                )
                return try FunASRNanoTranscriptionService()
            }
        case .funASRNano:
            return try FunASRNanoTranscriptionService()
        }
    }

    nonisolated static func makeTranscriptionPrompt(
        preferredSpellings: [String]
    ) -> String? {
        makeTranscriptionPrompt(
            records: FunASRNanoHotwordPrompt.records(from: preferredSpellings),
            engine: .fluidAudio
        )
    }

    nonisolated static func makeTranscriptionPrompt(
        records: [GlossaryEntry],
        engine: StoredTranscriptionEngine,
        preservingOrder: Bool = false
    ) -> String? {
        switch engine {
        case .funASRNano:
            return FunASRNanoHotwordPrompt.makePrompt(from: records, preservingOrder: preservingOrder)
        case .fluidAudio:
            guard !records.isEmpty else { return nil }
            return records.map(\.term).joined(separator: ", ")
        case .appleSpeech:
            // Apple Speech does not consume prompts, but using Nano's prompt here
            // preserves dictionary/hotword behavior when Apple Speech falls back
            // to Fun-ASR Nano at runtime.
            return FunASRNanoHotwordPrompt.makePrompt(from: records, preservingOrder: preservingOrder)
        }
    }

    private nonisolated static func makePromptProvider(
        records: [GlossaryEntry],
        engine: StoredTranscriptionEngine,
        preservingOrder: Bool = false
    ) -> (@Sendable () async -> String?)? {
        guard
            let prompt = makeTranscriptionPrompt(
                records: records,
                engine: engine,
                preservingOrder: preservingOrder
            )
        else {
            return nil
        }

        return { prompt }
    }
}
