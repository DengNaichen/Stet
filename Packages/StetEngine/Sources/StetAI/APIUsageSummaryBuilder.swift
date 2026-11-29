import Foundation
import StetCore

public enum APIUsagePeriod: String, CaseIterable, Identifiable, Sendable {
    case today
    case sevenDays
    case fourteenDays

    public var id: String { rawValue }

    public var dayCount: Int {
        switch self {
        case .today: return 1
        case .sevenDays: return 7
        case .fourteenDays: return 14
        }
    }

    public var shortLabel: String {
        switch self {
        case .today: return "Today"
        case .sevenDays: return "7D"
        case .fourteenDays: return "14D"
        }
    }
}

public enum APIUsageDeviceScope: String, CaseIterable, Identifiable, Sendable {
    case all
    case macOS
    case iOS

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .all: return "All Devices"
        case .macOS: return "Mac"
        case .iOS: return "iPhone"
        }
    }

    public func matches(_ platform: APIUsagePlatform) -> Bool {
        switch self {
        case .all: return true
        case .macOS: return platform == .macOS
        case .iOS: return platform == .iOS
        }
    }
}

public struct APIUsageDailyPoint: Equatable, Identifiable, Sendable {
    public let id: String
    public let date: Date
    public let isToday: Bool
    public let callCount: Int
    public let failedCount: Int
    public let inputTokens: Int
    public let cachedInputTokens: Int
    public let outputTokens: Int
    public let thinkingTokens: Int
    public let estimatedSpend: Double?
    public let estimatedCacheSavings: Double?

    public var totalInputTokens: Int { inputTokens + cachedInputTokens }
    public var totalTokens: Int { inputTokens + cachedInputTokens + outputTokens + thinkingTokens }
    public var cacheHitRate: Double {
        guard totalInputTokens > 0 else { return 0 }
        return Double(cachedInputTokens) / Double(totalInputTokens)
    }
}

public struct APIUsageFeatureBreakdown: Equatable, Sendable {
    public let refineCalls: Int
    public let refineSpend: Double?
    public let learningCalls: Int
    public let learningSpend: Double?

    public var refineSpendShare: Double {
        let total = (refineSpend ?? 0) + (learningSpend ?? 0)
        if total > 0 { return (refineSpend ?? 0) / total }
        let totalCalls = refineCalls + learningCalls
        return totalCalls > 0 ? Double(refineCalls) / Double(totalCalls) : 0
    }

    public var learningSpendShare: Double {
        let total = (refineSpend ?? 0) + (learningSpend ?? 0)
        if total > 0 { return (learningSpend ?? 0) / total }
        let totalCalls = refineCalls + learningCalls
        return totalCalls > 0 ? Double(learningCalls) / Double(totalCalls) : 0
    }
}

public struct APIUsageDashboardSummary: Equatable, Sendable {
    public let provider: DictationProvider
    public let currency: String?
    public let period: APIUsagePeriod
    public let deviceScope: APIUsageDeviceScope
    public let callCount: Int
    public let failedCount: Int
    public let inputTokens: Int
    public let cachedInputTokens: Int
    public let outputTokens: Int
    public let thinkingTokens: Int
    public let estimatedSpend: Double?
    public let estimatedCacheSavings: Double?
    public let todaySpend: Double?
    public let todayCalls: Int
    public let dailyPoints: [APIUsageDailyPoint]
    public let featureBreakdown: APIUsageFeatureBreakdown
    public let pricingSummary: String?
    public let hasAnyRecordedUsage: Bool

    public var totalInputTokens: Int { inputTokens + cachedInputTokens }
    public var totalTokens: Int { inputTokens + cachedInputTokens + outputTokens + thinkingTokens }
    public var billableTokens: Int { inputTokens + outputTokens + thinkingTokens }
    public var cacheHitRate: Double {
        guard totalInputTokens > 0 else { return 0 }
        return Double(cachedInputTokens) / Double(totalInputTokens)
    }
    public var averageDailySpend: Double? {
        guard let estimatedSpend else { return nil }
        return estimatedSpend / Double(max(1, period.dayCount))
    }
    public var averageCostPerCall: Double? {
        guard let estimatedSpend, callCount > 0 else { return nil }
        return estimatedSpend / Double(callCount)
    }

    public static func formatMoney(_ amount: Double, currency: String) -> String {
        let symbol = currencySymbol(for: currency)
        if amount <= 0 { return "\(symbol)0.00" }
        if amount < 0.01 { return String(format: "%@%.4f", symbol, amount) }
        if amount < 1.0 { return String(format: "%@%.3f", symbol, amount) }
        return String(format: "%@%.2f", symbol, amount)
    }

    public static func currencySymbol(for currency: String) -> String {
        switch currency.uppercased() {
        case "CNY", "RMB": return "¥"
        case "USD": return "$"
        case "EUR": return "€"
        case "GBP": return "£"
        default: return "\(currency.uppercased()) "
        }
    }

    public static func formatTokens(_ count: Int) -> String {
        switch count {
        case 1_000_000...:
            return String(format: "%.2fM", Double(count) / 1_000_000.0)
        case 1_000...:
            return String(format: "%.1fk", Double(count) / 1_000.0)
        default:
            return "\(count)"
        }
    }
}

public enum APIUsageSummaryBuilder {
    public static func build(
        buckets: [APIUsageDailyBucket],
        provider: DictationProvider,
        activeModelID: String?,
        catalog: RewriteModelCatalog,
        period: APIUsagePeriod,
        deviceScope: APIUsageDeviceScope,
        chartDays: Int = 14,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> APIUsageDashboardSummary {
        let providerBuckets = buckets.filter {
            $0.providerRawValue == provider.rawValue && deviceScope.matches($0.platform)
        }
        let hasAnyRecordedUsage = buckets.contains {
            $0.providerRawValue == provider.rawValue && ($0.callCount > 0 || $0.failedCount > 0)
        }

        let resolvedModelID = activeModelID ?? catalog.resolvedModelID(for: provider, preferredID: nil) ?? ""
        let activePricing = catalog.pricing(for: provider, modelID: resolvedModelID)
        let dominantCurrency =
            activePricing?.currency
            ?? providerBuckets.compactMap(\.reportedCostCurrency).first

        let todayStart = calendar.startOfDay(for: now)
        let totalChartDays = max(chartDays, period.dayCount)
        let dayDates: [Date] = (0..<totalChartDays).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: todayStart)
        }

        let groupedByDay = Dictionary(grouping: providerBuckets, by: \.dayKey)

        func costForBucket(_ bucket: APIUsageDailyBucket) -> (spend: Double?, savings: Double?) {
            let pricing = catalog.pricing(for: provider, modelID: bucket.modelID) ?? activePricing
            let spend: Double?
            if bucket.reportedCost > 0 {
                spend = bucket.reportedCost
            } else if let pricing {
                spend = pricing.estimatedCost(
                    inputTokens: bucket.inputTokens,
                    cachedInputTokens: bucket.cachedInputTokens,
                    outputTokens: bucket.outputTokens,
                    thinkingTokens: bucket.thinkingTokens
                )
            } else {
                spend = nil
            }
            let savings = pricing?.estimatedCacheSavings(cachedInputTokens: bucket.cachedInputTokens)
            return (spend, savings)
        }

        let dailyPoints: [APIUsageDailyPoint] = dayDates.map { date in
            let key = APIUsageStore.dayKey(for: date, calendar: calendar)
            let dayBuckets = groupedByDay[key] ?? []
            var calls = 0
            var failed = 0
            var input = 0
            var cached = 0
            var output = 0
            var thinking = 0
            var spendSum = 0.0
            var hasSpend = activePricing != nil
            var savingsSum = 0.0
            var hasSavings = activePricing != nil

            for bucket in dayBuckets {
                calls += bucket.callCount
                failed += bucket.failedCount
                input += bucket.inputTokens
                cached += bucket.cachedInputTokens
                output += bucket.outputTokens
                thinking += bucket.thinkingTokens
                let (spend, savings) = costForBucket(bucket)
                if let spend {
                    spendSum += spend
                    hasSpend = true
                }
                if let savings {
                    savingsSum += savings
                    hasSavings = true
                }
            }

            return APIUsageDailyPoint(
                id: key,
                date: date,
                isToday: calendar.isDate(date, inSameDayAs: todayStart),
                callCount: calls,
                failedCount: failed,
                inputTokens: input,
                cachedInputTokens: cached,
                outputTokens: output,
                thinkingTokens: thinking,
                estimatedSpend: hasSpend ? spendSum : nil,
                estimatedCacheSavings: hasSavings ? savingsSum : nil
            )
        }

        let periodDayKeys = Set(dailyPoints.suffix(period.dayCount).map(\.id))
        let periodBuckets = providerBuckets.filter { periodDayKeys.contains($0.dayKey) }

        var totalCalls = 0
        var totalFailed = 0
        var totalInput = 0
        var totalCached = 0
        var totalOutput = 0
        var totalThinking = 0
        var totalSpend = 0.0
        var hasSpend = activePricing != nil
        var totalSavings = 0.0
        var hasSavings = activePricing != nil

        var refineCalls = 0
        var refineSpend = 0.0
        var learningCalls = 0
        var learningSpend = 0.0

        for bucket in periodBuckets {
            totalCalls += bucket.callCount
            totalFailed += bucket.failedCount
            totalInput += bucket.inputTokens
            totalCached += bucket.cachedInputTokens
            totalOutput += bucket.outputTokens
            totalThinking += bucket.thinkingTokens

            let (spend, savings) = costForBucket(bucket)
            if let spend {
                totalSpend += spend
                hasSpend = true
            }
            if let savings {
                totalSavings += savings
                hasSavings = true
            }

            switch bucket.feature {
            case .rewrite:
                refineCalls += bucket.callCount
                refineSpend += spend ?? 0
            case .glossaryLearning, .hotwordLearning:
                learningCalls += bucket.callCount
                learningSpend += spend ?? 0
            }
        }

        let todayPoint = dailyPoints.last
        let pricingSummary: String?
        if let activePricing {
            let symbol = APIUsageDashboardSummary.currencySymbol(for: activePricing.currency)
            pricingSummary =
                "\(symbol)\(formatRate(activePricing.cachedInputPerMillion))/M cached · \(symbol)\(formatRate(activePricing.inputPerMillion))/M input · \(symbol)\(formatRate(activePricing.outputPerMillion))/M output"
        } else {
            pricingSummary = nil
        }

        return APIUsageDashboardSummary(
            provider: provider,
            currency: dominantCurrency,
            period: period,
            deviceScope: deviceScope,
            callCount: totalCalls,
            failedCount: totalFailed,
            inputTokens: totalInput,
            cachedInputTokens: totalCached,
            outputTokens: totalOutput,
            thinkingTokens: totalThinking,
            estimatedSpend: hasSpend ? totalSpend : nil,
            estimatedCacheSavings: hasSavings ? totalSavings : nil,
            todaySpend: todayPoint?.estimatedSpend,
            todayCalls: todayPoint?.callCount ?? 0,
            dailyPoints: Array(dailyPoints.suffix(chartDays)),
            featureBreakdown: APIUsageFeatureBreakdown(
                refineCalls: refineCalls,
                refineSpend: hasSpend ? refineSpend : nil,
                learningCalls: learningCalls,
                learningSpend: hasSpend ? learningSpend : nil
            ),
            pricingSummary: pricingSummary,
            hasAnyRecordedUsage: hasAnyRecordedUsage
        )
    }

    private static func formatRate(_ value: Double) -> String {
        if value == value.rounded() {
            return String(format: "%.1f", value)
        }
        if (value * 100).rounded() == value * 100 {
            return String(format: "%.2f", value)
        }
        return String(format: "%.4g", value)
    }
}
