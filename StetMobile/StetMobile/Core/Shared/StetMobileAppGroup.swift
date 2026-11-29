import Foundation

nonisolated enum StetMobileAppGroup {
    static let identifier = "group.NaichengDeng.StetMobile"

    private static let migrationMarkerKey = "stetmobile.appGroupDefaultsMigrated.v1"
    private static let legacyKeysToMigrate: [String] = [
        "dictation.speechRecognitionLanguage",
        "dictation.speechSecondaryLanguage",
        "dictation.speechTranscriberBackend",
        "rewrite.enabled",
        "rewrite.provider",
        "rewrite.model",
        "rewrite.customBaseURL",
        "rewrite.customModelID",
        "rewrite.customDiscoveredModels",
        "dictionary.entries",
        "dictionary.entries.provenance.v1",
        "dictionary.enabled",
    ]
    private static let legacyPrefixesToMigrate: [String] = [
        "rewrite.model.",
        "rewrite.thinkingLevel.",
    ]

    static var defaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }

    static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier)
    }

    /// Copies existing iOS settings from `UserDefaults.standard` into the shared App Group suite once
    /// so the keyboard extension reads the user's configured language, rewrite, and dictionary preferences.
    static func migrateLegacyStandardDefaultsIfNeeded(
        from legacy: UserDefaults = .standard,
        to shared: UserDefaults = defaults
    ) {
        guard legacy !== shared else { return }
        guard !shared.bool(forKey: migrationMarkerKey) else { return }

        for key in legacyKeysToMigrate {
            guard shared.object(forKey: key) == nil, let value = legacy.object(forKey: key) else {
                continue
            }
            shared.set(value, forKey: key)
        }
        for (key, value) in legacy.dictionaryRepresentation() {
            guard legacyPrefixesToMigrate.contains(where: { key.hasPrefix($0) }),
                shared.object(forKey: key) == nil
            else { continue }
            shared.set(value, forKey: key)
        }
        shared.set(true, forKey: migrationMarkerKey)
    }
}
