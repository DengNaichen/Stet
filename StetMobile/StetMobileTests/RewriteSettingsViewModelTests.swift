import Combine
import Foundation
import Security
import StetAI
import StetCore
import Testing
@testable import StetMobile

struct RewriteSettingsViewModelTests {
    @MainActor
    @Test func catalogMigrationThinkingPreferencesAndManualRefresh() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("deepseek", forKey: "rewrite.provider")
        defaults.set("deepseek-v4-flash", forKey: "rewrite.model")
        let baseline = RewriteModelCatalog.bundled
        let alternative = RewriteModelDescriptor(
            id: "new-model", displayName: "New model", enabled: true,
            thinkingLevels: [.low, .high], defaultThinkingLevel: .low)
        let deepSeek = try #require(baseline.provider(.deepSeek))
        let next = RewriteModelCatalog(
            schemaVersion: 1, revision: baseline.revision + 1,
            providers: baseline.providers.filter { $0.id != deepSeek.id } + [
                RewriteProviderCatalog(
                    id: deepSeek.id, enabled: true, defaultModelID: deepSeek.defaultModelID,
                    models: deepSeek.models + [alternative])
            ])
        let data = try JSONEncoder().encode(next)
        var failUpdate = false
        let catalog = RewriteModelCatalogStore(fetch: {
            if failUpdate { throw URLError(.notConnectedToInternet) }
            return data
        })
        let secretStore = InMemoryDictationSecretStore()
        let settings = RewriteSettingsStore(defaults: defaults, secretStore: secretStore, catalogStore: catalog)
        let vm = RewriteSettingsViewModel(settingsStore: settings)
        #expect(vm.selectedModelID == deepSeek.defaultModelID)
        #expect(defaults.string(forKey: "rewrite.model") == nil)
        #expect(!vm.isProviderEnabled(.glm))
        var states = [RewriteModelCatalogStore.RefreshState]()
        let observation = catalog.$refreshState.sink { states.append($0) }
        defer { observation.cancel() }
        await vm.refreshModelCatalog()
        #expect(states == [.idle, .checking, .updated])
        #expect(vm.catalogRevision == next.revision && vm.availableModels.contains(alternative))
        vm.selectModel(alternative.id)
        #expect(vm.selectedThinkingLevel == .low)
        vm.selectedThinkingLevel = .high
        vm.selectModel(deepSeek.defaultModelID)
        #expect(vm.selectedThinkingLevel == .off)
        vm.selectModel(alternative.id)
        settings.selectedProvider = .google
        vm.onProviderChanged()
        #expect(vm.selectedModelID == baseline.provider(.google)?.defaultModelID)
        settings.selectedProvider = .deepSeek
        vm.onProviderChanged()
        let restored = RewriteSettingsStore(defaults: defaults, secretStore: secretStore, catalogStore: catalog)
        restored.isRewriteEnabled = true
        try restored.saveAPIKey("test-key", for: .deepSeek)
        #expect(restored.configurationIfEnabled()?.model == alternative.id)
        #expect(restored.configurationIfEnabled()?.thinkingLevel == .high)
        await vm.refreshModelCatalog()
        #expect(vm.catalogRefreshState == .upToDate)
        failUpdate = true
        await vm.refreshModelCatalog()
        #expect(vm.catalogRefreshState == .failed)
        #expect(vm.availableModels.contains(alternative) && vm.catalogRevision == next.revision)
    }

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

        let settingsStore = RewriteSettingsStore(
            defaults: defaults,
            secretStore: InMemoryDictationSecretStore(),
            catalogStore: RewriteModelCatalogStore()
        )
        let viewModel = RewriteSettingsViewModel(
            settingsStore: settingsStore,
            speechSettingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            validationService: StubCredentialValidator()
        )

        settingsStore.isRewriteEnabled = false
        #expect(viewModel.rewriteSummary == "Off")

        settingsStore.isRewriteEnabled = true
        settingsStore.selectedProvider = .openAI
        let model = try #require(viewModel.availableModels.first)
        viewModel.selectModel(model.id)
        #expect(viewModel.rewriteSummary == model.displayName)

        settingsStore.selectedProvider = .custom
        settingsStore.customModelID = "  my-local-model  "
        #expect(viewModel.rewriteSummary == "my-local-model")
    }

    @MainActor
    @Test func rewriteEnabledDefaultsToTrueAndRespectsExplicitDisable() throws {
        let suiteName = "RewriteDefaultEnabledTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryDictationSecretStore()

        let store = RewriteSettingsStore(
            defaults: defaults,
            secretStore: secretStore,
            catalogStore: RewriteModelCatalogStore()
        )
        #expect(store.isRewriteEnabled == true)
        #expect(store.configurationIfEnabled() == nil)

        try store.saveAPIKey("sk-test", for: .openAI)
        #expect(store.configurationIfEnabled() != nil)

        store.isRewriteEnabled = false
        let reloaded = RewriteSettingsStore(
            defaults: defaults,
            secretStore: secretStore,
            catalogStore: RewriteModelCatalogStore()
        )
        #expect(reloaded.isRewriteEnabled == false)
        reloaded.reloadFromDefaults()
        #expect(reloaded.isRewriteEnabled == false)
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
        let secretStore = InMemoryDictationSecretStore(onLoad: { continuation.yield(Thread.isMainThread) })
        let settings = RewriteSettingsStore(defaults: defaults, secretStore: secretStore)
        settings.isRewriteEnabled = true
        settings.selectedProvider = .openAI
        let processor = SettingsTranscriptPostProcessor(settingsStore: settings)

        processor.prewarm()
        var iterator = reads.makeAsyncIterator()
        #expect(await iterator.next() == false)
    }

    @MainActor
    @Test func rewriteSettingsStoreUsesSharedCredentialAccount() throws {
        let suiteName = "RewriteSettingsStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryDictationSecretStore()

        let store = RewriteSettingsStore(defaults: defaults, secretStore: secretStore)
        try store.saveAPIKey("  sk-shared-openai  ", for: .openAI)

        let expectedAccount = DictationCredentialAccount.apiKey(for: .openAI)
        #expect(try secretStore.loadString(forAccount: expectedAccount) == "sk-shared-openai")
        #expect(store.loadAPIKey(for: .openAI) == "sk-shared-openai")
        #expect(store.lastKeychainError == nil)

        try store.saveAPIKey("   ", for: .openAI)
        #expect(try secretStore.loadString(forAccount: expectedAccount) == nil)
        #expect(store.loadAPIKey(for: .openAI) == nil)
    }

    @MainActor
    @Test func refreshSyncedAPIKeyUpdatesInputWithoutClobberingUnsavedEdits() throws {
        let suiteName = "RewriteSettingsSyncRefreshTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryDictationSecretStore()
        let settingsStore = RewriteSettingsStore(defaults: defaults, secretStore: secretStore)
        let speechStore = SpeechRecognitionSettingsStore(defaults: defaults)
        let viewModel = RewriteSettingsViewModel(
            settingsStore: settingsStore,
            speechSettingsStore: speechStore,
            validationService: StubCredentialValidator()
        )

        #expect(viewModel.apiKeyInput.isEmpty)

        // Simulate an API key synced from macOS via iCloud Keychain.
        let account = DictationCredentialAccount.apiKey(for: .openAI)
        try secretStore.saveString("sk-from-mac", forAccount: account)
        viewModel.refreshSyncedAPIKey()
        #expect(viewModel.apiKeyInput == "sk-from-mac")

        // Unsaved user typing must not be overwritten on foreground refresh.
        viewModel.apiKeyInput = "sk-local-draft"
        try secretStore.saveString("sk-newer-from-mac", forAccount: account)
        viewModel.refreshSyncedAPIKey()
        #expect(viewModel.apiKeyInput == "sk-local-draft")

        // Saving updates the synced baseline so later remote updates apply again.
        viewModel.saveAPIKey()
        #expect(try secretStore.loadString(forAccount: account) == "sk-local-draft")
        try secretStore.saveString("sk-final-from-mac", forAccount: account)
        viewModel.refreshSyncedAPIKey()
        #expect(viewModel.apiKeyInput == "sk-final-from-mac")
    }

    @MainActor
    @Test func keychainSaveErrorsSurfaceInValidationState() async throws {
        let suiteName = "RewriteSettingsKeychainErrorTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secretStore = InMemoryDictationSecretStore()
        secretStore.saveError = SecretStoreError.unexpectedStatus(errSecAuthFailed)

        let settingsStore = RewriteSettingsStore(defaults: defaults, secretStore: secretStore)
        let speechStore = SpeechRecognitionSettingsStore(defaults: defaults)
        let viewModel = RewriteSettingsViewModel(
            settingsStore: settingsStore,
            speechSettingsStore: speechStore,
            validationService: StubCredentialValidator()
        )

        viewModel.apiKeyInput = "sk-valid-key"
        viewModel.saveAPIKey()

        guard case .failed(let saveMessage) = viewModel.validationState else {
            Issue.record("Expected failed state after Keychain save error")
            return
        }
        #expect(saveMessage.contains("Keychain"))
        #expect(settingsStore.lastKeychainError != nil)

        await viewModel.validateCredential()
        guard case .failed(let validateSaveMessage) = viewModel.validationState else {
            Issue.record("Expected failed state when persisting after validation fails")
            return
        }
        #expect(validateSaveMessage.contains("Keychain"))
    }
}

private final class InMemoryDictationSecretStore: DictationSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    var loadError: Error?
    var saveError: Error?
    var deleteError: Error?
    private let onLoad: (@Sendable () -> Void)?

    init(onLoad: (@Sendable () -> Void)? = nil) { self.onLoad = onLoad }

    func loadString(forAccount account: String) throws -> String? {
        onLoad?()
        lock.lock()
        defer { lock.unlock() }
        if let loadError {
            throw loadError
        }
        return values[account]
    }

    func saveString(_ value: String, forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let saveError {
            throw saveError
        }
        values[account] = value
    }

    func deleteString(forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        if let deleteError {
            throw deleteError
        }
        values.removeValue(forKey: account)
    }
}

private struct StubCredentialValidator: ProviderCredentialValidating {
    let errorToThrow: (any Error)?

    init(errorToThrow: (any Error)? = nil) {
        self.errorToThrow = errorToThrow
    }

    func validateCredential(apiKey _: String, provider _: DictationProvider) async throws {
        if let errorToThrow {
            throw errorToThrow
        }
    }
}
