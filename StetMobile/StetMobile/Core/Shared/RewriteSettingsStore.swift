import Combine
import Foundation
import StetAI
import StetCore

/// Shared App Group preference storage paired with the shared iCloud Keychain secret store for AI rewrite.
@MainActor
final class RewriteSettingsStore: ObservableObject {
    let catalogStore: RewriteModelCatalogStore
    private let defaults: UserDefaults
    private let secretStore: any DictationSecretStore

    private nonisolated enum Keys {
        static let rewriteEnabled = "rewrite.enabled"
        static let selectedProvider = "rewrite.provider"
        static let selectedModel = "rewrite.model"
        static let customBaseURL = "rewrite.customBaseURL"
        static let customModelID = "rewrite.customModelID"
        static let customDiscoveredModels = "rewrite.customDiscoveredModels"
    }

    @Published var isRewriteEnabled: Bool {
        didSet { defaults.set(isRewriteEnabled, forKey: Keys.rewriteEnabled) }
    }

    @Published var selectedProvider: DictationProvider {
        didSet { defaults.set(selectedProvider.rawValue, forKey: Keys.selectedProvider) }
    }

    private var modelKey: String { "\(Keys.selectedModel).\(selectedProvider.rawValue)" }

    var selectedModelID: String {
        catalogStore.catalog.resolvedModelID(for: selectedProvider, preferredID: defaults.string(forKey: modelKey))
            ?? ""
    }

    func selectModel(_ id: String) {
        guard catalogStore.catalog.model(for: selectedProvider, modelID: id) != nil else { return }
        objectWillChange.send()
        defaults.set(id, forKey: modelKey)
    }

    private var thinkingKey: String { "rewrite.thinkingLevel.\(selectedProvider.rawValue).\(selectedModelID)" }
    var thinkingLevel: RewriteThinkingLevel? {
        catalogStore.catalog.resolvedThinkingLevel(
            for: selectedProvider, modelID: selectedModelID,
            preferredLevel: defaults.string(forKey: thinkingKey).flatMap(RewriteThinkingLevel.init(rawValue:)))
    }

    func selectThinkingLevel(_ level: RewriteThinkingLevel) {
        guard
            catalogStore.catalog.availableThinkingLevels(for: selectedProvider, modelID: selectedModelID).contains(
                level)
        else { return }
        objectWillChange.send()
        defaults.set(level.rawValue, forKey: thinkingKey)
    }

    @Published var customBaseURL: String {
        didSet { defaults.set(customBaseURL, forKey: Keys.customBaseURL) }
    }

    @Published var customModelID: String {
        didSet { defaults.set(customModelID, forKey: Keys.customModelID) }
    }

    @Published var discoveredCustomModels: [String] {
        didSet { defaults.set(discoveredCustomModels, forKey: Keys.customDiscoveredModels) }
    }

    @Published private(set) var lastKeychainError: String?

    init(
        defaults: UserDefaults = StetMobileAppGroup.defaults,
        secretStore: any DictationSecretStore = SharedKeychainSecretStore.iOS(),
        catalogStore: RewriteModelCatalogStore? = nil
    ) {
        self.catalogStore = catalogStore ?? .shared
        self.defaults = defaults
        self.secretStore = secretStore
        self.isRewriteEnabled = Self.loadRewriteEnabled(from: defaults)

        let provider = Self.loadProvider(from: defaults)
        self.selectedProvider = provider

        if let legacy = defaults.string(forKey: Keys.selectedModel) {
            let key = "\(Keys.selectedModel).\(provider.rawValue)"
            if defaults.object(forKey: key) == nil { defaults.set(legacy, forKey: key) }
            defaults.removeObject(forKey: Keys.selectedModel)
        }

        self.customBaseURL = defaults.string(forKey: Keys.customBaseURL) ?? ""
        self.customModelID = defaults.string(forKey: Keys.customModelID) ?? ""
        self.discoveredCustomModels = defaults.stringArray(forKey: Keys.customDiscoveredModels) ?? []
    }

    func reloadFromDefaults() {
        let enabled = Self.loadRewriteEnabled(from: defaults)
        if isRewriteEnabled != enabled { isRewriteEnabled = enabled }

        let provider = Self.loadProvider(from: defaults)
        if selectedProvider != provider { selectedProvider = provider }

        let baseURL = defaults.string(forKey: Keys.customBaseURL) ?? ""
        if customBaseURL != baseURL { customBaseURL = baseURL }

        let modelID = defaults.string(forKey: Keys.customModelID) ?? ""
        if customModelID != modelID { customModelID = modelID }

        let discovered = defaults.stringArray(forKey: Keys.customDiscoveredModels) ?? []
        if discoveredCustomModels != discovered { discoveredCustomModels = discovered }
    }

    private static func loadRewriteEnabled(from defaults: UserDefaults) -> Bool {
        defaults.object(forKey: Keys.rewriteEnabled) as? Bool ?? true
    }

    private static func loadProvider(from defaults: UserDefaults) -> DictationProvider {
        if let raw = defaults.string(forKey: Keys.selectedProvider),
            let provider = DictationProvider(rawValue: raw),
            provider != .groq, provider != .doubao, provider != .anthropic
        {
            return provider
        }
        return .openAI
    }

    // MARK: - Keychain API Key Storage

    func saveAPIKey(_ key: String, for provider: DictationProvider) throws {
        let account = DictationCredentialAccount.apiKey(for: provider)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try secretStore.deleteString(forAccount: account)
            } else {
                try secretStore.saveString(trimmed, forAccount: account)
            }
            lastKeychainError = nil
        } catch {
            lastKeychainError = error.localizedDescription
            throw error
        }
    }

    func loadAPIKey(for provider: DictationProvider) -> String? {
        let account = DictationCredentialAccount.apiKey(for: provider)
        do {
            let value = try secretStore.loadString(forAccount: account)
            lastKeychainError = nil
            return value
        } catch {
            lastKeychainError = error.localizedDescription
            return nil
        }
    }

    func prewarmConfiguration() -> (@Sendable () -> RewriteProviderConfiguration?)? {
        guard let settings = configurationSettings else { return nil }
        let account = DictationCredentialAccount.apiKey(for: settings.provider)
        return { [secretStore] in
            settings.resolve(apiKey: (try? secretStore.loadString(forAccount: account)) ?? "")
        }
    }

    func configurationIfEnabled() -> RewriteProviderConfiguration? {
        guard let settings = configurationSettings else { return nil }
        return settings.resolve(apiKey: loadAPIKey(for: settings.provider) ?? "")
    }

    private var configurationSettings: ConfigurationSettings? {
        guard isRewriteEnabled, selectedProvider != .appleIntelligence else { return nil }
        return ConfigurationSettings(
            provider: selectedProvider, defaults: defaults, catalog: catalogStore.catalog,
            customBaseURL: customBaseURL, customModelID: customModelID)
    }

    // UserDefaults supports concurrent reads. The other fields are frozen values.
    private nonisolated struct ConfigurationSettings: @unchecked Sendable {
        let provider: DictationProvider
        let defaults: UserDefaults
        let catalog: RewriteModelCatalog
        let customBaseURL: String
        let customModelID: String

        func resolve(apiKey: String) -> RewriteProviderConfiguration? {
            let preferredID = defaults.string(forKey: "\(Keys.selectedModel).\(provider.rawValue)")
            let modelID = catalog.resolvedModelID(for: provider, preferredID: preferredID) ?? ""
            let thinkingLevel = defaults.string(forKey: "rewrite.thinkingLevel.\(provider.rawValue).\(modelID)")
                .flatMap(RewriteThinkingLevel.init(rawValue:))
            return DictationProviderConfigurationResolver.resolve(
                provider: provider, apiKey: apiKey,
                preferredModelID: modelID, preferredThinkingLevel: thinkingLevel,
                customBaseURL: customBaseURL, customModelID: customModelID, catalog: catalog)
        }
    }
}
