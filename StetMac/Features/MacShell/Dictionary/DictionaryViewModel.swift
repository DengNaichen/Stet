#if os(macOS)
    import Combine
    import Foundation
    import StetCore

    @MainActor
    final class DictionaryViewModel: ObservableObject {
        private let dictionaryModel: DictionaryModel
        private var syncObserver: NSObjectProtocol?
        private var reviewObserver: NSObjectProtocol?
        private let hotwordReviewStore: HotwordLearningReviewStore

        @Published private(set) var isEnabled = true
        @Published private(set) var records: [GlossaryEntry] = []
        @Published private(set) var hotwordReviewTerms: [String] = []
        @Published private(set) var dormantAutomaticEntries: [String] = []
        var entries: [String] { records.map(\.term) }

        func source(for term: String) -> GlossaryEntry.Source {
            records.first { $0.term == term }?.source ?? .manual
        }
        @Published var draft = ""
        @Published var importAlert: ImportAlert?

        enum ImportAlert: Equatable, Identifiable {
            case success(added: Int, skipped: Int)
            case failure(String)

            var id: String {
                switch self {
                case .success(let added, let skipped):
                    return "success-\(added)-\(skipped)"
                case .failure(let message):
                    return "failure-\(message)"
                }
            }

            var title: String { String(localized: "Import Dictionary") }

            var message: String {
                switch self {
                case .success(let added, let skipped) where skipped == 0:
                    return String(localized: "Added \(added) terms.")
                case .success(let added, let skipped):
                    return String(localized: "Added \(added), skipped \(skipped) duplicates.")
                case .failure(let message):
                    return message
                }
            }
        }

        init(
            dictionaryModel: DictionaryModel = DictionaryModel(),
            hotwordReviewStore: HotwordLearningReviewStore = HotwordLearningReviewStore()
        ) {
            self.dictionaryModel = dictionaryModel
            self.hotwordReviewStore = hotwordReviewStore
            self.syncObserver = NotificationCenter.default.addObserver(
                forName: .dictionaryDidSync,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.refreshRecords()
            }
            self.reviewObserver = NotificationCenter.default.addObserver(
                forName: .hotwordLearningReviewDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.hotwordReviewTerms = self.hotwordReviewStore.pendingTerms()
            }
        }

        var parsedDraftEntries: [String] {
            DictionaryModel.words(from: draft)
        }

        var canAddDraftEntries: Bool {
            !parsedDraftEntries.isEmpty
        }

        func load() {
            isEnabled = dictionaryModel.loadIsEnabled()
            refreshRecords()
            hotwordReviewTerms = hotwordReviewStore.pendingTerms()
        }

        func keepDormantEntry(_ term: String) {
            _ = dictionaryModel.promoteToManual(term)
            refreshRecords()
        }

        func cleanUpDormantEntries() {
            _ = dictionaryModel.removeDormantAutomaticEntries()
            refreshRecords()
        }

        private func refreshRecords() {
            records = dictionaryModel.loadRecords()
            dormantAutomaticEntries = dictionaryModel.loadDormantAutomaticRecords().map(\.term)
        }

        func excludeHotwordSuggestions(_ terms: [String]) {
            hotwordReviewStore.exclude(terms)
            hotwordReviewTerms = hotwordReviewStore.pendingTerms()
        }

        func keepHotwordSuggestions(_ terms: [String]) {
            hotwordReviewStore.keep(terms)
            hotwordReviewTerms = hotwordReviewStore.pendingTerms()
        }

        func setEnabled(_ enabled: Bool) {
            isEnabled = enabled
            dictionaryModel.saveIsEnabled(enabled)
        }

        func addDraftEntries() {
            guard canAddDraftEntries else { return }

            _ = dictionaryModel.addEntries(from: draft)
            refreshRecords()
            draft = ""
        }

        func canSaveEntries(from text: String) -> Bool {
            !DictionaryModel.words(from: text).isEmpty
        }

        func saveEntries(from text: String, replacing original: String?) {
            let additions = DictionaryModel.words(from: text)
            guard !additions.isEmpty else { return }
            var updated = dictionaryModel.loadEntries()
            if let original, let index = updated.firstIndex(of: original) {
                updated.replaceSubrange(index...index, with: additions)
            } else {
                updated.append(contentsOf: additions)
            }
            dictionaryModel.saveEntries(updated)
            _ = dictionaryModel.addEntries(from: text)
            refreshRecords()
        }

        func removeEntry(_ entry: String) {
            _ = dictionaryModel.removeEntry(entry)
            refreshRecords()
        }

        func clearEntries() {
            dictionaryModel.clear()
            records = []
            dormantAutomaticEntries = []
        }

        func exportCSVData() -> Data {
            dictionaryModel.exportCSVData()
        }

        func importEntries(from url: URL) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let data = try Data(contentsOf: url)
                let text = try DictionaryModel.importText(from: data)
                let format = DictionaryImportFormat.inferred(from: url)
                let result = try dictionaryModel.importEntries(from: text, format: format)
                refreshRecords()
                importAlert = .success(added: result.addedCount, skipped: result.skippedCount)
            } catch let error as DictionaryImportError {
                importAlert = .failure(
                    error.localizedDescription ?? String(localized: "Stet could not import that file.")
                )
            } catch {
                importAlert = .failure(error.localizedDescription)
            }
        }
    }
#endif
