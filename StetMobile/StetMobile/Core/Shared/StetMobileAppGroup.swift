import Foundation
import StetAI
import StetCore

nonisolated enum StetMobileAppGroup {
    static let identifier = "group.NaichengDeng.StetMobile"

    private static let migrationMarkerKey = "stetmobile.appGroupDefaultsMigrated.v1"
    private static let legacyKeysToMigrate: [String] =
        [
            "dictation.engine",
            "dictation.speechRecognitionLanguage",
            "dictation.speechSecondaryLanguage",
            "dictionary.entries",
            "dictionary.entries.provenance.v1",
            "dictionary.enabled",
        ] + RewriteSettingsKeys.iOS.preferenceKeys + [RewriteSettingsKeys.legacyIOSModel]
    private static let legacyPrefixesToMigrate = RewriteSettingsKeys.iOS.preferencePrefixes

    static var defaults: UserDefaults {
        UserDefaults(suiteName: identifier) ?? .standard
    }

    @MainActor
    static func makeRewriteSettings(catalogStore: RewriteModelCatalogStore? = nil) -> RewriteSettingsStore {
        RewriteSettingsStore(
            defaults: defaults, keys: .iOS, secretStore: SharedKeychainSecretStore.iOS(),
            supportedProviders: Set(DictationProvider.allCases).subtracting([.appleIntelligence]),
            catalogSource: (catalogStore ?? .shared).source)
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
