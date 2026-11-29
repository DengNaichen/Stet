#if os(macOS)
    import StetCore
    import SwiftUI

    struct MacOverviewSettingsView: View {
        @Environment(\.scenePhase) private var scenePhase
        @StateObject private var viewModel = MacOverviewViewModel()
        var onOpenRefineSettings: (() -> Void)? = nil

        var body: some View {
            LinearPageContainer(title: "Overview") {
                MacDictationUsageStatsView(summary: viewModel.usageSummary)
                MacDictationActivityHeatmapView(details: viewModel.activityDetails)

                if viewModel.shouldShowAPIUsageSection, let apiSummary = viewModel.apiUsageSummary {
                    MacAPIUsageOverviewView(
                        summary: apiSummary,
                        modelDisplayName: viewModel.activeModelDisplayName,
                        isLocalAppleIntelligenceOnly: viewModel.isUsingLocalAppleIntelligenceOnly,
                        hasMultiDeviceData: viewModel.hasMultiDeviceData,
                        balanceState: viewModel.providerBalanceState,
                        balanceCapability: viewModel.providerBalanceCapability,
                        providerHealth: viewModel.providerHealth,
                        catalogRevision: viewModel.catalogRevision,
                        selectedPeriod: $viewModel.apiUsagePeriod,
                        selectedDeviceScope: $viewModel.apiUsageDeviceScope,
                        onRefreshBalance: { viewModel.refreshBalance() },
                        onOpenSettings: onOpenRefineSettings
                    )
                }

                MacDictationAppUsageView(apps: viewModel.appUsage)

                Text("Time saved is compared with typing at 40 WPM.")
                    .font(MacUI.LinearTypography.rowSubtitle)
                    .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                    .padding(.leading, 2)
            }
            .onReceive(NotificationCenter.default.publisher(for: .stetCloudDataDidChange)) { _ in viewModel.reload() }
            .onReceive(NotificationCenter.default.publisher(for: .stetAPIUsageDidChange)) { _ in viewModel.reload() }
            .task { viewModel.reload() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { viewModel.reload() } }
        }
    }
#endif
