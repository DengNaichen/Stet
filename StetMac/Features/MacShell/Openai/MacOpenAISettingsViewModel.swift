#if os(macOS)
    import Combine
    import Foundation
    import StetAI
    import StetCore

    @MainActor
    final class MacOpenAISettingsViewModel: ObservableObject {
        @Published private(set) var providerBalanceState: MacProviderBalanceLoadState = .idle
        @Published private(set) var todayUsageSummaryText = "No API calls recorded today"
        @Published private(set) var activeProviderHealth: APIProviderHealthState?

        private let settings: RewriteSettingsStore
        private let settingsStore: DictationSettingsStore
        private let catalogStore: RewriteModelCatalogStore
        private let credentials: RewriteCredentialEditor
        private var cancellables: Set<AnyCancellable> = []

        private let balanceService: any ProviderBalanceFetching
        private let apiUsageStore: APIUsageStore
        private var balanceRefreshTask: Task<Void, Never>?

        init(
            settingsStore: DictationSettingsStore? = nil,
            catalogStore: RewriteModelCatalogStore? = nil,
            balanceService: any ProviderBalanceFetching = ProviderBalanceService(),
            apiUsageStore: APIUsageStore = .shared
        ) {
            let catalogStore = catalogStore ?? .shared
            let settingsStore = settingsStore ?? DictationSettingsStore(rewriteModelCatalog: catalogStore.source)
            self.settingsStore = settingsStore
            self.settings = settingsStore.rewriteSettings
            self.catalogStore = catalogStore
            self.balanceService = balanceService
            self.apiUsageStore = apiUsageStore
            credentials = RewriteCredentialEditor(settings: settings, provider: settings.selectedProvider)

            for publisher in [catalogStore.objectWillChange, credentials.objectWillChange] {
                publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
            }
            catalogStore.$catalog.dropFirst().sink { [weak self] _ in self?.load() }.store(in: &cancellables)
        }

        deinit { balanceRefreshTask?.cancel() }

        var isRewriteEnabled: Bool {
            get { settings.isRewriteEnabled }
            set {
                objectWillChange.send()
                settings.isRewriteEnabled = newValue
                AnalyticsService.track("rewrite_toggled", parameters: ["enabled": newValue ? "true" : "false"])
            }
        }

        var rewriteProvider: DictationProvider {
            get { settings.selectedProvider }
            set {
                guard settings.isProviderEnabled(newValue) else { return }
                objectWillChange.send()
                settings.selectedProvider = newValue
                load()
                AnalyticsService.track(
                    "provider_changed",
                    parameters: [
                        "transcription_provider": settingsStore.loadTranscriptionProvider().rawValue,
                        "rewrite_provider": newValue.rawValue,
                    ])
            }
        }

        var availableProviders: [DictationProvider] { settings.availableProviders }
        func isProviderEnabled(_ provider: DictationProvider) -> Bool { settings.isProviderEnabled(provider) }
        var availableModels: [RewriteModelDescriptor] { settings.availableModels }
        var selectedModelID: String { settings.selection.resolvedModelID ?? "" }
        func selectModel(_ modelID: String) {
            objectWillChange.send()
            settings.selectModel(modelID)
            refreshUsageSummaryText()
        }

        var availableThinkingLevels: [RewriteThinkingLevel] { settings.availableThinkingLevels }
        var selectedThinkingLevel: RewriteThinkingLevel {
            get { settings.selection.thinkingLevel ?? .off }
            set {
                objectWillChange.send()
                settings.selectThinkingLevel(newValue)
            }
        }
        var catalogRefreshState: RewriteModelCatalogStore.RefreshState { catalogStore.refreshState }
        var catalogRevision: Int { catalogStore.revision }
        func refreshModelCatalog() async { await catalogStore.refresh() }

        var customBaseURL: String { settings.customBaseURL }
        var customModelID: String { settings.customModelID }

        var connectionNeedsAttention: Bool {
            guard isRewriteEnabled else { return false }
            if rewriteProvider == .custom { return settings.configurationIfEnabled() == nil }
            return rewriteProvider.requiresAPIKey && !hasAPIKey
        }

        var visibleCredentialProviders: [DictationProvider] {
            guard isRewriteEnabled, rewriteProvider.requiresAPIKey else { return [] }
            return [rewriteProvider]
        }

        func load() {
            objectWillChange.send()
            credentials.refreshSyncedAPIKey(for: rewriteProvider)
            refreshUsageSummaryText()
            refreshBalanceIfSupported(force: false)
        }

        func credentialDidSave(for provider: DictationProvider) {
            credentials.refreshSyncedAPIKey(for: rewriteProvider)
            guard provider == rewriteProvider else { return }
            if hasAPIKey { apiUsageStore.clearProviderHealth(for: provider) }
            refreshUsageSummaryText()
            refreshBalanceIfSupported(force: true)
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

            let key = credentials.apiKeyInput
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

        var hasAPIKey: Bool { !credentials.apiKeyInput.isEmpty }

        var credentialPreview: String {
            let key = credentials.apiKeyInput
            guard !key.isEmpty else { return "Not configured" }
            return String(key.prefix(min(6, max(0, key.count - 4)))) + "••••••••"
        }

        func makeCredentialEditor(for provider: DictationProvider) -> RewriteCredentialEditor {
            RewriteCredentialEditor(settings: settings, provider: provider, startsWithSavedKey: provider == .custom)
        }
    }
#endif
