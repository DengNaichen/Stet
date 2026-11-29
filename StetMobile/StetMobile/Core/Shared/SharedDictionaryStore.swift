import Foundation
import StetCore

protocol DictionaryTermsProviding: Sendable {
    nonisolated func loadEntries() -> [String]
    nonisolated func loadIsEnabled() -> Bool
}

extension DictionaryModel: DictionaryTermsProviding {}

/// Lightweight read-only dictionary view backed by shared App Group defaults.
/// Used by the keyboard extension to avoid initializing iCloud KVS observers inside the extension process.
struct AppGroupDictionaryReader: DictionaryTermsProviding, @unchecked Sendable {
    private let defaults: UserDefaults
    private let entriesKey: String
    private let enabledKey: String

    init(
        defaults: UserDefaults = StetMobileAppGroup.defaults,
        entriesKey: String = "dictionary.entries",
        enabledKey: String = "dictionary.enabled"
    ) {
        self.defaults = defaults
        self.entriesKey = entriesKey
        self.enabledKey = enabledKey
    }

    nonisolated func loadEntries() -> [String] {
        defaults.stringArray(forKey: entriesKey) ?? []
    }

    nonisolated func loadIsEnabled() -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }
}
