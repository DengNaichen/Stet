import Foundation
import StetAI
import StetCore

enum DictationPipelineStep: String, Sendable, Equatable, Hashable {
    case transcription
    case rewrite

    nonisolated var displayName: String {
        switch self {
        case .transcription:
            return "transcription"
        case .rewrite:
            return "rewrite"
        }
    }
}

struct ProviderConfigurationRequirement: Sendable, Equatable, Hashable {
    nonisolated let step: DictationPipelineStep
    nonisolated let provider: DictationProvider
}

struct DictationSettingsSnapshot: Sendable {
    let transcriptionProvider: DictationProvider
    let rewriteProvider: DictationProvider
    let isRewriteEnabled: Bool
    let selectedModelID: String?
    let resolvedModelID: String?
    //    let dictationLanguageMode: DictationLanguageMode
    let shouldPauseMediaDuringDictation: Bool
    let rewriteProviderConfiguration: RewriteProviderConfiguration?
    let personalDictionary: [String]
    let personalDictionaryRecords: [GlossaryEntry]
    var personalDictionaryTermStats: [String: DictionaryTermStats] = [:]
    let interactionSoundsEnabled: Bool
    let dictationCompletionNotificationsEnabled: Bool
    let interactionSoundPreset: InteractionSoundPreset
    let transcriptionPrimaryLanguage: String
    let transcriptionSecondaryLanguage: String?
    let transcriptionEngine: StoredTranscriptionEngine

    nonisolated var provider: DictationProvider {
        transcriptionProvider
    }

    nonisolated func requiredProviderRequirements() -> [ProviderConfigurationRequirement] {
        guard isRewriteEnabled, rewriteProvider.requiresAPIKey else {
            return []
        }

        return [ProviderConfigurationRequirement(step: .rewrite, provider: rewriteProvider)]
    }
}

struct DictationSettingsStore: Sendable {
    private let defaultsStore: UserDefaultsStore
    let dictionaryModel: DictionaryModel
    let rewriteSettings: RewriteSettingsStore

    nonisolated static func defaultSecretStore() -> any DictationSecretStore {
        if MacTestEnvironment.isRunningUnitTests { return InMemoryDictationSecretStore() }
        return SharedKeychainSecretStore.macOS()
    }

    nonisolated init(rewriteModelCatalog: RewriteModelCatalogSource = RewriteModelCatalogSource(.bundled)) {
        self.init(
            defaults: .standard,
            secretStore: Self.defaultSecretStore(),
            dictionaryModel: nil,
            rewriteModelCatalog: rewriteModelCatalog
        )
    }

    nonisolated init(
        defaults: UserDefaults,
        secretStore: any DictationSecretStore,
        dictionaryModel: DictionaryModel? = nil,
        rewriteModelCatalog: RewriteModelCatalogSource = RewriteModelCatalogSource(.bundled)
    ) {
        self.defaultsStore = UserDefaultsStore(defaults)
        self.dictionaryModel = dictionaryModel ?? DictionaryModel(defaults: defaults)
        var providers = Set(DictationProvider.allCases)
        if #unavailable(macOS 26.0) { providers.remove(.appleIntelligence) }
        self.rewriteSettings = RewriteSettingsStore(
            defaults: defaults, keys: .macOS, secretStore: secretStore, supportedProviders: providers,
            catalogSource: rewriteModelCatalog)
        LegacyDictionaryMigration.migrateIfNeeded(
            defaults: defaults,
            dictionaryModel: self.dictionaryModel
        )
    }

    nonisolated func loadSnapshot() -> DictationSettingsSnapshot {
        let transcriptionProvider = loadTranscriptionProvider()
        let rewrite = rewriteSettings.snapshot()
        let shouldPauseMediaDuringDictation =
            defaultsStore.object(forKey: MacPreferences.pauseMediaDuringDictation) as? Bool ?? false
        let personalDictionaryEnabled = loadPersonalDictionaryEnabled()
        let personalDictionaryTermStats = personalDictionaryEnabled ? dictionaryModel.loadTermStats() : [:]
        let personalDictionaryRecords =
            personalDictionaryEnabled
            ? DictionaryTermRanker.rankedActiveRecords(
                from: dictionaryModel.loadRecords(),
                stats: personalDictionaryTermStats
            )
            : []
        let personalDictionary = Array(
            personalDictionaryRecords.prefix(DictionaryTermRanker.maximumRewriteTermCount)
        ).map(\.term)
        let interactionSoundsEnabled =
            defaultsStore.object(forKey: MacPreferences.interactionSoundsEnabled) as? Bool ?? true
        let dictationCompletionNotificationsEnabled =
            defaultsStore.object(forKey: MacPreferences.dictationCompletionNotificationsEnabled) as? Bool
            ?? true
        let interactionSoundPreset = loadInteractionSoundPreset()

        let transcriptionPrimaryLanguage =
            defaultsStore.string(forKey: MacPreferences.transcriptionPrimaryLanguage) ?? "en"
        let transcriptionSecondaryLanguage = defaultsStore.string(forKey: MacPreferences.transcriptionSecondaryLanguage)
        let transcriptionEngine = loadTranscriptionEngine()

        return DictationSettingsSnapshot(
            transcriptionProvider: transcriptionProvider,
            rewriteProvider: rewrite.selection.provider,
            isRewriteEnabled: rewrite.isEnabled,
            selectedModelID: rewrite.selection.preferredModelID,
            resolvedModelID: rewrite.selection.resolvedModelID,
            shouldPauseMediaDuringDictation: shouldPauseMediaDuringDictation,
            rewriteProviderConfiguration: rewrite.configuration,
            personalDictionary: personalDictionary,
            personalDictionaryRecords: personalDictionaryRecords,
            personalDictionaryTermStats: personalDictionaryTermStats,
            interactionSoundsEnabled: interactionSoundsEnabled,
            dictationCompletionNotificationsEnabled: dictationCompletionNotificationsEnabled,
            interactionSoundPreset: interactionSoundPreset,
            transcriptionPrimaryLanguage: transcriptionPrimaryLanguage,
            transcriptionSecondaryLanguage: transcriptionSecondaryLanguage,
            transcriptionEngine: transcriptionEngine
        )
    }

    nonisolated func loadPersonalDictionary() -> [String] {
        dictionaryModel.loadEntries()
    }

    nonisolated func loadPersonalDictionaryEnabled() -> Bool {
        dictionaryModel.loadIsEnabled()
    }

    nonisolated func savePersonalDictionary(_ words: [String]) {
        dictionaryModel.saveEntries(words)
    }

    nonisolated func savePersonalDictionaryEnabled(_ enabled: Bool) {
        dictionaryModel.saveIsEnabled(enabled)
    }

    nonisolated func loadInteractionSoundPreset() -> InteractionSoundPreset {
        .soft
    }

    nonisolated func loadTranscriptionProvider() -> DictationProvider {
        let rawValue = defaultsStore.string(forKey: MacPreferences.transcriptionProvider) ?? ""
        return DictationProvider(rawValue: rawValue) ?? .openAI
    }

    nonisolated func loadHotkeyDistinguishModifierSides() -> Bool {
        defaultsStore.object(forKey: MacPreferences.hotkeyDistinguishModifierSides) as? Bool ?? false
    }

    nonisolated func saveHotkeyDistinguishModifierSides(_ enabled: Bool) {
        defaultsStore.set(enabled, forKey: MacPreferences.hotkeyDistinguishModifierSides)
    }

    nonisolated static func words(from rawInput: String) -> [String] {
        DictionaryModel.words(from: rawInput)
    }

    nonisolated func loadTranscriptionPrimaryLanguage() -> String {
        defaultsStore.string(forKey: MacPreferences.transcriptionPrimaryLanguage) ?? "en"
    }

    nonisolated func saveTranscriptionPrimaryLanguage(_ code: String) {
        defaultsStore.set(code, forKey: MacPreferences.transcriptionPrimaryLanguage)
    }

    nonisolated func loadTranscriptionSecondaryLanguage() -> String? {
        defaultsStore.string(forKey: MacPreferences.transcriptionSecondaryLanguage)
    }

    nonisolated func saveTranscriptionSecondaryLanguage(_ code: String?) {
        if let code {
            defaultsStore.set(code, forKey: MacPreferences.transcriptionSecondaryLanguage)
        } else {
            defaultsStore.removeObject(forKey: MacPreferences.transcriptionSecondaryLanguage)
        }
    }

    nonisolated func loadTranscriptionEngine() -> StoredTranscriptionEngine {
        guard let raw = defaultsStore.string(forKey: MacPreferences.transcriptionEngine) else {
            return .default
        }
        if let engine = StoredTranscriptionEngine(rawValue: raw) {
            return engine
        }
        saveTranscriptionEngine(.default)
        return .default
    }

    nonisolated func saveTranscriptionEngine(_ engine: StoredTranscriptionEngine) {
        defaultsStore.set(engine.rawValue, forKey: MacPreferences.transcriptionEngine)
    }
}
