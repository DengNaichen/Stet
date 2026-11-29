import StetAI
import StetCore
import StetRewrite

struct TranscriptPostProcessOutcome: Equatable, Sendable {
    let text: String
    let didRewrite: Bool
    var durationMs: Int?
}

@MainActor
protocol TranscriptPostProcessing: AnyObject {
    var isAvailable: Bool { get }
    func prewarm()
    func processWithOutcome(_ transcript: String, languageCode: String?) async -> TranscriptPostProcessOutcome
    func recordDictionaryHits(in finalText: String)
}

extension TranscriptPostProcessing {
    func prewarm() {}
}

@MainActor
final class SettingsTranscriptPostProcessor: TranscriptPostProcessing {
    private let settingsStore: RewriteSettingsStore
    private let executor: CloudRewriteExecutor
    private let dictionary: any DictionaryTermsProviding

    init(
        settingsStore: RewriteSettingsStore,
        dictionary: any DictionaryTermsProviding = AppGroupDictionaryReader(),
        executor: CloudRewriteExecutor = CloudRewriteExecutor()
    ) {
        self.settingsStore = settingsStore
        self.dictionary = dictionary
        self.executor = executor
    }

    var isAvailable: Bool {
        settingsStore.configurationIfEnabled() != nil
    }

    func prewarm() {
        guard let resolve = settingsStore.prewarmConfiguration() else { return }
        Task.detached(priority: .utility) { [executor] in
            guard let configuration = resolve() else { return }
            await executor.prewarm(configuration: configuration, request: .cleanup("", audience: .human))
        }
    }

    func processWithOutcome(_ transcript: String, languageCode: String?) async -> TranscriptPostProcessOutcome {
        guard let configuration = settingsStore.configurationIfEnabled() else {
            return TranscriptPostProcessOutcome(text: transcript, didRewrite: false)
        }

        let preferredSpellings = dictionary.loadIsEnabled() ? dictionary.loadRewritePreferredSpellings() : []
        let result = await executor.execute(
            configuration: configuration,
            request: .cleanup(
                transcript,
                audience: .human,
                preferredSpellings: preferredSpellings,
                languageCode: languageCode
            ))
        return TranscriptPostProcessOutcome(
            text: result.text, didRewrite: result.didRewrite, durationMs: result.durationMs)
    }

    func recordDictionaryHits(in finalText: String) {
        dictionary.recordTranscriptHits(in: finalText)
    }
}
