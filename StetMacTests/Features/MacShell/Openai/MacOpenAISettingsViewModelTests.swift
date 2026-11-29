#if os(macOS)
    import Foundation
    import StetAI
    import StetCore
    import Testing

    @testable import Stet

    @MainActor
    @Suite("Mac OpenAI Settings View Model", .serialized)
    struct MacOpenAISettingsViewModelTests {
        @Test func providerAvailabilityUsesInjectedCatalog() throws {
            let baseline = RewriteModelCatalog.bundled
            let qwen = try #require(baseline.provider(.qwen))
            let enabled = RewriteProviderCatalog(
                id: qwen.id, enabled: true, defaultModelID: qwen.defaultModelID, models: qwen.models)
            let customCatalog = RewriteModelCatalog(
                schemaVersion: 1, revision: baseline.revision,
                providers: [enabled])
            let catalog = RewriteModelCatalogStore(bundledData: try JSONEncoder().encode(customCatalog))
            let settings = DictationSettingsStore(
                defaults: TestSupport.makeUserDefaults(), secretStore: TestSecretStore(),
                rewriteModelCatalog: catalog.source)
            let viewModel = MacOpenAISettingsViewModel(
                settingsStore: settings, catalogStore: catalog, apiUsageStore: APIUsageStore(storageURL: nil))
            #expect(!viewModel.isProviderEnabled(.openAI))
            #expect(viewModel.isProviderEnabled(.qwen))
            viewModel.rewriteProvider = .qwen
            #expect(viewModel.selectedModelID == qwen.defaultModelID)
        }

        @Test func credentialPreviewNeverRevealsWholeKey() throws {
            let store = DictationSettingsStore(defaults: TestSupport.makeUserDefaults(), secretStore: TestSecretStore())
            let viewModel = MacOpenAISettingsViewModel(
                settingsStore: store, balanceService: NoBalanceService(), apiUsageStore: APIUsageStore(storageURL: nil))
            #expect(viewModel.credentialPreview == "Not configured")

            try store.rewriteSettings.saveAPIKey("abcdef123456789", for: .openAI)
            viewModel.load()
            #expect(viewModel.credentialPreview == "abcdef••••••••")

            try store.rewriteSettings.saveAPIKey("abc", for: .openAI)
            viewModel.load()
            #expect(viewModel.credentialPreview == "••••••••")
        }

        @Test func settingsAndPipelineUseSameProviderAndConfiguration() throws {
            let store = DictationSettingsStore(defaults: TestSupport.makeUserDefaults(), secretStore: TestSecretStore())
            let viewModel = MacOpenAISettingsViewModel(
                settingsStore: store, balanceService: NoBalanceService(), apiUsageStore: APIUsageStore(storageURL: nil))

            viewModel.rewriteProvider = .deepSeek
            #expect(viewModel.connectionNeedsAttention)
            #expect(viewModel.visibleCredentialProviders == [.deepSeek])
            let editor = viewModel.makeCredentialEditor(for: .deepSeek)
            editor.apiKeyInput = "test-key"
            #expect(editor.saveAPIKey())
            viewModel.load()

            #expect(!viewModel.connectionNeedsAttention)
            #expect(store.loadSnapshot().rewriteProviderConfiguration?.provider == viewModel.rewriteProvider)
            #expect(store.loadSnapshot().rewriteProviderConfiguration?.model == viewModel.selectedModelID)
        }
    }

    private struct NoBalanceService: ProviderBalanceFetching {
        func capability(for provider: DictationProvider, customBaseURL: String?) -> ProviderBalanceCapability {
            .unsupported(reason: "", billingURL: nil)
        }

        func fetchBalance(for provider: DictationProvider, apiKey: String, customBaseURL: String?) async throws
            -> ProviderBalanceSnapshot
        {
            throw CancellationError()
        }
    }
#endif
