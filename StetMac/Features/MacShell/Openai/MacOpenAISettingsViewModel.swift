#if os(macOS)
    import AppKit
    import StetAI
    import StetCore
    import Combine
    import Foundation

    @MainActor
    final class MacOpenAISettingsViewModel: ObservableObject {
        enum ModelProbeState: Equatable {
            case idle
            case loading
            case loaded(Int)
            case failed(String)
        }

        @Published var isRewriteEnabled = true {
            didSet {
                guard hasLoadedState else { return }
                settingsStore.saveRewriteEnabled(isRewriteEnabled)
                AnalyticsService.track("rewrite_toggled", parameters: ["enabled": isRewriteEnabled ? "true" : "false"])
            }
        }
        @Published var rewriteProvider: DictationProvider = .openAI {
            didSet {
                guard hasLoadedState else { return }
                settingsStore.saveRewriteProvider(rewriteProvider)
                AnalyticsService.track(
                    "provider_changed",
                    parameters: [
                        "transcription_provider": settingsStore.loadTranscriptionProvider().rawValue,
                        "rewrite_provider": rewriteProvider.rawValue,
                    ])
            }
        }
        @Published var openAIAPIKey = ""
        @Published var googleAPIKey = ""
        @Published var anthropicAPIKey = ""
        @Published var groqAPIKey = ""
        @Published var deepSeekAPIKey = ""
        @Published var qwenAPIKey = ""
        @Published var glmAPIKey = ""
        @Published var doubaoAPIKey = ""
        @Published var customAPIKey = ""
        @Published var customBaseURL = "" {
            didSet {
                guard hasLoadedState else { return }
                settingsStore.saveCustomRewriteBaseURL(customBaseURL)
            }
        }
        @Published var customModelID = "" {
            didSet {
                guard hasLoadedState else { return }
                settingsStore.saveCustomRewriteModelID(customModelID)
            }
        }
        @Published var discoveredCustomModels: [String] = []
        @Published var customModelProbeState: ModelProbeState = .idle
        @Published var selectedModelID = ""
        @Published private(set) var providerBalanceState: MacProviderBalanceLoadState = .idle
        @Published private(set) var todayUsageSummaryText = "No API calls recorded today"
        @Published private(set) var activeProviderHealth: APIProviderHealthState?
        var selectedThinkingLevel: RewriteThinkingLevel {
            get {
                catalogStore.catalog.resolvedThinkingLevel(
                    for: rewriteProvider, modelID: selectedModelID,
                    preferredLevel: settingsStore.preferredThinkingLevel(for: rewriteProvider, modelID: selectedModelID)
                ) ?? .off
            }
            set {
                guard availableThinkingLevels.contains(newValue) else { return }
                objectWillChange.send()
                settingsStore.saveRewriteThinkingLevel(newValue, for: rewriteProvider, modelID: selectedModelID)
            }
        }

        private let settingsStore: DictationSettingsStore
        private let modelProbe: any OpenAICompatibleModelProbing
        private let credentialValidator: any ProviderCredentialValidating
        private let catalogStore: RewriteModelCatalogStore
        private let balanceService: any ProviderBalanceFetching
        private let apiUsageStore: APIUsageStore
        private var catalogStateCancellable: AnyCancellable?
        private var hasLoadedState = false
        private var catalogCancellable: AnyCancellable?
        private var balanceRefreshTask: Task<Void, Never>?

        init(
            settingsStore: DictationSettingsStore = DictationSettingsStore(),
            modelProbe: any OpenAICompatibleModelProbing = OpenAICompatibleModelProbe(),
            credentialValidator: any ProviderCredentialValidating = ProviderCredentialValidationService(),
            catalogStore: RewriteModelCatalogStore = .shared,
            balanceService: any ProviderBalanceFetching = ProviderBalanceService(),
            apiUsageStore: APIUsageStore = .shared
        ) {
            self.settingsStore = settingsStore
            self.modelProbe = modelProbe
            self.credentialValidator = credentialValidator
            self.catalogStore = catalogStore
            self.balanceService = balanceService
            self.apiUsageStore = apiUsageStore
            catalogCancellable = catalogStore.$catalog
                .dropFirst()
                .sink { [weak self] catalog in
                    guard let self else { return }
                    selectedModelID =
                        catalog.resolvedModelID(
                            for: rewriteProvider,
                            preferredID: settingsStore.loadSelectedModelID(for: rewriteProvider)) ?? ""
                    refreshUsageSummaryText()
                    objectWillChange.send()
                }
            catalogStateCancellable = catalogStore.$refreshState
                .dropFirst()
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
        }

        deinit {
            balanceRefreshTask?.cancel()
        }

        var catalogRefreshState: RewriteModelCatalogStore.RefreshState { catalogStore.refreshState }
        var catalogRevision: Int { catalogStore.revision }

        var connectionNeedsAttention: Bool {
            guard isRewriteEnabled else { return false }
            if rewriteProvider == .custom {
                return !hasUsableCustomEndpoint
            }
            return !missingRequiredProviders.isEmpty
        }

        func load() {
            hasLoadedState = false
            isRewriteEnabled = settingsStore.loadRewriteEnabled()
            rewriteProvider = settingsStore.loadRewriteProvider()
            openAIAPIKey = settingsStore.loadAPIKey(for: .openAI)
            googleAPIKey = settingsStore.loadAPIKey(for: .google)
            anthropicAPIKey = settingsStore.loadAPIKey(for: .anthropic)
            groqAPIKey = settingsStore.loadAPIKey(for: .groq)
            deepSeekAPIKey = settingsStore.loadAPIKey(for: .deepSeek)
            qwenAPIKey = settingsStore.loadAPIKey(for: .qwen)
            glmAPIKey = settingsStore.loadAPIKey(for: .glm)
            doubaoAPIKey = settingsStore.loadAPIKey(for: .doubao)
            customAPIKey = settingsStore.loadAPIKey(for: .custom)
            customBaseURL = settingsStore.loadCustomRewriteBaseURL()
            customModelID = settingsStore.loadCustomRewriteModelID()
            discoveredCustomModels = settingsStore.loadCustomRewriteDiscoveredModels()
            selectedModelID = effectiveModelID(for: rewriteProvider)

            // Safety check: If the loaded provider is disabled (e.g. Apple Intelligence on old macOS)
            // or retired from rewrite (Groq, Doubao, Anthropic), fallback to OpenAI.
            if rewriteProvider == .groq || rewriteProvider == .doubao || rewriteProvider == .anthropic
                || isDisabled(unifiedProvider)
            {
                rewriteProvider = .openAI
                selectedModelID = effectiveModelID(for: .openAI)
                settingsStore.saveRewriteProvider(.openAI)
            }

            hasLoadedState = true
            refreshUsageSummaryText()
            refreshBalanceIfSupported(force: false)
        }

        func balanceCapability(for provider: DictationProvider) -> ProviderBalanceCapability {
            balanceService.capability(for: provider, customBaseURL: provider == .custom ? customBaseURL : nil)
        }

        func refreshUsageSummaryText() {
            let provider = rewriteProvider
            activeProviderHealth = apiUsageStore.providerHealth(for: provider)
            let summary = APIUsageSummaryBuilder.build(
                buckets: apiUsageStore.allBuckets(),
                provider: provider,
                activeModelID: provider == .custom ? customModelID : selectedModelID,
                catalog: catalogStore.catalog,
                period: .today,
                deviceScope: .all,
                chartDays: 1
            )
            if summary.callCount == 0 {
                todayUsageSummaryText = "No API calls recorded today"
                return
            }
            var parts: [String] = []
            if let spend = summary.estimatedSpend, let currency = summary.currency {
                parts.append("Today \(APIUsageDashboardSummary.formatMoney(spend, currency: currency))")
            } else {
                parts.append("Today \(summary.callCount) calls")
            }
            if summary.totalInputTokens > 0 {
                parts.append(String(format: "%.1f%% cached", summary.cacheHitRate * 100))
            }
            parts.append("\(APIUsageDashboardSummary.formatTokens(summary.totalTokens)) tokens")
            todayUsageSummaryText = parts.joined(separator: " · ")
        }

        func refreshBalanceIfSupported(force: Bool = true) {
            let provider = rewriteProvider
            let capability = balanceCapability(for: provider)
            guard case .supported = capability else {
                balanceRefreshTask?.cancel()
                if case .unsupported(let reason, let billingURL) = capability {
                    providerBalanceState = .unsupported(reason: reason, billingURL: billingURL)
                }
                return
            }

            let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                balanceRefreshTask?.cancel()
                providerBalanceState = .idle
                return
            }

            if !force, let existing = providerBalanceState.snapshot,
                existing.provider == provider,
                Date().timeIntervalSince(existing.fetchedAt) < 300
            {
                return
            }

            let previous = providerBalanceState.snapshot?.provider == provider ? providerBalanceState.snapshot : nil
            providerBalanceState = .loading(previous: previous)
            balanceRefreshTask?.cancel()
            let service = balanceService
            let customURL = provider == .custom ? customBaseURL : nil
            balanceRefreshTask = Task { [weak self] in
                do {
                    let snapshot = try await service.fetchBalance(
                        for: provider,
                        apiKey: key,
                        customBaseURL: customURL
                    )
                    guard !Task.isCancelled, let self, self.rewriteProvider == provider else { return }
                    self.providerBalanceState = .loaded(snapshot)
                } catch {
                    guard !Task.isCancelled, let self, self.rewriteProvider == provider else { return }
                    self.providerBalanceState = .failed(message: "Balance unavailable", previous: previous)
                }
            }
        }

        func credentialPreview(for provider: DictationProvider) -> String {
            let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return "Not configured" }
            // Never reveal an entire short key.
            return String(key.prefix(min(6, max(0, key.count - 4)))) + "••••••••"
        }

        func verifyCredential(_ key: String, for provider: DictationProvider) async throws {
            try await credentialValidator.validateCredential(
                apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider)
        }

        func discoverModels(baseURL: String, key: String) async throws -> [String] {
            try await modelProbe.listModels(
                baseURL: OpenAICompatibleBaseURL.normalize(baseURL),
                apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        func storeCredential(_ key: String, for provider: DictationProvider) throws {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            try settingsStore.saveAPIKey(trimmed, for: provider)
            setAPIKey(trimmed, for: provider)
            if !trimmed.isEmpty {
                apiUsageStore.clearProviderHealth(for: provider)
            }
            if provider == rewriteProvider {
                refreshUsageSummaryText()
                refreshBalanceIfSupported(force: true)
            }
        }

        func storeCustomEndpoint(baseURL: String, modelID: String, key: String, models: [String]) throws {
            let normalized = try OpenAICompatibleBaseURL.normalize(baseURL)
            try storeCredential(key, for: .custom)
            customBaseURL = normalized.absoluteString
            customModelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
            discoveredCustomModels = models
            settingsStore.saveCustomRewriteDiscoveredModels(models)
        }

        func saveCustomEndpoint() {
            settingsStore.saveCustomRewriteBaseURL(customBaseURL)
            settingsStore.saveCustomRewriteModelID(customModelID)
            settingsStore.saveCustomRewriteDiscoveredModels(discoveredCustomModels)
            saveCredential(for: .custom)
        }

        func loadCustomModels() async {
            customModelProbeState = .loading
            do {
                let url = try OpenAICompatibleBaseURL.normalize(customBaseURL)
                let models = try await modelProbe.listModels(
                    baseURL: url,
                    apiKey: apiKey(for: .custom)
                )
                discoveredCustomModels = models
                settingsStore.saveCustomRewriteBaseURL(customBaseURL)
                settingsStore.saveCustomRewriteDiscoveredModels(models)
                if customModelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let first = models.first
                {
                    customModelID = first
                }
                try settingsStore.saveAPIKey(
                    apiKey(for: .custom).trimmingCharacters(in: .whitespacesAndNewlines),
                    for: .custom
                )
                customModelProbeState = .loaded(models.count)
            } catch {
                customModelProbeState = .failed(error.localizedDescription)
            }
        }

        func saveCredential(for provider: DictationProvider) {
            let trimmedKey = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)

            do {
                try settingsStore.saveAPIKey(trimmedKey, for: provider)
                setAPIKey(trimmedKey, for: provider)
            } catch {}
        }

        func clearCredential(for provider: DictationProvider) {
            setAPIKey("", for: provider)
            saveCredential(for: provider)
        }

        func apiKey(for provider: DictationProvider) -> String {
            switch provider {
            case .openAI:
                return openAIAPIKey
            case .google:
                return googleAPIKey
            case .anthropic:
                return anthropicAPIKey
            case .groq:
                return groqAPIKey
            case .deepSeek:
                return deepSeekAPIKey
            case .qwen:
                return qwenAPIKey
            case .glm:
                return glmAPIKey
            case .doubao:
                return doubaoAPIKey
            case .custom:
                return customAPIKey
            case .appleIntelligence:
                return ""
            }
        }

        func setAPIKey(_ apiKey: String, for provider: DictationProvider) {
            switch provider {
            case .openAI:
                openAIAPIKey = apiKey
            case .google:
                googleAPIKey = apiKey
            case .anthropic:
                anthropicAPIKey = apiKey
            case .groq:
                groqAPIKey = apiKey
            case .deepSeek:
                deepSeekAPIKey = apiKey
            case .qwen:
                qwenAPIKey = apiKey
            case .glm:
                glmAPIKey = apiKey
            case .doubao:
                doubaoAPIKey = apiKey
            case .custom:
                customAPIKey = apiKey
            case .appleIntelligence:
                break
            }
        }

        enum UnifiedAIProvider: String, CaseIterable, Identifiable {
            case openAI
            case google
            case appleIntelligence
            case deepSeek
            case qwen
            case glm
            case custom

            var id: String { rawValue }
            var displayName: String {
                switch self {
                case .openAI: return "OpenAI"
                case .google: return "Google"
                case .appleIntelligence: return "Apple Intelligence (Beta)"
                case .deepSeek: return "DeepSeek"
                case .qwen: return "Qwen"
                case .glm: return "GLM"
                case .custom: return NSLocalizedString("Custom", comment: "")
                }
            }

            var dictationProvider: DictationProvider {
                switch self {
                case .openAI: return .openAI
                case .google: return .google
                case .appleIntelligence: return .appleIntelligence
                case .deepSeek: return .deepSeek
                case .qwen: return .qwen
                case .glm: return .glm
                case .custom: return .custom
                }
            }

        }

        func isDisabled(_ provider: UnifiedAIProvider) -> Bool {
            switch provider {
            case .appleIntelligence:
                // Only enabled on macOS 26.0+
                if #available(macOS 26.0, *) {
                    return false
                } else {
                    return true
                }
            case .custom:
                return false
            case .openAI, .google, .deepSeek, .qwen, .glm:
                return !catalogStore.catalog.isProviderEnabled(provider.dictationProvider)
            }
        }

        private func effectiveModelID(for provider: DictationProvider) -> String {
            let preferred = settingsStore.loadSelectedModelID(for: provider)
            return catalogStore.catalog.resolvedModelID(for: provider, preferredID: preferred) ?? ""
        }

        func selectModel(_ modelID: String) {
            selectedModelID = modelID
            settingsStore.saveSelectedModelID(modelID, for: rewriteProvider)
        }

        func refreshModelCatalog() async {
            await catalogStore.refresh()
            let resolved = effectiveModelID(for: rewriteProvider)
            if selectedModelID != resolved { selectedModelID = resolved }
        }

        var unifiedProvider: UnifiedAIProvider {
            get {
                switch rewriteProvider {
                case .openAI: return .openAI
                case .google: return .google
                case .appleIntelligence: return .appleIntelligence
                case .deepSeek: return .deepSeek
                case .qwen: return .qwen
                case .glm: return .glm
                case .custom: return .custom
                case .groq, .doubao, .anthropic: return .openAI
                }
            }
            set {
                guard !isDisabled(newValue) else { return }
                switch newValue {
                case .openAI:
                    rewriteProvider = .openAI
                case .google:
                    rewriteProvider = .google
                case .appleIntelligence:
                    rewriteProvider = .appleIntelligence
                case .deepSeek:
                    rewriteProvider = .deepSeek
                case .qwen:
                    rewriteProvider = .qwen
                case .glm:
                    rewriteProvider = .glm
                case .custom:
                    rewriteProvider = .custom
                }
                selectedModelID = effectiveModelID(for: rewriteProvider)
                refreshUsageSummaryText()
                refreshBalanceIfSupported(force: false)
            }
        }

        var availableThinkingLevels: [RewriteThinkingLevel] {
            catalogStore.catalog.availableThinkingLevels(for: rewriteProvider, modelID: selectedModelID)
        }

        var visibleCredentialProviders: [DictationProvider] {
            guard isRewriteEnabled else { return [] }
            guard rewriteProvider.requiresAPIKey, rewriteProvider != .custom else { return [] }
            return [rewriteProvider]
        }

        var availableModels: [RewriteModelDescriptor] {
            catalogStore.availableModels(for: rewriteProvider)
        }

        func hasAPIKey(for provider: DictationProvider) -> Bool {
            !apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func credentialFieldTitle(for provider: DictationProvider) -> String {
            "\(provider.displayName) access key"
        }

        func credentialPlaceholder(for provider: DictationProvider) -> String {
            provider.apiKeyPlaceholder
        }

        var missingCredentialMessage: String? {
            guard isRewriteEnabled else { return nil }
            if rewriteProvider == .custom {
                guard !hasUsableCustomEndpoint else { return nil }
                return "Add a base URL and model ID before using transcript improvement."
            }
            let providerList = missingRequiredProviders.map(\.displayName).joined(separator: " and ")
            guard !providerList.isEmpty else { return nil }
            return
                "Add \(providerList) API key\(missingRequiredProviders.count == 1 ? "" : "s") before using transcript improvement."
        }

        private var hasUsableCustomEndpoint: Bool {
            let modelID = customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            return (try? OpenAICompatibleBaseURL.normalize(customBaseURL)) != nil && !modelID.isEmpty
        }

        private var missingRequiredProviders: [DictationProvider] {
            requiredProviders.filter { apiKey(for: $0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }

        private var requiredProviders: [DictationProvider] {
            rewriteProvider.requiresAPIKey ? [rewriteProvider] : []
        }

        private var directProviders: [DictationProvider] {
            rewriteProvider.requiresAPIKey ? [rewriteProvider] : []
        }
    }

#endif
