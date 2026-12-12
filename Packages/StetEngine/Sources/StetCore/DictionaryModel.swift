import Foundation

public extension Notification.Name {
    static let dictionaryDidSync = Notification.Name("StetCore.DictionaryDidSync")
}

public struct DictionaryImportResult: Equatable, Sendable {
    public let addedCount: Int
    public let skippedCount: Int

    public init(addedCount: Int, skippedCount: Int) {
        self.addedCount = addedCount
        self.skippedCount = skippedCount
    }
}

public enum DictionaryImportError: Error, Equatable, LocalizedError {
    case fileTooLarge(byteCount: Int)
    case dictionaryWouldExceedLimit
    case unreadable
    case empty

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            return "This file is too large to import. Use a file smaller than 512 KB."
        case .dictionaryWouldExceedLimit:
            return "Importing these terms would make the synced dictionary too large."
        case .unreadable:
            return "Stet could not read that file as text."
        case .empty:
            return "That file does not contain any dictionary terms."
        }
    }
}

/// `UserDefaults` supports access from multiple threads and tasks, but is not
/// declared `Sendable` by Foundation. Keep that unchecked boundary limited to
/// the enabled-flag operations used by `DictionaryModel`.
private final class DictionaryDefaultsStore: @unchecked Sendable {
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func loadIsEnabled(forKey key: String) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    func saveIsEnabled(_ enabled: Bool, forKey key: String) {
        defaults.set(enabled, forKey: key)
    }
}

protocol DictionaryCloudStore: AnyObject {
    func array(forKey key: String) -> [Any]?
    func dictionary(forKey key: String) -> [String: Any]?
    func set(_ value: Any?, forKey key: String)
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: DictionaryCloudStore {}

public final class SyncedDictionaryStore: @unchecked Sendable {
    private static let lock = NSRecursiveLock()
    private let defaults: UserDefaults
    private let cloudStore: (any DictionaryCloudStore)?
    private let entriesKey: String
    private let provenanceKey: String
    private let notificationCenter: NotificationCenter
    private let changeNotification: Notification.Name
    private var cloudObserver: NSObjectProtocol?

    public convenience init(
        defaults: UserDefaults = .standard,
        cloudStore: NSUbiquitousKeyValueStore = .default,
        entriesKey: String = "dictionary.entries",
        notificationCenter: NotificationCenter = .default,
        changeNotification: Notification.Name = .dictionaryDidSync
    ) {
        self.init(
            defaults: defaults, cloud: cloudStore, entriesKey: entriesKey,
            notificationCenter: notificationCenter, changeNotification: changeNotification)
    }

    init(
        defaults: UserDefaults, cloud cloudStore: (any DictionaryCloudStore)?, entriesKey: String,
        notificationCenter: NotificationCenter = .default, changeNotification: Notification.Name = .dictionaryDidSync
    ) {
        self.defaults = defaults
        self.cloudStore = cloudStore
        self.entriesKey = entriesKey
        let provenanceKey = entriesKey + ".provenance.v1"
        self.provenanceKey = provenanceKey
        self.notificationCenter = notificationCenter
        self.changeNotification = changeNotification
        guard let cloudStore else { return }
        self.cloudObserver = notificationCenter.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloudStore,
            queue: nil
        ) { [weak self] notification in
            self?.receiveCloudChange(notification)
        }

        cloudStore.synchronize()
        _ = loadRecords()
    }

    deinit {
        if let cloudObserver { notificationCenter.removeObserver(cloudObserver) }
    }

    private func receiveCloudChange(_ notification: Notification) {
        if let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String],
            !keys.contains(entriesKey), !keys.contains(provenanceKey)
        {
            return
        }
        Self.lock.lock()
        let records = readRecords(externalChange: true)
        Self.lock.unlock()
        notificationCenter.post(name: changeNotification, object: nil, userInfo: ["entries": records.map(\.term)])
    }

    public func loadEntries() -> [String] { loadRecords().map(\.term) }

    public func loadRecords() -> [GlossaryEntry] {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        return readRecords()
    }

    private func readRecords(externalChange: Bool = false) -> [GlossaryEntry] {
        let cloudEntries = cloudStore?.array(forKey: entriesKey)
        let sources = cloudStore?.dictionary(forKey: provenanceKey) as? [String: String] ?? [:]
        let cloud = Self.decodeRecords(cloudEntries ?? [], sources: sources)
        let local = Self.decodeRecords(
            defaults.array(forKey: entriesKey) ?? [],
            sources: defaults.dictionary(forKey: provenanceKey) as? [String: String] ?? [:])
        let marker =
            entriesKey == "dictionary.entries" ? "dictionary.kvs.unifiedMergeV1" : entriesKey + ".unifiedMergeV1"
        if cloudEntries != nil {
            if !defaults.bool(forKey: marker) {
                defaults.set(true, forKey: marker)
                if !local.isEmpty, !cloud.isEmpty {
                    let merged = GlossaryEntry.normalized(cloud + local)
                    writeRecords(merged)
                    return merged
                }
            }
            defaults.set(cloud.map(\.term), forKey: entriesKey)
            defaults.set(sources, forKey: provenanceKey)
            return cloud
        }
        if externalChange {
            defaults.set(true, forKey: marker)
            defaults.set(cloud.map(\.term), forKey: entriesKey)
            defaults.set(sources, forKey: provenanceKey)
            return cloud
        }
        return local
    }

    public func saveEntries(_ entries: [String]) {
        updateRecords { existing in
            let sources = Dictionary(uniqueKeysWithValues: existing.map { ($0.term.lowercased(), $0.source) })
            return DictionaryModel.normalizedEntries(entries).map {
                GlossaryEntry(term: $0, source: sources[$0.lowercased()] ?? .manual)
            }
        }
    }

    @discardableResult
    func updateRecords(_ update: ([GlossaryEntry]) -> [GlossaryEntry]) -> [GlossaryEntry] {
        Self.lock.lock()
        let records = GlossaryEntry.normalized(update(readRecords()))
        let marker =
            entriesKey == "dictionary.entries" ? "dictionary.kvs.unifiedMergeV1" : entriesKey + ".unifiedMergeV1"
        defaults.set(true, forKey: marker)
        writeRecords(records)
        Self.lock.unlock()
        // Notify outside the lock; a main-queue observer may read from another thread.
        notificationCenter.post(
            name: changeNotification, object: nil, userInfo: ["entries": records.map(\.term)]
        )
        return records
    }

    private func writeRecords(_ records: [GlossaryEntry]) {
        // Keep the original text-array wire format; provenance is an additive sidecar.
        let sources = Dictionary(uniqueKeysWithValues: records.map { ($0.term, $0.source.rawValue) })
        defaults.set(records.map(\.term), forKey: entriesKey)
        defaults.set(sources, forKey: provenanceKey)
        cloudStore?.set(sources, forKey: provenanceKey)
        cloudStore?.set(records.map(\.term), forKey: entriesKey)
        cloudStore?.synchronize()
    }

    private static func decodeRecords(_ entries: [Any], sources: [String: String]) -> [GlossaryEntry] {
        GlossaryEntry.normalized(
            entries.compactMap { value in
                if let term = value as? String {
                    return .init(term: term, source: GlossaryEntry.Source(rawValue: sources[term] ?? "") ?? .manual)
                }
                guard let record = value as? [String: String], let term = record["term"] else { return nil }
                return .init(term: term, source: GlossaryEntry.Source(rawValue: record["source"] ?? "") ?? .manual)
            })
    }
}

public struct DictionaryModel: Sendable {
    private let syncedStore: SyncedDictionaryStore
    private let defaultsStore: DictionaryDefaultsStore
    private let statsStore: DictionaryTermStatsStore
    private let enabledKey: String

    public init(
        defaults: UserDefaults = .standard,
        syncedStore: SyncedDictionaryStore? = nil,
        entriesKey: String = "dictionary.entries",
        enabledKey: String = "dictionary.enabled",
        observeCloudChanges: Bool = true
    ) {
        self.defaultsStore = DictionaryDefaultsStore(defaults: defaults)
        self.statsStore = DictionaryTermStatsStore(
            defaults: defaults,
            key: DictionaryTermStatsStore.defaultKey(forEntriesKey: entriesKey)
        )
        self.enabledKey = enabledKey
        self.syncedStore =
            syncedStore
            ?? SyncedDictionaryStore(
                defaults: defaults,
                cloud: observeCloudChanges ? NSUbiquitousKeyValueStore.default : nil,
                entriesKey: entriesKey
            )
    }

    public func loadEntries() -> [String] {
        syncedStore.loadEntries()
    }

    public func loadRecords() -> [GlossaryEntry] { syncedStore.loadRecords() }

    public func loadTermStats(at now: Date = Date()) -> [String: DictionaryTermStats] {
        let records = syncedStore.loadRecords()
        return statsStore.ensureAdded(records.map(\.term), at: now)
    }

    public func loadRankedActiveRecords(at now: Date = Date()) -> [GlossaryEntry] {
        let records = syncedStore.loadRecords()
        let stats = statsStore.ensureAdded(records.map(\.term), at: now)
        return DictionaryTermRanker.rankedActiveRecords(from: records, stats: stats, now: now)
    }

    public func loadRewritePreferredSpellings(
        at now: Date = Date(),
        limit: Int = DictionaryTermRanker.maximumRewriteTermCount
    ) -> [String] {
        let records = syncedStore.loadRecords()
        let stats = statsStore.ensureAdded(records.map(\.term), at: now)
        return DictionaryTermRanker.rewritePreferredSpellings(from: records, stats: stats, now: now, limit: limit)
    }

    public func loadDormantAutomaticRecords(at now: Date = Date()) -> [GlossaryEntry] {
        let records = syncedStore.loadRecords()
        let stats = statsStore.ensureAdded(records.map(\.term), at: now)
        return DictionaryTermRanker.dormantAutomaticRecords(from: records, stats: stats, now: now)
    }

    @discardableResult
    public func recordTranscriptHits(in text: String, at now: Date = Date()) -> [String] {
        guard loadIsEnabled() else { return [] }
        let terms = syncedStore.loadEntries()
        guard !terms.isEmpty else { return [] }
        _ = statsStore.ensureAdded(terms, at: now)
        return statsStore.recordTranscriptHits(in: text, knownTerms: terms, at: now)
    }

    @discardableResult
    public func removeDormantAutomaticEntries(at now: Date = Date()) -> Int {
        let dormant = loadDormantAutomaticRecords(at: now)
        guard !dormant.isEmpty else { return 0 }
        let dormantKeys = Set(dormant.map { Self.lookupKey(for: $0.term) })
        _ = syncedStore.updateRecords { current in
            current.filter { entry in
                !(entry.source == .automatic && dormantKeys.contains(Self.lookupKey(for: entry.term)))
            }
        }
        statsStore.removeStats(for: dormant.map(\.term))
        return dormant.count
    }

    @discardableResult
    public func promoteToManual(_ term: String, at now: Date = Date()) -> [GlossaryEntry] {
        let records = syncedStore.updateRecords {
            GlossaryEntry.merging($0, terms: [term], source: .manual)
        }
        _ = statsStore.ensureAdded([term], at: now)
        return records
    }

    public func loadIsEnabled() -> Bool {
        defaultsStore.loadIsEnabled(forKey: enabledKey)
    }

    public func saveEntries(_ entries: [String]) {
        syncedStore.saveEntries(entries)
        _ = statsStore.ensureAdded(entries)
    }

    public func saveIsEnabled(_ enabled: Bool) {
        defaultsStore.saveIsEnabled(enabled, forKey: enabledKey)
    }

    public func addEntries(from rawInput: String) -> [String] {
        let terms = Self.words(from: rawInput)
        let saved = syncedStore.updateRecords {
            GlossaryEntry.merging($0, terms: terms, source: .manual)
        }.map(\.term)
        _ = statsStore.ensureAdded(terms)
        return saved
    }

    public static let maximumImportFileByteCount = 512_000
    public static let maximumStoredUTF8ByteCount = 800_000

    public func importEntries(
        from rawInput: String,
        format: DictionaryImportFormat = .plainText
    ) throws -> DictionaryImportResult {
        let incomingRecords: [GlossaryEntry]
        switch format {
        case .plainText:
            incomingRecords = Self.words(from: rawInput).map { GlossaryEntry(term: $0, source: .manual) }
        case .csv:
            incomingRecords = DictionaryCSV.parseRecords(from: rawInput)
        }
        guard !incomingRecords.isEmpty else { throw DictionaryImportError.empty }
        let existing = loadRecords()
        let existingKeys = Set(existing.map { Self.lookupKey(for: $0.term) })
        let uniqueIncoming = incomingRecords.filter { !existingKeys.contains(Self.lookupKey(for: $0.term)) }
        let merged = existing + uniqueIncoming
        guard Self.encodedUTF8ByteCount(of: merged) <= Self.maximumStoredUTF8ByteCount else {
            throw DictionaryImportError.dictionaryWouldExceedLimit
        }
        if !uniqueIncoming.isEmpty {
            _ = syncedStore.updateRecords { current in
                let currentKeys = Set(current.map { Self.lookupKey(for: $0.term) })
                let additions = uniqueIncoming.filter { !currentKeys.contains(Self.lookupKey(for: $0.term)) }
                return current + additions
            }
            _ = statsStore.ensureAdded(uniqueIncoming.map(\.term))
        }
        return DictionaryImportResult(
            addedCount: uniqueIncoming.count,
            skippedCount: incomingRecords.count - uniqueIncoming.count
        )
    }

    public func exportCSV() -> String {
        DictionaryCSV.exportCSV(records: loadRecords())
    }

    public func exportCSVData() -> Data {
        DictionaryCSV.exportCSVData(records: loadRecords())
    }

    public static func importText(from data: Data) throws -> String {
        guard data.count <= maximumImportFileByteCount else {
            throw DictionaryImportError.fileTooLarge(byteCount: data.count)
        }
        let text: String
        if let utf8 = String(data: data, encoding: .utf8) {
            text = utf8
        } else if let utf16 = String(data: data, encoding: .utf16) {
            text = utf16
        } else {
            throw DictionaryImportError.unreadable
        }
        return text.replacingOccurrences(of: "\u{FEFF}", with: "")
    }

    static func encodedUTF8ByteCount(of records: [GlossaryEntry]) -> Int {
        let terms = records.map(\.term)
        let sources = Dictionary(uniqueKeysWithValues: records.map { ($0.term, $0.source.rawValue) })
        let termsSize =
            (try? PropertyListSerialization.data(fromPropertyList: terms, format: .binary, options: 0).count)
            ?? 0
        let sourcesSize =
            (try? PropertyListSerialization.data(fromPropertyList: sources, format: .binary, options: 0).count)
            ?? 0
        return termsSize + sourcesSize
    }

    @discardableResult
    public func addAutomaticEntries(_ terms: [String], at now: Date = Date()) -> [GlossaryEntry] {
        guard loadIsEnabled(), !terms.isEmpty else { return loadRecords() }
        let updated = syncedStore.updateRecords { GlossaryEntry.merging($0, terms: terms, source: .automatic) }
        _ = statsStore.recordCorrectionLearning(terms, at: now)
        return updated
    }

    public func removeEntry(_ entry: String) -> [String] {
        let key = Self.lookupKey(for: entry)
        let remaining = syncedStore.updateRecords { $0.filter { Self.lookupKey(for: $0.term) != key } }.map(\.term)
        statsStore.removeStats(for: [entry])
        return remaining
    }

    public func clear() {
        saveEntries([])
        statsStore.clear()
    }

    public static func words(from rawInput: String) -> [String] {
        normalizedEntries(
            rawInput
                .split(whereSeparator: { $0 == "," || $0 == "\n" })
                .map(String.init)
        )
    }

    static func normalizedEntries(_ entries: [String]) -> [String] {
        var normalizedEntries: [String] = []
        var seenEntries = Set<String>()

        for entry in entries {
            let normalizedEntry =
                entry.precomposedStringWithCanonicalMapping
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            guard !normalizedEntry.isEmpty else { continue }

            let lookupKey = lookupKey(for: normalizedEntry)
            guard !seenEntries.contains(lookupKey) else { continue }

            seenEntries.insert(lookupKey)
            normalizedEntries.append(normalizedEntry)
        }

        return normalizedEntries
    }

    static func lookupKey(for entry: String) -> String {
        entry.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }
}
