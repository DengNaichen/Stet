#if os(macOS)
    import Combine
    import Foundation
    import StetAI
    import StetCore

    @MainActor
    final class MacOverviewViewModel: ObservableObject {
        @Published private(set) var usageSummary = DictationUsageSummary.empty
        @Published private(set) var activityDetails: [Date: DictationDailySummary] = [:]
        @Published private(set) var appUsage: [DictationAppUsage] = []

        @Published var apiUsagePeriod: APIUsagePeriod = .fourteenDays {
            didSet { rebuildAPIUsageSummary() }
        }
        @Published var apiUsageDeviceScope: APIUsageDeviceScope = .all {
            didSet { rebuildAPIUsageSummary() }
        }

        @Published private(set) var apiUsageSummary: APIUsageDashboardSummary?
        @Published private(set) var activeModelDisplayName: String?
        @Published private(set) var isUsingLocalAppleIntelligenceOnly = false
        @Published private(set) var hasMultiDeviceData = false
        @Published private(set) var providerBalanceState: MacProviderBalanceLoadState = .idle
        @Published private(set) var providerBalanceCapability: ProviderBalanceCapability = .unsupported(
            reason: "",
            billingURL: nil
        )
        @Published private(set) var providerHealth: APIProviderHealthState?
        @Published private(set) var shouldShowAPIUsageSection = false

        var catalogRevision: Int { catalogStore.revision }

        private let stats: DictationStatsModel
        private let apiUsageStore: APIUsageStore
        private let rewriteSettings: RewriteSettingsStore
        private let catalogStore: RewriteModelCatalogStore
        private let balanceService: any ProviderBalanceFetching
        private var balanceRefreshTask: Task<Void, Never>?
        private var lastBalanceProvider: DictationProvider?
        private var lastBalanceCustomURL: String?
        private var catalogCancellable: AnyCancellable?

        private static let autoRefreshInterval: TimeInterval = 300

        init(
            stats: DictationStatsModel = .shared,
            apiUsageStore: APIUsageStore = .shared,
            settingsStore: DictationSettingsStore? = nil,
            catalogStore: RewriteModelCatalogStore? = nil,
            balanceService: any ProviderBalanceFetching = ProviderBalanceService()
        ) {
            self.stats = stats
            self.apiUsageStore = apiUsageStore
            let catalogStore = catalogStore ?? .shared
            rewriteSettings =
                (settingsStore ?? DictationSettingsStore(rewriteModelCatalog: catalogStore.source))
                .rewriteSettings
            self.catalogStore = catalogStore
            self.balanceService = balanceService

            catalogCancellable = catalogStore.$catalog
                .dropFirst()
                .sink { [weak self] _ in
                    self?.rebuildAPIUsageSummary()
                }
        }

        deinit {
            balanceRefreshTask?.cancel()
        }

        func reload() {
            usageSummary = stats.usageSummary()
            activityDetails = stats.activityDetails()
            appUsage = stats.appUsage()
            rebuildAPIUsageSummary()
            refreshBalanceIfNeeded(force: false)
        }

        func refreshBalance() {
            refreshBalanceIfNeeded(force: true)
        }

        private func rebuildAPIUsageSummary() {
            let isRewriteEnabled = rewriteSettings.isRewriteEnabled
            let configuredProvider = rewriteSettings.selectedProvider
            let customBaseURL = rewriteSettings.customBaseURL
            let catalog = catalogStore.catalog
            let buckets = apiUsageStore.allBuckets()

            let latestCloudBucket =
                buckets
                .filter {
                    $0.provider != nil && $0.provider != .appleIntelligence && ($0.callCount > 0 || $0.failedCount > 0)
                }
                .max(by: { $0.updatedAt < $1.updatedAt })

            let displayProvider: DictationProvider
            if configuredProvider != .appleIntelligence {
                displayProvider = configuredProvider
                isUsingLocalAppleIntelligenceOnly = false
            } else if let latestCloud = latestCloudBucket?.provider {
                displayProvider = latestCloud
                isUsingLocalAppleIntelligenceOnly = false
            } else {
                displayProvider = .appleIntelligence
                isUsingLocalAppleIntelligenceOnly = isRewriteEnabled
            }

            let selectedModelID: String?
            if displayProvider == .custom {
                selectedModelID = rewriteSettings.customModelID
            } else if displayProvider == .appleIntelligence {
                selectedModelID = nil
            } else {
                selectedModelID = rewriteSettings.resolvedModelID(for: displayProvider)
            }

            if displayProvider == .custom {
                activeModelDisplayName = selectedModelID.flatMap { $0.isEmpty ? nil : $0 }
            } else if displayProvider == .appleIntelligence {
                activeModelDisplayName = "On-Device"
            } else if let selectedModelID {
                activeModelDisplayName =
                    catalog.model(for: displayProvider, modelID: selectedModelID)?.displayName
                    ?? selectedModelID
            } else {
                activeModelDisplayName = nil
            }

            let hasAnyCloudUsage = latestCloudBucket != nil
            let platformsWithData = Set(
                buckets
                    .filter { $0.providerRawValue == displayProvider.rawValue && $0.callCount > 0 }
                    .map(\.platform)
            )
            hasMultiDeviceData = platformsWithData.count > 1
            if !hasMultiDeviceData && apiUsageDeviceScope != .all {
                apiUsageDeviceScope = .all
            }
            shouldShowAPIUsageSection = isRewriteEnabled || hasAnyCloudUsage
            providerHealth = apiUsageStore.providerHealth(for: displayProvider)
            providerBalanceCapability = balanceService.capability(
                for: displayProvider,
                customBaseURL: displayProvider == .custom ? customBaseURL : nil
            )

            if lastBalanceProvider != displayProvider || lastBalanceCustomURL != customBaseURL {
                balanceRefreshTask?.cancel()
                lastBalanceProvider = displayProvider
                lastBalanceCustomURL = customBaseURL
                switch providerBalanceCapability {
                case .supported:
                    providerBalanceState = .idle
                case .unsupported(let reason, let billingURL):
                    providerBalanceState = .unsupported(reason: reason, billingURL: billingURL)
                }
            }

            guard shouldShowAPIUsageSection else {
                apiUsageSummary = nil
                return
            }

            apiUsageSummary = APIUsageSummaryBuilder.build(
                buckets: buckets,
                provider: displayProvider,
                activeModelID: selectedModelID,
                catalog: catalog,
                period: apiUsagePeriod,
                deviceScope: apiUsageDeviceScope
            )
        }

        private func refreshBalanceIfNeeded(force: Bool) {
            guard shouldShowAPIUsageSection, let provider = apiUsageSummary?.provider else { return }
            let customBaseURL = rewriteSettings.customBaseURL
            let capability = balanceService.capability(
                for: provider,
                customBaseURL: provider == .custom ? customBaseURL : nil
            )
            providerBalanceCapability = capability

            guard case .supported = capability else {
                if case .unsupported(let reason, let billingURL) = capability {
                    providerBalanceState = .unsupported(reason: reason, billingURL: billingURL)
                }
                return
            }

            let apiKey = (try? rewriteSettings.loadAPIKey(for: provider)) ?? ""
            guard !apiKey.isEmpty else {
                providerBalanceState = .idle
                return
            }

            if !force, let existing = providerBalanceState.snapshot,
                existing.provider == provider,
                Date().timeIntervalSince(existing.fetchedAt) < Self.autoRefreshInterval
            {
                return
            }

            if providerBalanceState.isLoading, !force { return }

            let previous = providerBalanceState.snapshot?.provider == provider ? providerBalanceState.snapshot : nil
            providerBalanceState = .loading(previous: previous)
            balanceRefreshTask?.cancel()
            let service = balanceService
            balanceRefreshTask = Task { [weak self] in
                do {
                    let snapshot = try await service.fetchBalance(
                        for: provider,
                        apiKey: apiKey,
                        customBaseURL: provider == .custom ? customBaseURL : nil
                    )
                    guard !Task.isCancelled, let self else { return }
                    guard self.apiUsageSummary?.provider == provider else { return }
                    self.providerBalanceState = .loaded(snapshot)
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    self.providerBalanceState = .failed(
                        message: "Balance unavailable",
                        previous: previous
                    )
                }
            }
        }
    }
#endif
