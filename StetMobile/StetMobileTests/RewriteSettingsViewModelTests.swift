import Foundation
import StetAI
import StetCore
import Testing
@testable import StetMobile

struct RewriteSettingsViewModelTests {
    @MainActor
    @Test func dictationEngineIsAppleSpeechOnly() {
        let suiteName = "MobileDictationSettingsStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("senseVoice", forKey: "dictation.engine")

        #expect(MobileDictationEngine.allCases == [.appleSpeech])
        #expect(MobileDictationSettingsStore(defaults: defaults).selectedEngine == .appleSpeech)
        #expect(defaults.string(forKey: "dictation.engine") == "appleSpeech")
    }

    @MainActor
    @Test func speechLanguageSelectionSurvivesStoreRecreation() {
        let suiteName = "SpeechRecognitionSettingsStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SpeechRecognitionSettingsStore(defaults: defaults)
        store.selectedLanguage = .japanese

        let reloadedStore = SpeechRecognitionSettingsStore(defaults: defaults)
        #expect(reloadedStore.selectedLanguage == .japanese)
        #expect(reloadedStore.assetStatus == .checking)
    }

    @MainActor
    @Test func rewriteSummaryReflectsEnabledStateAndModelSelection() throws {
        let suiteName = "RewriteSummaryTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let catalog = RewriteModelCatalogStore()
        let settingsStore = RewriteSettingsStore(
            defaults: defaults, keys: .iOS, secretStore: EmptySecretStore(),
            supportedProviders: [.openAI, .custom], catalogSource: catalog.source)
        let viewModel = RewriteSettingsViewModel(
            settingsStore: settingsStore,
            speechSettingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            catalogStore: catalog)

        viewModel.isRewriteEnabled = false
        #expect(viewModel.rewriteSummary == "Off")

        viewModel.isRewriteEnabled = true
        viewModel.selectedProvider = .openAI
        let model = try #require(viewModel.availableModels.first)
        viewModel.selectModel(model.id)
        #expect(viewModel.rewriteSummary == model.displayName)

        viewModel.selectedProvider = .custom
        viewModel.customModelID = "  my-local-model  "
        #expect(viewModel.rewriteSummary == "my-local-model")
    }

    @MainActor
    @Test func retiredWhisperModelIsRemoved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StetRetiredModelCleanupTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let modelDirectory =
            directory
            .appendingPathComponent("Stet", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("Whisper", isDirectory: true)
        try FileManager.default.createDirectory(
            at: modelDirectory,
            withIntermediateDirectories: true
        )
        let modelURL = modelDirectory.appendingPathComponent("model.bin")
        try Data([1]).write(to: modelURL)

        RetiredDictationModelCleanup.removeWhisperModel(
            from: directory,
            fileManager: .default
        )

        #expect(!FileManager.default.fileExists(atPath: modelDirectory.path))
        #expect(FileManager.default.fileExists(atPath: directory.path))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func rewritePrewarmReadsCredentialsOffTheMainThread() async throws {
        let suiteName = "RewritePrewarmTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let (reads, continuation) = AsyncStream<Bool>.makeStream()
        let settings = RewriteSettingsStore(
            defaults: defaults, keys: .iOS,
            secretStore: EmptySecretStore(onLoad: { continuation.yield(Thread.isMainThread) }),
            supportedProviders: [.openAI], catalogSource: RewriteModelCatalogSource(.bundled))
        let processor = SettingsTranscriptPostProcessor(settingsStore: settings)

        processor.prewarm()
        var iterator = reads.makeAsyncIterator()
        #expect(await iterator.next() == false)
    }

}

private struct EmptySecretStore: DictationSecretStore {
    var onLoad: (@Sendable () -> Void)? = nil

    func loadString(forAccount account: String) throws -> String? {
        onLoad?()
        return nil
    }
    func saveString(_ value: String, forAccount account: String) throws {}
    func deleteString(forAccount account: String) throws {}
}
