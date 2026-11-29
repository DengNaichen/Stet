import Foundation
import StetCore

public struct RewriteSettingsKeys: Sendable {
    public static let macOS = Self(
        enabled: "mac.rewriteEnabled", provider: "mac.rewriteProvider", model: "mac.customRewriteModel",
        thinkingLevel: "mac.rewriteThinkingLevel",
        customBaseURL: "mac.customRewriteBaseURL", customModelID: "mac.customRewriteModelID",
        customDiscoveredModels: "mac.customRewriteDiscoveredModels"
    )
    public static let iOS = Self(
        enabled: "rewrite.enabled", provider: "rewrite.provider", model: "rewrite.model",
        thinkingLevel: "rewrite.thinkingLevel",
        customBaseURL: "rewrite.customBaseURL", customModelID: "rewrite.customModelID",
        customDiscoveredModels: "rewrite.customDiscoveredModels", legacyModelMigrationMarker: "rewrite.modelMigrated.v1"
    )

    fileprivate let enabled: String
    fileprivate let provider: String
    fileprivate let model: String
    fileprivate let thinkingLevel: String
    fileprivate let customBaseURL: String
    fileprivate let customModelID: String
    fileprivate let customDiscoveredModels: String
    fileprivate let legacyModelMigrationMarker: String?

    private init(
        enabled: String, provider: String, model: String, thinkingLevel: String,
        customBaseURL: String, customModelID: String, customDiscoveredModels: String,
        legacyModelMigrationMarker: String? = nil
    ) {
        self.enabled = enabled
        self.provider = provider
        self.model = model
        self.thinkingLevel = thinkingLevel
        self.customBaseURL = customBaseURL
        self.customModelID = customModelID
        self.customDiscoveredModels = customDiscoveredModels
        self.legacyModelMigrationMarker = legacyModelMigrationMarker
    }

    public var preferenceKeys: [String] { [enabled, provider, customBaseURL, customModelID, customDiscoveredModels] }
    public var preferencePrefixes: [String] { ["\(model).", "\(thinkingLevel)."] }
    public static var legacyIOSModel: String { iOS.model }

    fileprivate func model(for provider: DictationProvider) -> String { "\(model).\(provider.rawValue)" }

    fileprivate func thinkingLevel(for provider: DictationProvider, modelID: String) -> String {
        "\(thinkingLevel).\(provider.rawValue).\(modelID)"
    }
}

public struct RewriteCustomEndpoint: Equatable, Sendable {
    public var baseURL: String
    public var modelID: String
    public var discoveredModels: [String]

    public init(baseURL: String = "", modelID: String = "", discoveredModels: [String] = []) {
        self.baseURL = baseURL
        self.modelID = modelID
        self.discoveredModels = discoveredModels
    }
}

// UserDefaults synchronizes individual reads and writes. Each snapshot reads the current
// defaults and one catalog revision, including when the settings were edited in another process.
public struct RewriteSettingsStore: @unchecked Sendable {
    public struct Selection: Sendable {
        public let provider: DictationProvider
        public let preferredModelID: String?
        public let resolvedModelID: String?
        public let thinkingLevel: RewriteThinkingLevel?
    }

    public struct Snapshot: Sendable {
        public let isEnabled: Bool
        public let selection: Selection
        /// The configured service can also be used by dictionary learning.
        public let configuration: RewriteProviderConfiguration?
    }

    private static let migrationLock = NSLock()

    private let defaults: UserDefaults
    private let keys: RewriteSettingsKeys
    private let secretStore: any DictationSecretStore
    private let supportedProviders: Set<DictationProvider>
    private let catalogSource: RewriteModelCatalogSource

    public init(
        defaults: UserDefaults,
        keys: RewriteSettingsKeys,
        secretStore: any DictationSecretStore,
        supportedProviders: Set<DictationProvider>,
        catalogSource: RewriteModelCatalogSource
    ) {
        precondition(supportedProviders.contains(.openAI))
        self.defaults = defaults
        self.keys = keys
        self.secretStore = secretStore
        self.supportedProviders = supportedProviders
        self.catalogSource = catalogSource
    }

    public var isRewriteEnabled: Bool {
        get { defaults.object(forKey: keys.enabled) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: keys.enabled) }
    }

    public var selectedProvider: DictationProvider {
        get { provider(in: catalogSource.snapshot()) }
        nonmutating set {
            guard isProviderEnabled(newValue) else { return }
            defaults.set(newValue.rawValue, forKey: keys.provider)
        }
    }

    public var availableProviders: [DictationProvider] {
        let catalog = catalogSource.snapshot()
        return DictationProvider.allCases.filter {
            supportedProviders.contains($0)
                && ($0 == .openAI || $0 == .custom || $0 == .appleIntelligence || catalog.provider($0) != nil)
        }
    }

    public func isProviderEnabled(_ provider: DictationProvider) -> Bool {
        isProviderEnabled(provider, in: catalogSource.snapshot())
    }

    public var selection: Selection { selection(in: catalogSource.snapshot()) }

    public func resolvedModelID(for provider: DictationProvider) -> String? {
        selection(in: catalogSource.snapshot(), provider: provider).resolvedModelID
    }

    public var availableModels: [RewriteModelDescriptor] {
        let catalog = catalogSource.snapshot()
        return catalog.availableModels(for: provider(in: catalog))
    }

    public func selectModel(_ id: String) {
        let catalog = catalogSource.snapshot()
        let provider = provider(in: catalog)
        let id = Self.trim(id)
        guard catalog.model(for: provider, modelID: id) != nil else { return }
        defaults.set(id, forKey: keys.model(for: provider))
    }

    public var availableThinkingLevels: [RewriteThinkingLevel] {
        let catalog = catalogSource.snapshot()
        let selection = selection(in: catalog)
        return catalog.availableThinkingLevels(for: selection.provider, modelID: selection.resolvedModelID)
    }

    public func selectThinkingLevel(_ level: RewriteThinkingLevel) {
        let catalog = catalogSource.snapshot()
        let selection = selection(in: catalog)
        guard let id = selection.resolvedModelID,
            catalog.availableThinkingLevels(for: selection.provider, modelID: id).contains(level)
        else { return }
        defaults.set(level.rawValue, forKey: keys.thinkingLevel(for: selection.provider, modelID: id))
    }

    public var customBaseURL: String {
        get { defaults.string(forKey: keys.customBaseURL) ?? "" }
        nonmutating set { defaults.set(newValue, forKey: keys.customBaseURL) }
    }

    public var customModelID: String {
        get { Self.trim(defaults.string(forKey: keys.customModelID) ?? "") }
        nonmutating set { defaults.set(Self.trim(newValue), forKey: keys.customModelID) }
    }

    public var customEndpoint: RewriteCustomEndpoint {
        get {
            RewriteCustomEndpoint(
                baseURL: customBaseURL, modelID: customModelID,
                discoveredModels: Self.modelIDs(defaults.stringArray(forKey: keys.customDiscoveredModels) ?? [])
            )
        }
        nonmutating set {
            customBaseURL = newValue.baseURL
            customModelID = newValue.modelID
            defaults.set(Self.modelIDs(newValue.discoveredModels), forKey: keys.customDiscoveredModels)
        }
    }

    public func loadAPIKey(for provider: DictationProvider) throws -> String {
        let value = try secretStore.loadString(forAccount: DictationCredentialAccount.apiKey(for: provider))
        return Self.trim(value ?? "")
    }

    public func saveAPIKey(_ key: String, for provider: DictationProvider) throws {
        let account = DictationCredentialAccount.apiKey(for: provider)
        let key = Self.trim(key)
        if key.isEmpty {
            try secretStore.deleteString(forAccount: account)
        } else {
            try secretStore.saveString(key, forAccount: account)
        }
    }

    public func snapshot() -> Snapshot {
        let catalog = catalogSource.snapshot()
        let selection = selection(in: catalog)
        return Snapshot(
            isEnabled: isRewriteEnabled, selection: selection,
            configuration: configuration(
                for: selection, in: catalog, customEndpoint: customConnection(for: selection.provider))
        )
    }

    public func configurationIfEnabled() -> RewriteProviderConfiguration? { prewarmConfiguration()?() }

    /// Captures the provider and catalog for prewarming. Calling the returned resolver
    /// performs model preference and Keychain reads on the caller's executor.
    public func prewarmConfiguration() -> (@Sendable () -> RewriteProviderConfiguration?)? {
        guard isRewriteEnabled else { return nil }
        let catalog = catalogSource.snapshot()
        let provider = provider(in: catalog)
        let endpoint = customConnection(for: provider)
        return {
            configuration(
                for: selection(in: catalog, provider: provider), in: catalog, customEndpoint: endpoint)
        }
    }

    // The iOS host app invokes this after importing standard defaults into the App Group.
    public func migrateLegacyModelIfNeeded() {
        guard let marker = keys.legacyModelMigrationMarker else { return }
        Self.migrationLock.withLock {
            guard !defaults.bool(forKey: marker) else { return }
            let legacyKey = keys.model
            if let legacy = defaults.string(forKey: legacyKey) {
                let key = keys.model(for: selectedProvider)
                if defaults.object(forKey: key) == nil, !Self.trim(legacy).isEmpty {
                    defaults.set(Self.trim(legacy), forKey: key)
                }
                defaults.removeObject(forKey: legacyKey)
            }
            defaults.set(true, forKey: marker)
        }
    }

    private func customConnection(for provider: DictationProvider) -> RewriteCustomEndpoint {
        guard provider == .custom else { return RewriteCustomEndpoint() }
        return RewriteCustomEndpoint(baseURL: customBaseURL, modelID: customModelID)
    }

    private func configuration(
        for selection: Selection, in catalog: RewriteModelCatalog, customEndpoint: RewriteCustomEndpoint
    ) -> RewriteProviderConfiguration? {
        let provider = selection.provider
        let key = provider == .appleIntelligence ? "" : (try? loadAPIKey(for: provider)) ?? ""
        return DictationProviderConfigurationResolver.resolve(
            provider: provider, apiKey: key, preferredModelID: selection.resolvedModelID,
            preferredThinkingLevel: selection.thinkingLevel, customBaseURL: customEndpoint.baseURL,
            customModelID: customEndpoint.modelID, catalog: catalog
        )
    }

    private func isProviderEnabled(_ provider: DictationProvider, in catalog: RewriteModelCatalog) -> Bool {
        supportedProviders.contains(provider)
            && (provider == .custom || provider == .appleIntelligence || catalog.isProviderEnabled(provider))
    }

    private func provider(in catalog: RewriteModelCatalog) -> DictationProvider {
        guard let raw = defaults.string(forKey: keys.provider),
            let stored = DictationProvider(rawValue: raw), isProviderEnabled(stored, in: catalog)
        else { return .openAI }
        return stored
    }

    private func selection(in catalog: RewriteModelCatalog, provider: DictationProvider? = nil) -> Selection {
        let provider = provider ?? self.provider(in: catalog)
        let preferred = Self.trim(defaults.string(forKey: keys.model(for: provider)) ?? "")
        let preferredID = preferred.isEmpty ? nil : preferred
        let resolvedID = catalog.resolvedModelID(for: provider, preferredID: preferredID)
        let preferredLevel = resolvedID.flatMap {
            defaults.string(forKey: keys.thinkingLevel(for: provider, modelID: $0))
                .flatMap(RewriteThinkingLevel.init(rawValue:))
        }
        return Selection(
            provider: provider, preferredModelID: preferredID, resolvedModelID: resolvedID,
            thinkingLevel: catalog.resolvedThinkingLevel(
                for: provider, modelID: resolvedID, preferredLevel: preferredLevel)
        )
    }

    static func trim(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func modelIDs(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.map(trim).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
