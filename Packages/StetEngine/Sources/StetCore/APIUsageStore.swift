import Foundation
import OSLog

public extension Notification.Name {
    static let stetAPIUsageDidChange = Notification.Name("StetCore.APIUsageDidChange")
}

public enum APIUsageFeature: String, Codable, Sendable, CaseIterable, Hashable {
    case rewrite
    case glossaryLearning
    case hotwordLearning
}

public enum APIUsagePlatform: String, Codable, Sendable, CaseIterable, Hashable {
    case macOS
    case iOS

    public static var current: APIUsagePlatform {
        #if os(macOS)
            return .macOS
        #else
            return .iOS
        #endif
    }
}

public struct APIUsageMetrics: Equatable, Sendable, Hashable {
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var thinkingTokens: Int
    public var reportedCost: Double?
    public var reportedCostCurrency: String?

    public nonisolated init(
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        thinkingTokens: Int = 0,
        reportedCost: Double? = nil,
        reportedCostCurrency: String? = nil
    ) {
        self.inputTokens = max(0, inputTokens)
        self.cachedInputTokens = max(0, cachedInputTokens)
        self.outputTokens = max(0, outputTokens)
        self.thinkingTokens = max(0, thinkingTokens)
        if let reportedCost, reportedCost.isFinite, reportedCost >= 0 {
            self.reportedCost = reportedCost
            self.reportedCostCurrency = reportedCostCurrency
        } else {
            self.reportedCost = nil
            self.reportedCostCurrency = nil
        }
    }

    public nonisolated var totalInputTokens: Int {
        inputTokens + cachedInputTokens
    }

    public nonisolated var totalTokens: Int {
        inputTokens + cachedInputTokens + outputTokens + thinkingTokens
    }

    public nonisolated var hasAnyTokens: Bool {
        totalTokens > 0 || (reportedCost ?? 0) > 0
    }
}

public struct APIUsageDailyBucket: Codable, Equatable, Sendable, Hashable, Identifiable {
    /// Local calendar day key in `yyyy-MM-dd` format.
    public var dayKey: String
    public var providerRawValue: String
    public var modelID: String
    public var feature: APIUsageFeature
    public var platform: APIUsagePlatform
    public var callCount: Int
    public var failedCount: Int
    public var inputTokens: Int
    public var cachedInputTokens: Int
    public var outputTokens: Int
    public var thinkingTokens: Int
    public var reportedCost: Double
    public var reportedCostCurrency: String?
    public var updatedAt: Date

    public nonisolated var id: String {
        "\(dayKey)|\(providerRawValue)|\(modelID)|\(feature.rawValue)|\(platform.rawValue)"
    }

    public nonisolated var provider: DictationProvider? {
        DictationProvider(rawValue: providerRawValue)
    }

    public nonisolated var totalInputTokens: Int {
        inputTokens + cachedInputTokens
    }

    public nonisolated var totalTokens: Int {
        inputTokens + cachedInputTokens + outputTokens + thinkingTokens
    }

    public nonisolated init(
        dayKey: String,
        providerRawValue: String,
        modelID: String,
        feature: APIUsageFeature,
        platform: APIUsagePlatform,
        callCount: Int = 0,
        failedCount: Int = 0,
        inputTokens: Int = 0,
        cachedInputTokens: Int = 0,
        outputTokens: Int = 0,
        thinkingTokens: Int = 0,
        reportedCost: Double = 0,
        reportedCostCurrency: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.dayKey = dayKey
        self.providerRawValue = providerRawValue
        self.modelID = modelID
        self.feature = feature
        self.platform = platform
        self.callCount = callCount
        self.failedCount = failedCount
        self.inputTokens = inputTokens
        self.cachedInputTokens = cachedInputTokens
        self.outputTokens = outputTokens
        self.thinkingTokens = thinkingTokens
        self.reportedCost = reportedCost
        self.reportedCostCurrency = reportedCostCurrency
        self.updatedAt = updatedAt
    }
}

public struct APIProviderHealthState: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable, Equatable {
        case healthy
        case rateLimited
        case quotaExhausted
    }

    public var status: Status
    public var statusCode: Int?
    public var message: String?
    public var updatedAt: Date

    public nonisolated init(
        status: Status,
        statusCode: Int? = nil,
        message: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.status = status
        self.statusCode = statusCode
        self.message = message
        self.updatedAt = updatedAt
    }
}

public protocol APIUsageCloudStore: AnyObject, Sendable {
    func data(forKey key: String) -> Data?
    func set(_ value: Data?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: APIUsageCloudStore {}

public protocol APIUsageRecording: Sendable {
    func recordSuccess(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        metrics: APIUsageMetrics,
        at date: Date
    )

    func recordFailure(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        healthStatus: APIProviderHealthState.Status?,
        statusCode: Int?,
        message: String?,
        at date: Date
    )
}

public extension APIUsageRecording {
    func recordSuccess(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        metrics: APIUsageMetrics
    ) {
        recordSuccess(provider: provider, modelID: modelID, feature: feature, metrics: metrics, at: Date())
    }

    func recordFailure(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        healthStatus: APIProviderHealthState.Status? = nil,
        statusCode: Int? = nil,
        message: String? = nil
    ) {
        recordFailure(
            provider: provider,
            modelID: modelID,
            feature: feature,
            healthStatus: healthStatus,
            statusCode: statusCode,
            message: message,
            at: Date()
        )
    }
}

/// Persists daily API usage buckets locally and syncs per-platform summaries via iCloud KVS.
/// Each platform owns its own KVS key (`macOS` vs `iOS`) to prevent cross-device overwrite conflicts.
public final class APIUsageStore: APIUsageRecording, @unchecked Sendable {
    private struct LocalEnvelope: Codable {
        var schemaVersion: Int = 1
        var buckets: [APIUsageDailyBucket] = []
        var providerHealth: [String: APIProviderHealthState] = [:]
    }

    private struct CloudPlatformEnvelope: Codable {
        var schemaVersion: Int = 1
        var platform: APIUsagePlatform
        var buckets: [APIUsageDailyBucket]
    }

    public static let shared: APIUsageStore = APIUsageStore.live()
    public static let retentionDays = 90

    private static let logger = Logger(subsystem: "StetCore", category: "APIUsageStore")
    private static let cloudKeyPrefix = "stet.apiUsage.v1."

    private let lock = NSLock()
    private let storageURL: URL?
    private let cloudStore: (any APIUsageCloudStore)?
    private let platform: APIUsagePlatform
    private let calendar: Calendar
    private var localBucketsByID: [String: APIUsageDailyBucket] = [:]
    private var providerHealthByRawValue: [String: APIProviderHealthState] = [:]
    private var cloudObserver: NSObjectProtocol?

    public static func live(
        platform: APIUsagePlatform = .current,
        calendar: Calendar = .current
    ) -> APIUsageStore {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return APIUsageStore(storageURL: nil, cloudStore: nil, platform: platform, calendar: calendar)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let bundleID = Bundle.main.bundleIdentifier ?? "NaichengDeng.Stet"
        let url = appSupport?
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("api-usage-v1.json")
        return APIUsageStore(
            storageURL: url,
            cloudStore: NSUbiquitousKeyValueStore.default,
            platform: platform,
            calendar: calendar
        )
    }

    public init(
        storageURL: URL?,
        cloudStore: (any APIUsageCloudStore)? = nil,
        platform: APIUsagePlatform = .current,
        calendar: Calendar = .current
    ) {
        self.storageURL = storageURL
        self.cloudStore = cloudStore
        self.platform = platform
        self.calendar = calendar
        loadFromDiskLocked()
        if cloudStore is NSUbiquitousKeyValueStore {
            cloudObserver = NotificationCenter.default.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: NSUbiquitousKeyValueStore.default,
                queue: nil
            ) { [weak self] notification in
                guard self != nil else { return }
                let changedKeys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String] ?? []
                if changedKeys.contains(where: { $0.hasPrefix(Self.cloudKeyPrefix) }) {
                    Self.postDidChange()
                }
            }
        }
    }

    deinit {
        if let cloudObserver {
            NotificationCenter.default.removeObserver(cloudObserver)
        }
    }

    public func recordSuccess(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        metrics: APIUsageMetrics,
        at date: Date
    ) {
        let dayKey = Self.dayKey(for: date, calendar: calendar)
        let normalizedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.withLock {
            let bucketKey = "\(dayKey)|\(provider.rawValue)|\(normalizedModel)|\(feature.rawValue)|\(platform.rawValue)"
            var bucket =
                localBucketsByID[bucketKey]
                ?? APIUsageDailyBucket(
                    dayKey: dayKey,
                    providerRawValue: provider.rawValue,
                    modelID: normalizedModel,
                    feature: feature,
                    platform: platform,
                    updatedAt: date
                )
            bucket.callCount += 1
            bucket.inputTokens += metrics.inputTokens
            bucket.cachedInputTokens += metrics.cachedInputTokens
            bucket.outputTokens += metrics.outputTokens
            bucket.thinkingTokens += metrics.thinkingTokens
            if let cost = metrics.reportedCost, cost > 0 {
                bucket.reportedCost += cost
                if let currency = metrics.reportedCostCurrency, !currency.isEmpty {
                    bucket.reportedCostCurrency = currency
                }
            }
            bucket.updatedAt = date
            localBucketsByID[bucketKey] = bucket

            providerHealthByRawValue[provider.rawValue] = APIProviderHealthState(
                status: .healthy,
                statusCode: 200,
                message: nil,
                updatedAt: date
            )
            pruneOldBucketsLocked(referenceDate: date)
            persistLocked()
        }
        Self.postDidChange()
    }

    public func recordFailure(
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature,
        healthStatus: APIProviderHealthState.Status?,
        statusCode: Int?,
        message: String?,
        at date: Date
    ) {
        let dayKey = Self.dayKey(for: date, calendar: calendar)
        let normalizedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        lock.withLock {
            let bucketKey = "\(dayKey)|\(provider.rawValue)|\(normalizedModel)|\(feature.rawValue)|\(platform.rawValue)"
            var bucket =
                localBucketsByID[bucketKey]
                ?? APIUsageDailyBucket(
                    dayKey: dayKey,
                    providerRawValue: provider.rawValue,
                    modelID: normalizedModel,
                    feature: feature,
                    platform: platform,
                    updatedAt: date
                )
            bucket.failedCount += 1
            bucket.updatedAt = date
            localBucketsByID[bucketKey] = bucket

            if let healthStatus {
                providerHealthByRawValue[provider.rawValue] = APIProviderHealthState(
                    status: healthStatus,
                    statusCode: statusCode,
                    message: message,
                    updatedAt: date
                )
            }
            pruneOldBucketsLocked(referenceDate: date)
            persistLocked()
        }
        Self.postDidChange()
    }

    public func allBuckets(now: Date = Date()) -> [APIUsageDailyBucket] {
        let cutoffKey = Self.cutoffDayKey(referenceDate: now, retentionDays: Self.retentionDays, calendar: calendar)
        return lock.withLock {
            var merged = localBucketsByID
            if let cloudStore {
                for targetPlatform in APIUsagePlatform.allCases {
                    let key = Self.cloudKey(for: targetPlatform)
                    guard let data = cloudStore.data(forKey: key),
                        let envelope = try? JSONDecoder().decode(CloudPlatformEnvelope.self, from: data)
                    else { continue }
                    for remoteBucket in envelope.buckets where remoteBucket.dayKey >= cutoffKey {
                        if let existing = merged[remoteBucket.id] {
                            merged[remoteBucket.id] = Self.mergeBuckets(existing, remoteBucket)
                        } else {
                            merged[remoteBucket.id] = remoteBucket
                        }
                    }
                }
            }
            return merged.values
                .filter { $0.dayKey >= cutoffKey }
                .sorted { lhs, rhs in
                    if lhs.dayKey != rhs.dayKey { return lhs.dayKey < rhs.dayKey }
                    return lhs.id < rhs.id
                }
        }
    }

    public func providerHealth(for provider: DictationProvider) -> APIProviderHealthState? {
        lock.withLock {
            providerHealthByRawValue[provider.rawValue]
        }
    }

    public func clearProviderHealth(for provider: DictationProvider) {
        lock.withLock {
            providerHealthByRawValue.removeValue(forKey: provider.rawValue)
            persistLocalLocked()
        }
        Self.postDidChange()
    }

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func date(fromDayKey dayKey: String, calendar: Calendar = .current) -> Date? {
        let parts = dayKey.split(separator: "-")
        guard parts.count == 3,
            let year = Int(parts[0]),
            let month = Int(parts[1]),
            let day = Int(parts[2])
        else { return nil }
        return calendar.date(from: DateComponents(year: year, month: month, day: day))
    }

    private static func cutoffDayKey(referenceDate: Date, retentionDays: Int, calendar: Calendar) -> String {
        let startOfToday = calendar.startOfDay(for: referenceDate)
        let cutoff = calendar.date(byAdding: .day, value: -(max(1, retentionDays) - 1), to: startOfToday) ?? startOfToday
        return dayKey(for: cutoff, calendar: calendar)
    }

    private static func cloudKey(for platform: APIUsagePlatform) -> String {
        "\(cloudKeyPrefix)\(platform.rawValue)"
    }

    private static func mergeBuckets(_ lhs: APIUsageDailyBucket, _ rhs: APIUsageDailyBucket) -> APIUsageDailyBucket {
        // Buckets are monotonic counters per day/model/feature/platform. Take max of each counter.
        APIUsageDailyBucket(
            dayKey: lhs.dayKey,
            providerRawValue: lhs.providerRawValue,
            modelID: lhs.modelID,
            feature: lhs.feature,
            platform: lhs.platform,
            callCount: max(lhs.callCount, rhs.callCount),
            failedCount: max(lhs.failedCount, rhs.failedCount),
            inputTokens: max(lhs.inputTokens, rhs.inputTokens),
            cachedInputTokens: max(lhs.cachedInputTokens, rhs.cachedInputTokens),
            outputTokens: max(lhs.outputTokens, rhs.outputTokens),
            thinkingTokens: max(lhs.thinkingTokens, rhs.thinkingTokens),
            reportedCost: max(lhs.reportedCost, rhs.reportedCost),
            reportedCostCurrency: lhs.reportedCostCurrency ?? rhs.reportedCostCurrency,
            updatedAt: max(lhs.updatedAt, rhs.updatedAt)
        )
    }

    private func loadFromDiskLocked() {
        guard let storageURL,
            let data = try? Data(contentsOf: storageURL),
            let envelope = try? JSONDecoder().decode(LocalEnvelope.self, from: data)
        else { return }
        localBucketsByID = Dictionary(uniqueKeysWithValues: envelope.buckets.map { ($0.id, $0) })
        providerHealthByRawValue = envelope.providerHealth
    }

    private func pruneOldBucketsLocked(referenceDate: Date) {
        let cutoffKey = Self.cutoffDayKey(
            referenceDate: referenceDate,
            retentionDays: Self.retentionDays,
            calendar: calendar
        )
        localBucketsByID = localBucketsByID.filter { $0.value.dayKey >= cutoffKey }
    }

    private func persistLocked() {
        persistLocalLocked()
        persistCloudLocked()
    }

    private func persistLocalLocked() {
        guard let storageURL else { return }
        let envelope = LocalEnvelope(
            schemaVersion: 1,
            buckets: Array(localBucketsByID.values),
            providerHealth: providerHealthByRawValue
        )
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            Self.logger.debug("Failed to persist local API usage: \(error.localizedDescription)")
        }
    }

    private func persistCloudLocked() {
        guard let cloudStore else { return }
        let ownBuckets = localBucketsByID.values.filter { $0.platform == platform }
        let envelope = CloudPlatformEnvelope(schemaVersion: 1, platform: platform, buckets: ownBuckets)
        guard let data = try? JSONEncoder().encode(envelope), data.count < 512_000 else { return }
        cloudStore.set(data, forKey: Self.cloudKey(for: platform))
        _ = cloudStore.synchronize()
    }

    private static func postDidChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .stetAPIUsageDidChange, object: nil)
        }
    }
}
