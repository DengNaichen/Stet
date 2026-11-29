import Foundation

public struct DictionaryTermStats: Codable, Equatable, Sendable {
    public var addedAt: Date
    public var lastSeenAt: Date?
    public var hitCount: Int
    public var correctionCount: Int

    public init(
        addedAt: Date,
        lastSeenAt: Date? = nil,
        hitCount: Int = 0,
        correctionCount: Int = 0
    ) {
        self.addedAt = addedAt
        self.lastSeenAt = lastSeenAt
        self.hitCount = hitCount
        self.correctionCount = correctionCount
    }
}

private final class LockedTermStatsDefaults: @unchecked Sendable {
    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    func load() -> [String: DictionaryTermStats] {
        lock.lock()
        defer { lock.unlock() }
        return decodeLocked()
    }

    @discardableResult
    func mutate(_ update: (inout [String: DictionaryTermStats]) -> Bool) -> [String: DictionaryTermStats] {
        lock.lock()
        defer { lock.unlock() }
        var map = decodeLocked()
        if update(&map) {
            encodeLocked(map)
        }
        return map
    }

    func clear() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: key)
    }

    private func decodeLocked() -> [String: DictionaryTermStats] {
        guard let data = defaults.data(forKey: key),
            let decoded = try? JSONDecoder().decode([String: DictionaryTermStats].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private func encodeLocked(_ map: [String: DictionaryTermStats]) {
        guard let data = try? JSONEncoder().encode(map) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Local-only usage and recency statistics for personal dictionary entries.
/// Kept in local UserDefaults (never iCloud KVS) so frequent dictation hits do not cause sync churn.
public struct DictionaryTermStatsStore: Sendable {
    private let storage: LockedTermStatsDefaults

    public init(
        defaults: UserDefaults = .standard,
        key: String = "dictionary.termStats.v1"
    ) {
        self.storage = LockedTermStatsDefaults(defaults: defaults, key: key)
    }

    public static func defaultKey(forEntriesKey entriesKey: String) -> String {
        entriesKey == "dictionary.entries" ? "dictionary.termStats.v1" : entriesKey + ".termStats.v1"
    }

    public func loadStats() -> [String: DictionaryTermStats] {
        storage.load()
    }

    @discardableResult
    public func ensureAdded(_ terms: [String], at now: Date = Date()) -> [String: DictionaryTermStats] {
        guard !terms.isEmpty else { return storage.load() }
        return storage.mutate { map in
            var changed = false
            for term in terms {
                let key = Self.lookupKey(for: term)
                guard !key.isEmpty, map[key] == nil else { continue }
                map[key] = DictionaryTermStats(addedAt: now)
                changed = true
            }
            return changed
        }
    }

    @discardableResult
    public func recordCorrectionLearning(_ terms: [String], at now: Date = Date()) -> [String: DictionaryTermStats] {
        guard !terms.isEmpty else { return storage.load() }
        return storage.mutate { map in
            var changed = false
            var seen = Set<String>()
            for term in terms {
                let key = Self.lookupKey(for: term)
                guard !key.isEmpty, seen.insert(key).inserted else { continue }
                var entry = map[key] ?? DictionaryTermStats(addedAt: now)
                entry.correctionCount += 1
                entry.lastSeenAt = now
                map[key] = entry
                changed = true
            }
            return changed
        }
    }

    @discardableResult
    public func recordTranscriptHits(
        in text: String,
        knownTerms: [String],
        at now: Date = Date()
    ) -> [String] {
        let normalizedText = Self.normalizeText(text)
        guard !normalizedText.isEmpty, !knownTerms.isEmpty else { return [] }

        let textScalars = Array(normalizedText.unicodeScalars)
        var matchedKeys: [String] = []
        var seen = Set<String>()

        for term in knownTerms {
            let key = Self.lookupKey(for: term)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            if Self.containsBoundaryAware(needle: key, in: textScalars) {
                matchedKeys.append(key)
            }
        }

        guard !matchedKeys.isEmpty else { return [] }

        storage.mutate { map in
            for key in matchedKeys {
                var entry = map[key] ?? DictionaryTermStats(addedAt: now)
                entry.hitCount += 1
                entry.lastSeenAt = now
                map[key] = entry
            }
            return true
        }
        return matchedKeys
    }

    public func removeStats(for terms: [String]) {
        guard !terms.isEmpty else { return }
        let keys = Set(terms.map(Self.lookupKey))
        storage.mutate { map in
            var changed = false
            for key in keys where map.removeValue(forKey: key) != nil {
                changed = true
            }
            return changed
        }
    }

    public func clear() {
        storage.clear()
    }

    public static func lookupKey(for term: String) -> String {
        normalizeText(term)
    }

    private static func normalizeText(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func containsBoundaryAware(needle: String, in haystackScalars: [Unicode.Scalar]) -> Bool {
        let needleScalars = Array(needle.unicodeScalars)
        guard !needleScalars.isEmpty, needleScalars.count <= haystackScalars.count else { return false }

        let checkLeading = isNonCJKWordScalar(needleScalars[0])
        let checkTrailing = isNonCJKWordScalar(needleScalars[needleScalars.count - 1])
        let limit = haystackScalars.count - needleScalars.count

        var index = 0
        while index <= limit {
            if haystackScalars[index..<(index + needleScalars.count)].elementsEqual(needleScalars) {
                let leadingOK = !checkLeading || index == 0 || !isNonCJKWordScalar(haystackScalars[index - 1])
                let trailingIndex = index + needleScalars.count
                let trailingOK =
                    !checkTrailing || trailingIndex == haystackScalars.count
                    || !isNonCJKWordScalar(haystackScalars[trailingIndex])
                if leadingOK && trailingOK {
                    return true
                }
            }
            index += 1
        }
        return false
    }

    private static func isNonCJKWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        let isCJK =
            (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value)
            || (0xF900...0xFAFF).contains(value) || (0x20000...0x323AF).contains(value)
            || (0x3040...0x30FF).contains(value) || (0x31F0...0x31FF).contains(value)
        guard !isCJK else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return scalar == "_"
        }
    }
}

public enum DictionaryTermRanker: Sendable {
    public static let maximumRewriteTermCount = 50
    public static let automaticDormancyDays: Double = 30
    public static let newTermBoostDays: Double = 7
    public static let recencyHalfLifeDays: Double = 14

    private static let secondsPerDay: TimeInterval = 86_400

    public static func isDormant(
        _ entry: GlossaryEntry,
        stats: DictionaryTermStats?,
        now: Date = Date()
    ) -> Bool {
        guard entry.source == .automatic, let stats else { return false }
        let anchor = stats.lastSeenAt ?? stats.addedAt
        let elapsedDays = now.timeIntervalSince(anchor) / secondsPerDay
        return elapsedDays >= automaticDormancyDays
    }

    public static func score(
        for entry: GlossaryEntry,
        stats: DictionaryTermStats?,
        now: Date = Date()
    ) -> Double {
        let baseScore: Double = entry.source == .manual ? 10.0 : 2.0

        let ageDays: Double
        if let addedAt = stats?.addedAt {
            ageDays = max(0, now.timeIntervalSince(addedAt) / secondsPerDay)
        } else {
            ageDays = 0
        }
        let newTermBoost: Double = ageDays <= newTermBoostDays ? 6.0 : 0.0

        let correctionCount = min(max(stats?.correctionCount ?? 0, 0), 5)
        let correctionBoost = Double(correctionCount) * 4.0

        let activityBoost: Double
        if let lastSeenAt = stats?.lastSeenAt, let hitCount = stats?.hitCount, hitCount > 0 {
            let daysSinceSeen = max(0, now.timeIntervalSince(lastSeenAt) / secondsPerDay)
            let recencyFactor = pow(0.5, daysSinceSeen / recencyHalfLifeDays)
            activityBoost = log2(1.0 + Double(hitCount)) * 3.0 * recencyFactor
        } else {
            activityBoost = 0.0
        }

        return baseScore + newTermBoost + correctionBoost + activityBoost
    }

    public static func dormantAutomaticRecords(
        from records: [GlossaryEntry],
        stats: [String: DictionaryTermStats],
        now: Date = Date()
    ) -> [GlossaryEntry] {
        records.filter { entry in
            isDormant(entry, stats: stats[DictionaryTermStatsStore.lookupKey(for: entry.term)], now: now)
        }
    }

    public static func rankedActiveRecords(
        from records: [GlossaryEntry],
        stats: [String: DictionaryTermStats],
        now: Date = Date()
    ) -> [GlossaryEntry] {
        let scored: [(index: Int, entry: GlossaryEntry, score: Double)] = records.enumerated().compactMap {
            index, entry in
            let entryStats = stats[DictionaryTermStatsStore.lookupKey(for: entry.term)]
            guard !isDormant(entry, stats: entryStats, now: now) else { return nil }
            return (index, entry, score(for: entry, stats: entryStats, now: now))
        }

        return scored.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.index < rhs.index
        }.map(\.entry)
    }

    public static func rewritePreferredSpellings(
        from records: [GlossaryEntry],
        stats: [String: DictionaryTermStats],
        now: Date = Date(),
        limit: Int = maximumRewriteTermCount
    ) -> [String] {
        guard limit > 0 else { return [] }
        return Array(rankedActiveRecords(from: records, stats: stats, now: now).prefix(limit)).map(\.term)
    }
}
