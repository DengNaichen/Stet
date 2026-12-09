#if os(macOS)
    import AppKit
    import StetAI
    import StetCore
    import SwiftUI

    enum MacProviderBalanceLoadState: Equatable {
        case idle
        case loading(previous: ProviderBalanceSnapshot?)
        case loaded(ProviderBalanceSnapshot)
        case failed(message: String, previous: ProviderBalanceSnapshot?)
        case unsupported(reason: String, billingURL: URL?)

        var snapshot: ProviderBalanceSnapshot? {
            switch self {
            case .loaded(let snap): return snap
            case .loading(let prev), .failed(_, let prev): return prev
            case .idle, .unsupported: return nil
            }
        }

        var isLoading: Bool {
            if case .loading = self { return true }
            return false
        }
    }

    struct MacAPIUsageOverviewView: View {
        let summary: APIUsageDashboardSummary
        let modelDisplayName: String?
        let isLocalAppleIntelligenceOnly: Bool
        let hasMultiDeviceData: Bool
        let balanceState: MacProviderBalanceLoadState
        let balanceCapability: ProviderBalanceCapability
        let providerHealth: APIProviderHealthState?
        let catalogRevision: Int
        @Binding var selectedPeriod: APIUsagePeriod
        @Binding var selectedDeviceScope: APIUsageDeviceScope
        let onRefreshBalance: () -> Void
        let onOpenSettings: (() -> Void)?

        @State private var hoveredDayID: String?

        var body: some View {
            if isLocalAppleIntelligenceOnly {
                localAppleIntelligenceCard
            } else {
                cloudUsageCard
            }
        }

        // MARK: - Local Apple Intelligence (Single Compact Row)

        private var localAppleIntelligenceCard: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("AI Refine")
                        .font(MacUI.LinearTypography.sectionLabel)
                        .foregroundStyle(MacUI.Foreground.secondary)
                        .padding(.leading, 2)

                    Spacer(minLength: 8)

                    if let onOpenSettings {
                        iconButton("gearshape", help: "Speech & Refine settings", action: onOpenSettings)
                    }
                }

                HStack(spacing: 10) {
                    Circle()
                        .fill(MacUI.Foreground.success)
                        .frame(width: 7, height: 7)

                    Text("Apple Intelligence")
                        .font(MacUI.LinearTypography.rowTitle)
                        .foregroundStyle(MacUI.Foreground.primary)

                    Text("On-device")
                        .font(MacUI.LinearTypography.rowSubtitle)
                        .foregroundStyle(MacUI.LinearSurfaces.mutedInk)

                    Spacer(minLength: 8)

                    Text("$0.00")
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(MacUI.Foreground.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: MacUI.LinearMetrics.cardCornerRadius, style: .continuous)
                        .fill(MacUI.LinearSurfaces.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: MacUI.LinearMetrics.cardCornerRadius, style: .continuous)
                        .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
                )
            }
        }

        // MARK: - Cloud API Usage Card (Restrained 2-Layer Layout)

        private var cloudUsageCard: some View {
            VStack(alignment: .leading, spacing: 6) {
                headerRow

                if let alertBanner = quotaAlert {
                    LinearInlineBanner(
                        systemImage: "exclamationmark.triangle.fill",
                        tint: alertBanner.tint,
                        text: alertBanner.message
                    )
                }

                VStack(alignment: .leading, spacing: 0) {
                    if summary.hasAnyRecordedUsage || balanceState.snapshot != nil {
                        kpiStrip
                        if summary.hasAnyRecordedUsage {
                            LinearHairlineDivider()
                            dailySpendChart
                        }
                    } else {
                        emptyUsageContent
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: MacUI.LinearMetrics.cardCornerRadius, style: .continuous)
                        .fill(MacUI.LinearSurfaces.card)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: MacUI.LinearMetrics.cardCornerRadius, style: .continuous)
                        .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: MacUI.LinearMetrics.cardCornerRadius, style: .continuous))
            }
        }

        // MARK: - Header

        private var headerRow: some View {
            HStack(alignment: .center, spacing: 6) {
                Text("AI Refine")
                    .font(MacUI.LinearTypography.sectionLabel)
                    .foregroundStyle(MacUI.Foreground.secondary)
                    .padding(.leading, 2)

                HStack(spacing: 4) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                    Text(verbatim: summary.provider.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MacUI.Foreground.secondary)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(MacUI.LinearSurfaces.elevated)
                )
                .help(modelDisplayName ?? summary.provider.displayName)

                Spacer(minLength: 8)

                if hasMultiDeviceData {
                    deviceScopeControl
                }

                periodControl

                if case .supported(_, let billingURL) = balanceCapability {
                    refreshIconButton
                    iconButton("arrow.up.right.square", help: "Open \(summary.provider.displayName) billing") {
                        NSWorkspace.shared.open(billingURL)
                    }
                } else if case .unsupported(_, let billingURL) = balanceCapability, let billingURL {
                    iconButton("arrow.up.right.square", help: "Open \(summary.provider.displayName) billing") {
                        NSWorkspace.shared.open(billingURL)
                    }
                }

                if let onOpenSettings {
                    iconButton("gearshape", help: "Speech & Refine settings", action: onOpenSettings)
                }
            }
        }

        private var statusDotColor: Color {
            if let health = providerHealth {
                switch health.status {
                case .quotaExhausted: return MacUI.Foreground.error
                case .rateLimited: return MacUI.Foreground.warning
                case .healthy: break
                }
            }
            if let snap = balanceState.snapshot {
                if !snap.isAvailable || snap.totalBalance <= 0 { return MacUI.Foreground.error }
                if snap.isLowBalance { return MacUI.Foreground.warning }
            }
            return MacUI.Foreground.success
        }

        private var quotaAlert: (tint: Color, message: String)? {
            if let health = providerHealth, health.status == .quotaExhausted {
                return (MacUI.Foreground.error, "\(summary.provider.displayName) quota exhausted.")
            }
            if let snap = balanceState.snapshot {
                if !snap.isAvailable || snap.totalBalance <= 0 {
                    return (MacUI.Foreground.error, "\(summary.provider.displayName) balance is empty.")
                }
                if snap.isLowBalance {
                    let formatted = APIUsageDashboardSummary.formatMoney(snap.totalBalance, currency: snap.currency)
                    return (MacUI.Foreground.warning, "\(summary.provider.displayName) balance low (\(formatted)).")
                }
            }
            return nil
        }

        // MARK: - 4-Cell KPI Strip

        private var kpiStrip: some View {
            HStack(spacing: 0) {
                // 1. Spend
                kpiCell(label: "Spend") {
                    Text(verbatim: spendHeadline)
                        .font(MacUI.LinearTypography.statValue)
                        .monospacedDigit()
                        .foregroundStyle(MacUI.Foreground.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .help(spendTooltip)

                verticalDivider

                // 2. Cache hit rate + green savings tag
                kpiCell(label: "Cache") {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(verbatim: String(format: "%.0f%%", summary.cacheHitRate * 100))
                            .font(MacUI.LinearTypography.statValue)
                            .monospacedDigit()
                            .foregroundStyle(MacUI.Foreground.primary)
                            .lineLimit(1)

                        if let savings = summary.estimatedCacheSavings,
                            let currency = summary.currency,
                            savings > 0
                        {
                            Text(verbatim: "-\(APIUsageDashboardSummary.formatMoney(savings, currency: currency))")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(MacUI.Foreground.success)
                                .lineLimit(1)
                        }
                    }
                }
                .help("Prompt cache hit rate and estimated savings")

                verticalDivider

                // 3. Tokens + silent 3pt color composition bar (color instead of words)
                kpiCell(label: "Tokens") {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: APIUsageDashboardSummary.formatTokens(summary.totalTokens))
                            .font(MacUI.LinearTypography.statValue)
                            .monospacedDigit()
                            .foregroundStyle(MacUI.Foreground.primary)
                            .lineLimit(1)

                        tokenMicroBar
                    }
                }
                .help(tokenTooltip)

                verticalDivider

                // 4. Balance (when provider supports it) OR Calls
                if case .supported = balanceCapability {
                    kpiCell(label: "Balance") {
                        balanceValueView
                    }
                    .help(balanceTooltip)
                } else {
                    kpiCell(label: "Calls") {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(verbatim: summary.callCount.formatted())
                                .font(MacUI.LinearTypography.statValue)
                                .monospacedDigit()
                                .foregroundStyle(MacUI.Foreground.primary)
                                .lineLimit(1)

                            if summary.failedCount > 0 {
                                Circle()
                                    .fill(MacUI.Foreground.warning)
                                    .frame(width: 6, height: 6)
                                    .help("\(summary.failedCount) failed")
                            }
                        }
                    }
                }
            }
        }

        private var spendHeadline: String {
            guard let spend = summary.estimatedSpend, let currency = summary.currency else {
                return "—"
            }
            return APIUsageDashboardSummary.formatMoney(spend, currency: currency)
        }

        private var spendTooltip: String {
            if let pricing = summary.pricingSummary {
                return "Estimated spend · Catalog rev. \(catalogRevision) (\(pricing))"
            }
            return "Estimated spend"
        }

        private var tokenTooltip: String {
            var parts = [
                "Cached \(APIUsageDashboardSummary.formatTokens(summary.cachedInputTokens))",
                "Input \(APIUsageDashboardSummary.formatTokens(summary.inputTokens))",
                "Output \(APIUsageDashboardSummary.formatTokens(summary.outputTokens))",
            ]
            if summary.thinkingTokens > 0 {
                parts.append("Thinking \(APIUsageDashboardSummary.formatTokens(summary.thinkingTokens))")
            }
            return parts.joined(separator: " · ")
        }

        private var tokenMicroBar: some View {
            let total = max(1, summary.totalTokens)
            let cachedRatio = CGFloat(summary.cachedInputTokens) / CGFloat(total)
            let uncachedRatio = CGFloat(summary.inputTokens) / CGFloat(total)
            let outputRatio = CGFloat(summary.outputTokens + summary.thinkingTokens) / CGFloat(total)

            return GeometryReader { proxy in
                let width = max(0, proxy.size.width)
                HStack(spacing: 1.5) {
                    if summary.totalTokens == 0 {
                        Capsule().fill(MacUI.LinearSurfaces.elevated)
                    } else {
                        if cachedRatio > 0 {
                            Rectangle()
                                .fill(MacUI.Foreground.success.opacity(0.85))
                                .frame(width: max(2, width * cachedRatio))
                        }
                        if uncachedRatio > 0 {
                            Rectangle()
                                .fill(MacUI.LinearBrand.accent.opacity(0.9))
                                .frame(width: max(2, width * uncachedRatio))
                        }
                        if outputRatio > 0 {
                            Rectangle()
                                .fill(Color.blue.opacity(0.75))
                                .frame(width: max(2, width * outputRatio))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 3)
            .clipShape(Capsule())
        }

        @ViewBuilder
        private var balanceValueView: some View {
            if let snap = balanceState.snapshot {
                Text(verbatim: APIUsageDashboardSummary.formatMoney(snap.totalBalance, currency: snap.currency))
                    .font(MacUI.LinearTypography.statValue)
                    .monospacedDigit()
                    .foregroundStyle(balanceAmountColor(for: snap))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else if balanceState.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(height: 21)
            } else {
                Text("—")
                    .font(MacUI.LinearTypography.statValue)
                    .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
            }
        }

        private var balanceTooltip: String {
            guard let snap = balanceState.snapshot else {
                return "Live balance from \(summary.provider.displayName)"
            }
            var parts: [String] = []
            if let topped = snap.toppedUpBalance {
                parts.append("Topped up \(APIUsageDashboardSummary.formatMoney(topped, currency: snap.currency))")
            }
            if let granted = snap.grantedBalance, granted > 0 {
                parts.append("Granted \(APIUsageDashboardSummary.formatMoney(granted, currency: snap.currency))")
            }
            if let used = snap.keyUsed, let limit = snap.keyLimit {
                parts.append(
                    "Used \(APIUsageDashboardSummary.formatMoney(used, currency: snap.currency)) / \(APIUsageDashboardSummary.formatMoney(limit, currency: snap.currency))"
                )
            }
            return parts.isEmpty ? "\(summary.provider.displayName) balance" : parts.joined(separator: " · ")
        }

        private func balanceAmountColor(for snap: ProviderBalanceSnapshot) -> Color {
            if !snap.isAvailable || snap.totalBalance <= 0 { return MacUI.Foreground.error }
            if snap.isLowBalance { return MacUI.Foreground.warning }
            return MacUI.Foreground.primary
        }

        private func kpiCell<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: label)
                    .font(MacUI.LinearTypography.statLabel)
                    .foregroundStyle(MacUI.Foreground.secondary)
                    .lineLimit(1)

                content()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        private var verticalDivider: some View {
            Rectangle()
                .fill(MacUI.LinearSurfaces.hairline)
                .frame(width: 1)
                .padding(.vertical, 8)
        }

        // MARK: - Minimal 14-Day Stacked Bars (No Legend Wall)

        private var dailySpendChart: some View {
            let points = summary.dailyPoints
            let activePoint = points.first(where: { $0.id == hoveredDayID })
            let useCostMetric = summary.currency != nil && points.contains(where: { ($0.estimatedSpend ?? 0) > 0 })
            let maxTotal: Double = max(
                points.map { point in
                    if useCostMetric {
                        return (point.estimatedSpend ?? 0) + (point.estimatedCacheSavings ?? 0)
                    }
                    return Double(point.totalTokens)
                }.max() ?? 0,
                0.0001
            )
            let maxBarHeight: CGFloat = 46
            let activeWindowKeys = Set(points.suffix(summary.period.dayCount).map(\.id))

            return VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .leading) {
                    if let activePoint {
                        hoveredDayReadout(for: activePoint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 14)

                HStack(alignment: .bottom, spacing: 5) {
                    ForEach(Array(points.enumerated()), id: \.element.id) { index, point in
                        let inWindow = activeWindowKeys.contains(point.id)
                        let isHovered = hoveredDayID == point.id
                        let primaryVal =
                            useCostMetric
                            ? (point.estimatedSpend ?? 0)
                            : Double(point.inputTokens + point.outputTokens + point.thinkingTokens)
                        let savedVal =
                            useCostMetric
                            ? (point.estimatedCacheSavings ?? 0)
                            : Double(point.cachedInputTokens)

                        VStack(spacing: 4) {
                            Spacer(minLength: 0)

                            if point.callCount == 0 {
                                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                    .fill(MacUI.LinearSurfaces.elevated)
                                    .frame(maxWidth: 24)
                                    .frame(height: 3)
                            } else {
                                let primaryHeight = max(3, CGFloat(primaryVal / maxTotal) * maxBarHeight)
                                let savedHeight = savedVal > 0 ? max(2, CGFloat(savedVal / maxTotal) * maxBarHeight) : 0
                                VStack(spacing: 0) {
                                    if savedHeight > 0 {
                                        Rectangle()
                                            .fill(MacUI.Foreground.success.opacity(isHovered ? 0.58 : 0.34))
                                            .frame(height: savedHeight)
                                    }
                                    Rectangle()
                                        .fill(MacUI.LinearBrand.accent.opacity(isHovered ? 1.0 : 0.84))
                                        .frame(height: primaryHeight)
                                }
                                .frame(maxWidth: 24)
                                .clipShape(
                                    UnevenRoundedRectangle(
                                        topLeadingRadius: 3.5,
                                        bottomLeadingRadius: 1.5,
                                        bottomTrailingRadius: 1.5,
                                        topTrailingRadius: 3.5,
                                        style: .continuous
                                    )
                                )
                            }

                            Text(verbatim: dayLabel(for: point, index: index))
                                .font(.system(size: 9.5, weight: point.isToday ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(
                                    point.isToday ? MacUI.Foreground.primary : MacUI.LinearSurfaces.mutedInk
                                )
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: maxBarHeight + 16, alignment: .bottom)
                        .opacity(inWindow || isHovered ? 1.0 : 0.30)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                hoveredDayID = point.id
                            } else if hoveredDayID == point.id {
                                hoveredDayID = nil
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }

        private func hoveredDayReadout(for point: APIUsageDailyPoint) -> some View {
            let dayText = point.isToday ? "Today" : point.date.formatted(.dateTime.month(.abbreviated).day())
            var parts = [dayText]
            if let spend = point.estimatedSpend, let currency = summary.currency {
                parts.append(APIUsageDashboardSummary.formatMoney(spend, currency: currency))
            } else {
                parts.append(APIUsageDashboardSummary.formatTokens(point.totalTokens))
            }
            if let saved = point.estimatedCacheSavings, let currency = summary.currency, saved > 0 {
                parts.append("-\(APIUsageDashboardSummary.formatMoney(saved, currency: currency))")
            }
            if point.totalInputTokens > 0 {
                parts.append(String(format: "%.0f%%", point.cacheHitRate * 100))
            }
            return Text(verbatim: parts.joined(separator: " · "))
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(MacUI.Foreground.secondary)
                .lineLimit(1)
        }

        private func dayLabel(for point: APIUsageDailyPoint, index: Int) -> String {
            if point.isToday { return "Today" }
            let day = Calendar.current.component(.day, from: point.date)
            if index == 0 || day == 1 {
                return point.date.formatted(.dateTime.month(.abbreviated).day())
            }
            return "\(day)"
        }

        // MARK: - Empty State

        private var emptyUsageContent: some View {
            HStack(spacing: 8) {
                Image(systemName: "waveform")
                    .font(.system(size: 12))
                    .foregroundStyle(MacUI.LinearSurfaces.mutedInk)
                Text("No API calls yet")
                    .font(MacUI.LinearTypography.rowSubtitle)
                    .foregroundStyle(MacUI.Foreground.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
        }

        // MARK: - Compact Controls

        private var periodControl: some View {
            HStack(spacing: 2) {
                ForEach(APIUsagePeriod.allCases) { option in
                    let isSelected = selectedPeriod == option
                    Button {
                        selectedPeriod = option
                    } label: {
                        Text(verbatim: option.shortLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(isSelected ? MacUI.Foreground.primary : MacUI.Foreground.secondaryColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2.5)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                        .fill(MacUI.LinearSurfaces.card)
                                        .shadow(color: .black.opacity(0.06), radius: 1, y: 0.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(MacUI.LinearSurfaces.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
            )
        }

        private var deviceScopeControl: some View {
            HStack(spacing: 2) {
                ForEach(APIUsageDeviceScope.allCases) { scope in
                    let isSelected = selectedDeviceScope == scope
                    Button {
                        selectedDeviceScope = scope
                    } label: {
                        Image(systemName: deviceIconName(for: scope))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isSelected ? MacUI.Foreground.primary : MacUI.Foreground.secondaryColor)
                            .frame(width: 22, height: 18)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                        .fill(MacUI.LinearSurfaces.card)
                                        .shadow(color: .black.opacity(0.06), radius: 1, y: 0.5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .help(scope.shortLabel)
                }
            }
            .padding(2)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(MacUI.LinearSurfaces.elevated)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .strokeBorder(MacUI.LinearSurfaces.hairline, lineWidth: 1)
            )
        }

        private func deviceIconName(for scope: APIUsageDeviceScope) -> String {
            switch scope {
            case .all: return "laptopcomputer.and.iphone"
            case .macOS: return "laptopcomputer"
            case .iOS: return "iphone"
            }
        }

        private var refreshIconButton: some View {
            Button(action: onRefreshBalance) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MacUI.Foreground.secondary)
                    .rotationEffect(.degrees(balanceState.isLoading ? 360 : 0))
                    .animation(
                        balanceState.isLoading
                            ? .linear(duration: 0.7).repeatForever(autoreverses: false)
                            : .default,
                        value: balanceState.isLoading
                    )
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(MacUI.LinearSurfaces.elevated)
                    )
            }
            .buttonStyle(.plain)
            .disabled(balanceState.isLoading)
            .help("Refresh balance")
        }

        private func iconButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
            Button(action: action) {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MacUI.Foreground.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(MacUI.LinearSurfaces.elevated)
                    )
            }
            .buttonStyle(.plain)
            .help(help)
        }
    }
#endif
