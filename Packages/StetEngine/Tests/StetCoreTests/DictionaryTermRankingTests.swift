import Foundation
import Testing
@testable import StetCore

@Suite("Dictionary term ranking and eviction")
struct DictionaryTermRankingTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func days(_ count: Double) -> Date {
        baseDate.addingTimeInterval(count * 86_400)
    }

    private func makeIsolatedModel() -> (DictionaryModel, UserDefaults) {
        let suiteName = "DictionaryTermRankingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let model = DictionaryModel(
            defaults: defaults,
            entriesKey: "dictionary.entries.\(UUID().uuidString)",
            enabledKey: "dictionary.enabled.\(UUID().uuidString)"
        )
        return (model, defaults)
    }

    @Test func automaticTermsBecomeDormantAtThirtyDaysWhileManualTermsNeverDo() {
        let records = [
            GlossaryEntry(term: "Stet", source: .manual),
            GlossaryEntry(term: "OldAuto", source: .automatic),
            GlossaryEntry(term: "RecentAuto", source: .automatic),
        ]
        let stats: [String: DictionaryTermStats] = [
            "stet": DictionaryTermStats(addedAt: baseDate),
            "oldauto": DictionaryTermStats(addedAt: baseDate, lastSeenAt: baseDate, hitCount: 1, correctionCount: 1),
            "recentauto": DictionaryTermStats(addedAt: baseDate, lastSeenAt: days(10), hitCount: 1, correctionCount: 1),
        ]

        // Day 29: OldAuto is still active.
        #expect(DictionaryTermRanker.dormantAutomaticRecords(from: records, stats: stats, now: days(29)).isEmpty)

        // Day 30: OldAuto is dormant; Stet (manual) and RecentAuto (20 days since seen) remain active.
        let dormantAt30 = DictionaryTermRanker.dormantAutomaticRecords(from: records, stats: stats, now: days(30))
        #expect(dormantAt30.map(\.term) == ["OldAuto"])

        let activeAt30 = DictionaryTermRanker.rankedActiveRecords(from: records, stats: stats, now: days(30))
        #expect(activeAt30.map(\.term).contains("Stet"))
        #expect(activeAt30.map(\.term).contains("RecentAuto"))
        #expect(!activeAt30.map(\.term).contains("OldAuto"))

        // Even at day 120, manual term never becomes dormant.
        let dormantAt120 = DictionaryTermRanker.dormantAutomaticRecords(from: records, stats: stats, now: days(120))
        #expect(dormantAt120.map(\.term) == ["OldAuto", "RecentAuto"])
        let activeAt120 = DictionaryTermRanker.rankedActiveRecords(from: records, stats: stats, now: days(120))
        #expect(activeAt120.map(\.term) == ["Stet"])
    }

    @Test func rankingPrioritizesCorrectionCountRecentActivityAndNewTermBoost() {
        let now = days(40)
        let records = [
            GlossaryEntry(term: "StaleManual", source: .manual),
            GlossaryEntry(term: "RepeatedFixAuto", source: .automatic),
            GlossaryEntry(term: "FreshManual", source: .manual),
            GlossaryEntry(term: "ActiveManual", source: .manual),
        ]
        let stats: [String: DictionaryTermStats] = [
            // Base 10, older than 7 days, no hits -> 10
            "stalemanual": DictionaryTermStats(addedAt: baseDate),
            // Base 2, 3 corrections (+12), seen yesterday with 2 hits -> > 18
            "repeatedfixauto": DictionaryTermStats(
                addedAt: days(20),
                lastSeenAt: days(39),
                hitCount: 2,
                correctionCount: 3
            ),
            // Base 10 + new boost 6 -> 16
            "freshmanual": DictionaryTermStats(addedAt: days(38)),
            // Base 10 + recent frequent hits (log2(1+15)*3*1 = 12) -> 22
            "activemanual": DictionaryTermStats(
                addedAt: baseDate,
                lastSeenAt: now,
                hitCount: 15,
                correctionCount: 0
            ),
        ]

        let ranked = DictionaryTermRanker.rankedActiveRecords(from: records, stats: stats, now: now).map(\.term)
        #expect(ranked == ["ActiveManual", "RepeatedFixAuto", "FreshManual", "StaleManual"])
    }

    @Test func rewritePreferredSpellingsCapsAtFiftyActiveTerms() {
        let now = days(5)
        var records: [GlossaryEntry] = []
        var stats: [String: DictionaryTermStats] = [:]
        for index in 1...65 {
            let term = "Term\(index)"
            records.append(GlossaryEntry(term: term, source: .manual))
            stats[DictionaryTermStatsStore.lookupKey(for: term)] = DictionaryTermStats(
                addedAt: baseDate,
                lastSeenAt: now,
                hitCount: index
            )
        }

        let spellings = DictionaryTermRanker.rewritePreferredSpellings(from: records, stats: stats, now: now)
        #expect(spellings.count == 50)
        #expect(spellings.first == "Term65")
        #expect(spellings.last == "Term16")
    }

    @Test func transcriptHitsUseWordBoundariesAndReactivateDormantAutomaticTerms() {
        let (model, _) = makeIsolatedModel()
        defer { model.clear() }

        _ = model.addAutomaticEntries(["AI", "Herdr", "陈雨涵"], at: baseDate)

        // Day 35: all three automatic terms are dormant.
        #expect(model.loadDormantAutomaticRecords(at: days(35)).map(\.term) == ["AI", "Herdr", "陈雨涵"])
        #expect(model.loadRewritePreferredSpellings(at: days(35)).isEmpty)

        // "said" must not match "AI", while "herdr" and "陈雨涵" must match and reactivate.
        let matched = model.recordTranscriptHits(in: "He said let's open herdr and ask 陈雨涵", at: days(35))
        #expect(Set(matched) == Set(["herdr", "陈雨涵"]))

        #expect(model.loadDormantAutomaticRecords(at: days(35)).map(\.term) == ["AI"])
        #expect(Set(model.loadRewritePreferredSpellings(at: days(35))) == Set(["Herdr", "陈雨涵"]))
    }

    @Test func promoteToManualAndCleanUpDormantEntriesWorkEndToEnd() {
        let (model, _) = makeIsolatedModel()
        defer { model.clear() }

        _ = model.addEntries(from: "Stet")
        _ = model.addAutomaticEntries(["KeepMe", "DropMe"], at: baseDate)

        // Advance to day 31 so both automatic entries are dormant.
        let day31 = days(31)
        #expect(Set(model.loadDormantAutomaticRecords(at: day31).map(\.term)) == Set(["KeepMe", "DropMe"]))

        _ = model.promoteToManual("KeepMe", at: day31)
        #expect(model.loadDormantAutomaticRecords(at: day31).map(\.term) == ["DropMe"])

        let removedCount = model.removeDormantAutomaticEntries(at: day31)
        #expect(removedCount == 1)
        #expect(model.loadEntries() == ["Stet", "KeepMe"])
        #expect(model.loadDormantAutomaticRecords(at: day31).isEmpty)
    }

    @Test func nanoHotwordSelectionPreservesPreRankedOrderWhenRequested() {
        let preRanked = [
            GlossaryEntry(term: "HighPriorityAuto", source: .automatic),
            GlossaryEntry(term: "StaleManual", source: .manual),
        ]

        let defaultSelected = FunASRNanoHotwordPrompt.selectedTerms(from: preRanked)
        #expect(defaultSelected == ["StaleManual", "HighPriorityAuto"])

        let preservedSelected = FunASRNanoHotwordPrompt.selectedTerms(from: preRanked, preservingOrder: true)
        #expect(preservedSelected == ["HighPriorityAuto", "StaleManual"])
    }
}
