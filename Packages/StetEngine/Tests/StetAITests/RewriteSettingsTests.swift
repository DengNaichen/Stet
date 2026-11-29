import Combine
import Foundation
import StetAI
import StetCore
import Testing

@MainActor
struct RewriteSettingsTests {
    @Test func defaultsAndExplicitOptOutMatchAcrossPlatforms() throws {
        for keys in [RewriteSettingsKeys.macOS, .iOS] {
            let fixture = Fixture()
            let settings = fixture.store(keys: keys)
            #expect(settings.isRewriteEnabled)
            #expect(settings.selectedProvider == .openAI)
            #expect(settings.configurationIfEnabled() == nil)

            try settings.saveAPIKey("test-key", for: .openAI)
            #expect(settings.configurationIfEnabled()?.provider == .openAI)
            settings.isRewriteEnabled = false
            let restored = fixture.store(keys: keys)
            #expect(!restored.isRewriteEnabled)
            #expect(restored.configurationIfEnabled() == nil)
            #expect(restored.snapshot().configuration?.provider == .openAI)
        }
    }

    @Test func platformsAndCatalogDetermineProviderAvailability() throws {
        let fixture = Fixture()
        fixture.defaults.set("apple_intelligence", forKey: "rewrite.provider")
        let mobile = fixture.store(providers: Set(DictationProvider.allCases).subtracting([.appleIntelligence]))
        #expect(mobile.selectedProvider == .openAI)
        #expect(!mobile.availableProviders.contains(.appleIntelligence))
        #expect(!mobile.isProviderEnabled(.appleIntelligence))
        mobile.selectedProvider = .appleIntelligence
        #expect(mobile.selectedProvider == .openAI)
        #expect(!mobile.isProviderEnabled(.qwen))

        let desktop = fixture.store(keys: .macOS)
        desktop.selectedProvider = .appleIntelligence
        #expect(desktop.configurationIfEnabled()?.backend == .appleIntelligence)

        for provider in [DictationProvider.groq, .doubao, .anthropic] {
            let model = RewriteModelDescriptor(id: "test-model", displayName: "Test", enabled: true)
            let entry = RewriteProviderCatalog(
                id: provider.rawValue, enabled: true, defaultModelID: model.id, models: [model])
            let catalog = RewriteModelCatalog(schemaVersion: 1, revision: 1, providers: [entry])
            let enabled = fixture.store(catalogSource: RewriteModelCatalogSource(catalog))
            #expect(enabled.availableProviders.contains(provider))
            enabled.selectedProvider = provider
            try enabled.saveAPIKey("test-key", for: provider)
            #expect(enabled.configurationIfEnabled()?.provider == provider)
            #expect(mobile.selectedProvider == .openAI)
            #expect(!mobile.availableProviders.contains(provider))
            #expect(enabled.selectedProvider == provider)
        }
    }

    @Test func preferenceFallbackRetainsProviderAndModelForCatalogRecovery() async throws {
        let fixture = Fixture()
        let baseline = RewriteModelCatalog.bundled
        let openAI = try #require(baseline.provider(.openAI))
        let deepSeek = try #require(baseline.provider(.deepSeek))
        let alternative = RewriteModelDescriptor(
            id: "alternative", displayName: "Alternative", enabled: true,
            thinkingLevels: [.low, .high], defaultThinkingLevel: .low)
        let next = RewriteModelCatalog(
            schemaVersion: 1, revision: baseline.revision + 1,
            providers: [
                openAI,
                RewriteProviderCatalog(
                    id: deepSeek.id, enabled: true, defaultModelID: deepSeek.defaultModelID,
                    models: deepSeek.models + [alternative]),
            ])
        let data = try JSONEncoder().encode(next)
        let catalog = RewriteModelCatalogStore(fetch: { data })
        let settings = fixture.store(catalogSource: catalog.source)
        fixture.defaults.set("  alternative\n", forKey: "rewrite.model.deepseek")
        settings.selectedProvider = .deepSeek
        #expect(settings.selection.preferredModelID == alternative.id)
        #expect(settings.selection.resolvedModelID == deepSeek.defaultModelID)
        #expect(settings.selection.thinkingLevel == .off)
        var states = [RewriteModelCatalogStore.RefreshState]()
        let observation = catalog.$refreshState.sink { states.append($0) }
        defer { observation.cancel() }
        await catalog.refresh()
        #expect(states == [.idle, .checking, .updated])
        #expect(settings.selection.resolvedModelID == alternative.id)
        #expect(settings.selection.thinkingLevel == .low)

        settings.selectThinkingLevel(.high)
        settings.selectModel(" \(deepSeek.defaultModelID) ")
        #expect(settings.selection.resolvedModelID == deepSeek.defaultModelID)
        #expect(settings.selection.thinkingLevel == .off)
        settings.selectModel(alternative.id)
        settings.selectedProvider = .openAI
        #expect(settings.selection.thinkingLevel == openAI.models.first?.defaultThinkingLevel)
        settings.selectedProvider = .deepSeek
        try settings.saveAPIKey(" test-key ", for: .deepSeek)
        #expect(settings.configurationIfEnabled()?.model == alternative.id)
        #expect(settings.configurationIfEnabled()?.thinkingLevel == .high)
    }

    @Test func legacyIOSModelMigrationIsIdempotentAndKeepsExistingPreference() throws {
        let fixture = Fixture()
        let settings = fixture.store()
        settings.selectedProvider = .deepSeek
        let id = try #require(RewriteModelCatalog.bundled.provider(.deepSeek)?.defaultModelID)
        fixture.defaults.set("  \(id)\n", forKey: RewriteSettingsKeys.legacyIOSModel)
        settings.migrateLegacyModelIfNeeded()
        #expect(settings.selection.preferredModelID == id)
        #expect(fixture.defaults.string(forKey: RewriteSettingsKeys.legacyIOSModel) == nil)
        fixture.defaults.set("late-legacy-value", forKey: RewriteSettingsKeys.legacyIOSModel)
        settings.migrateLegacyModelIfNeeded()
        #expect(settings.selection.preferredModelID == id)

        let existing = Fixture()
        let restored = existing.store()
        existing.defaults.set("per-provider-value", forKey: "rewrite.model.openai")
        existing.defaults.set("legacy-value", forKey: RewriteSettingsKeys.legacyIOSModel)
        restored.migrateLegacyModelIfNeeded()
        #expect(restored.selection.preferredModelID == "per-provider-value")
    }

    @Test func keychainAndCustomEndpointNormalizeInput() throws {
        let fixture = Fixture()
        let settings = fixture.store()
        try settings.saveAPIKey(" \nsecret ", for: .openAI)
        let account = DictationCredentialAccount.apiKey(for: .openAI)
        #expect(try fixture.secrets.loadString(forAccount: account) == "secret")
        try settings.saveAPIKey(" \n ", for: .openAI)
        #expect(try fixture.secrets.loadString(forAccount: account) == nil)

        settings.selectedProvider = .custom
        settings.customEndpoint = .init(
            baseURL: " http://localhost:11434 ", modelID: " \nmy-model ",
            discoveredModels: [" my-model", "", "my-model"])
        #expect(settings.customEndpoint.discoveredModels == ["my-model"])
        let configuration = try #require(settings.configurationIfEnabled())
        #expect(configuration.model == "my-model")
        guard case .remote(let endpoint) = configuration.backend else {
            Issue.record("Expected an OpenAI-compatible endpoint.")
            return
        }
        #expect(endpoint.apiKey.isEmpty)
        #expect(endpoint.baseURL.absoluteString == "http://localhost:11434/v1")
    }

    @Test func validationTrimsInputAndOnlySavesWhenRequested() async throws {
        let fixture = Fixture()
        let settings = fixture.store()
        try settings.saveAPIKey("saved", for: .openAI)
        let validation = PendingValidation()
        let editor = RewriteCredentialEditor(settings: settings, provider: .openAI, validator: validation)
        editor.apiKeyInput = ""
        await editor.validate(saveOnSuccess: true)
        #expect(editor.validationState == .failed("Enter an API key first."))
        editor.apiKeyInput = "  draft\n"

        let task = Task { await editor.validate(saveOnSuccess: false) }
        let submitted = await validation.waitForRequest()
        #expect(submitted == "draft")
        #expect(editor.validationState == .validating)
        await validation.finish()
        await task.value
        #expect(editor.validationState == .success)
        #expect(try settings.loadAPIKey(for: .openAI) == "saved")
        #expect(editor.saveAPIKey())
        #expect(try settings.loadAPIKey(for: .openAI) == "draft")
    }

    @Test func staleValidationCannotSaveAnEditedKeyOrAnotherProvidersDraft() async throws {
        let fixture = Fixture()
        let settings = fixture.store()
        let validation = PendingValidation()
        let editor = RewriteCredentialEditor(settings: settings, provider: .openAI, validator: validation)
        editor.apiKeyInput = "old-draft"
        let task = Task { await editor.validate(saveOnSuccess: true) }
        _ = await validation.waitForRequest()
        editor.apiKeyInput = "new-draft"
        editor.refreshSyncedAPIKey(for: .deepSeek)
        editor.apiKeyInput = "deepseek-draft"
        await validation.finish()
        await task.value
        #expect(editor.validationState == .idle)
        #expect(editor.apiKeyInput == "deepseek-draft")
        #expect(try settings.loadAPIKey(for: .openAI).isEmpty)
        #expect(try settings.loadAPIKey(for: .deepSeek).isEmpty)
    }

    @Test func syncRefreshPreservesUnsavedEditsAndFollowsSavedBaseline() throws {
        let fixture = Fixture()
        let settings = fixture.store()
        let editor = RewriteCredentialEditor(settings: settings, provider: .openAI)
        try settings.saveAPIKey("synced", for: .openAI)
        editor.refreshSyncedAPIKey(for: .openAI)
        #expect(editor.apiKeyInput == "synced")
        editor.apiKeyInput = "unsaved"
        try settings.saveAPIKey("newer", for: .openAI)
        editor.refreshSyncedAPIKey(for: .openAI)
        #expect(editor.apiKeyInput == "unsaved")
        #expect(editor.saveAPIKey())
        try settings.saveAPIKey("latest", for: .openAI)
        editor.refreshSyncedAPIKey(for: .openAI)
        #expect(editor.apiKeyInput == "latest")
    }

    @Test func customDiscoverySelectsFirstModelAndPreservesExplicitSelection() async throws {
        let fixture = Fixture()
        let settings = fixture.store()
        settings.selectedProvider = .custom
        let probe = RecordingProbe()
        let editor = RewriteCredentialEditor(settings: settings, provider: .custom, modelProbe: probe)
        editor.apiKeyInput = " test-key "
        editor.editCustomBaseURL("localhost:11434")
        await editor.validate(saveOnSuccess: false)
        #expect(await probe.url?.absoluteString == "https://localhost:11434/v1")
        #expect(await probe.key == "test-key")
        #expect(editor.validationState == .success)
        #expect(editor.customEndpoint.modelID == "first")
        #expect(editor.customEndpoint.discoveredModels == ["first", "second"])
        #expect(settings.customModelID.isEmpty)
        #expect(try settings.loadAPIKey(for: .custom).isEmpty)

        editor.customEndpoint.modelID = " second "
        await editor.validate(saveOnSuccess: true)
        #expect(editor.validationState == .success)
        #expect(settings.customModelID == "second")
        #expect(settings.configurationIfEnabled()?.model == "second")
        #expect(try settings.loadAPIKey(for: .custom) == "test-key")

        editor.editCustomBaseURL("another.example.com")
        #expect(editor.customEndpoint.modelID.isEmpty)
        #expect(editor.customEndpoint.discoveredModels.isEmpty)
        #expect(editor.validationState == .idle)
        await editor.validate(saveOnSuccess: false)
        #expect(editor.customEndpoint.modelID == "first")
        #expect(settings.customModelID == "second")
    }

    @Test func invalidCredentialAndKeychainFailuresUseSharedMessages() async throws {
        let fixture = Fixture()
        let settings = fixture.store()
        let rejected = RewriteCredentialEditor(
            settings: settings, provider: .openAI, validator: StubValidator(reject: true))
        rejected.apiKeyInput = "rejected"
        await rejected.validate(saveOnSuccess: true)
        #expect(rejected.validationState == .failed("The API key couldn't be validated. Check it and try again."))
        #expect(try settings.loadAPIKey(for: .openAI).isEmpty)

        let editor = RewriteCredentialEditor(
            settings: settings, provider: .openAI, validator: StubValidator(reject: false))
        editor.apiKeyInput = "validated"
        fixture.secrets.failSaves()
        #expect(!editor.saveAPIKey())
        let expected = RewriteCredentialEditor.ValidationState.failed("Could not save the API key to Keychain: denied")
        #expect(editor.validationState == expected)
        await editor.validate(saveOnSuccess: true)
        #expect(editor.validationState == expected)
    }
}

private final class Fixture {
    private let name: String
    let defaults: UserDefaults
    let secrets = TestSecrets()

    init() {
        name = "RewriteSettingsTests.\(UUID())"
        defaults = UserDefaults(suiteName: name)!
    }

    deinit { defaults.removePersistentDomain(forName: name) }

    func store(
        keys: RewriteSettingsKeys = .iOS,
        providers: Set<DictationProvider> = Set(DictationProvider.allCases),
        catalogSource: RewriteModelCatalogSource = RewriteModelCatalogSource(.bundled)
    ) -> RewriteSettingsStore {
        RewriteSettingsStore(
            defaults: defaults, keys: keys, secretStore: secrets, supportedProviders: providers,
            catalogSource: catalogSource)
    }
}

private final class TestSecrets: DictationSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var rejectsSaves = false

    func failSaves() { lock.withLock { rejectsSaves = true } }
    func loadString(forAccount account: String) throws -> String? { lock.withLock { values[account] } }
    func saveString(_ value: String, forAccount account: String) throws {
        try lock.withLock {
            if rejectsSaves { throw TestFailure.denied }
            values[account] = value
        }
    }
    func deleteString(forAccount account: String) throws { lock.withLock { values[account] = nil } }
}

private enum TestFailure: LocalizedError {
    case denied
    var errorDescription: String? { "denied" }
}

private struct StubValidator: ProviderCredentialValidating {
    let reject: Bool

    func validateCredential(apiKey: String, provider: DictationProvider) async throws {
        if reject { throw TestFailure.denied }
    }
}

private actor PendingValidation: ProviderCredentialValidating {
    private var key: String?
    private var started: CheckedContinuation<String, Never>?
    private var completion: CheckedContinuation<Void, Never>?

    func validateCredential(apiKey: String, provider: DictationProvider) async throws {
        await withCheckedContinuation {
            completion = $0
            key = apiKey
            started?.resume(returning: apiKey)
            started = nil
        }
    }

    func waitForRequest() async -> String {
        if let key { return key }
        return await withCheckedContinuation { started = $0 }
    }

    func finish() {
        completion?.resume()
        completion = nil
    }
}

private actor RecordingProbe: OpenAICompatibleModelProbing {
    private(set) var url: URL?
    private(set) var key: String?

    func listModels(baseURL: URL, apiKey: String) async throws -> [String] {
        url = baseURL
        key = apiKey
        return [" first ", "second", "first"]
    }
}
