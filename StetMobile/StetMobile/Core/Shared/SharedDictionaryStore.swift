import Foundation
import StetCore

protocol DictionaryTermsProviding: Sendable {
    nonisolated func loadEntries() -> [String]
    nonisolated func loadIsEnabled() -> Bool
    nonisolated func loadRankedActiveEntries() -> [String]
    nonisolated func loadRewritePreferredSpellings() -> [String]
    nonisolated func recordTranscriptHits(in text: String)
}

extension DictionaryTermsProviding {
    nonisolated func loadRankedActiveEntries() -> [String] {
        loadEntries()
    }

    nonisolated func loadRewritePreferredSpellings() -> [String] {
        Array(loadRankedActiveEntries().prefix(DictionaryTermRanker.maximumRewriteTermCount))
    }

    nonisolated func recordTranscriptHits(in _: String) {}
}

extension DictionaryModel: DictionaryTermsProviding {
    nonisolated func loadRankedActiveEntries() -> [String] {
        loadRankedActiveRecords().map(\.term)
    }

    nonisolated func loadRewritePreferredSpellings() -> [String] {
        loadRewritePreferredSpellings(at: Date(), limit: DictionaryTermRanker.maximumRewriteTermCount)
    }

    nonisolated func recordTranscriptHits(in text: String) {
        _ = recordTranscriptHits(in: text, at: Date())
    }
}

/// Lightweight read-only dictionary view backed by shared App Group defaults.
/// Used by the keyboard extension to avoid initializing iCloud KVS observers inside the extension process.
struct AppGroupDictionaryReader: DictionaryTermsProviding, @unchecked Sendable {
    private let defaults: UserDefaults
    private let entriesKey: String
    private let provenanceKey: String
    private let enabledKey: String
    private let statsStore: DictionaryTermStatsStore

    init(
        defaults: UserDefaults = StetMobileAppGroup.defaults,
        entriesKey: String = "dictionary.entries",
        enabledKey: String = "dictionary.enabled"
    ) {
        self.defaults = defaults
        self.entriesKey = entriesKey
        self.provenanceKey = entriesKey + ".provenance.v1"
        self.enabledKey = enabledKey
        self.statsStore = DictionaryTermStatsStore(
            defaults: defaults,
            key: DictionaryTermStatsStore.defaultKey(forEntriesKey: entriesKey)
        )
    }

    nonisolated func loadEntries() -> [String] {
        defaults.stringArray(forKey: entriesKey) ?? []
    }

    nonisolated func loadIsEnabled() -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    nonisolated func loadRankedActiveEntries() -> [String] {
        let records = loadRecords()
        let stats = statsStore.ensureAdded(records.map(\.term))
        return DictionaryTermRanker.rankedActiveRecords(from: records, stats: stats).map(\.term)
    }

    nonisolated func loadRewritePreferredSpellings() -> [String] {
        Array(loadRankedActiveEntries().prefix(DictionaryTermRanker.maximumRewriteTermCount))
    }

    nonisolated func recordTranscriptHits(in text: String) {
        guard loadIsEnabled() else { return }
        let entries = loadEntries()
        guard !entries.isEmpty else { return }
        _ = statsStore.ensureAdded(entries)
        _ = statsStore.recordTranscriptHits(in: text, knownTerms: entries)
    }

    private nonisolated func loadRecords() -> [GlossaryEntry] {
        let entries = loadEntries()
        let sources = defaults.dictionary(forKey: provenanceKey) as? [String: String] ?? [:]
        return GlossaryEntry.normalized(
            entries.map { term in
                GlossaryEntry(term: term, source: GlossaryEntry.Source(rawValue: sources[term] ?? "") ?? .manual)
            }
        )
    }
}
