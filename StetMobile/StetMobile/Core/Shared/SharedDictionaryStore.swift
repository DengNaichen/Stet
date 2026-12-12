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

    nonisolated static func appGroupReader() -> DictionaryModel {
        DictionaryModel(defaults: StetMobileAppGroup.defaults, observeCloudChanges: false)
    }
}
