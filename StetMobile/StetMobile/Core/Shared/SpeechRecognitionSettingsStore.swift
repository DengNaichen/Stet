import Combine
import Foundation
import Speech
import StetCore

nonisolated enum MobileDictationEngine: String, CaseIterable, Identifiable, Sendable {
    case appleSpeech
    case qwenRealtime

    var id: Self { self }

    var displayName: String {
        switch self {
        case .appleSpeech: "Apple Speech"
        case .qwenRealtime: "Qwen3 ASR"
        }
    }
}

nonisolated struct QwenASRCredentialStore: Sendable {
    static let account = DictationCredentialAccount.apiKey(for: .qwen)

    private let secretStore: any DictationSecretStore

    init(secretStore: any DictationSecretStore = SharedKeychainSecretStore.iOS()) {
        self.secretStore = secretStore
    }

    func loadAPIKey() throws -> String? {
        let raw = try secretStore.loadString(forAccount: Self.account)
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    func saveAPIKey(_ value: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            try secretStore.deleteString(forAccount: Self.account)
        } else {
            try secretStore.saveString(trimmed, forAccount: Self.account)
        }
    }
}

nonisolated enum SpeechRecognitionLanguage: String, CaseIterable, Identifiable, Sendable {
    case chineseSimplified = "zh-CN"
    case englishUS = "en-US"
    case chineseTraditional = "zh-TW"
    case japanese = "ja-JP"
    case korean = "ko-KR"

    var id: String { rawValue }
    var localeIdentifier: String { rawValue }

    var displayName: String {
        switch self {
        case .chineseSimplified: "中文（简体）"
        case .englishUS: "English (US)"
        case .chineseTraditional: "中文（繁體）"
        case .japanese: "日本語"
        case .korean: "한국어"
        }
    }

    var shortLabel: String {
        switch self {
        case .chineseSimplified: "简体中文"
        case .englishUS: "English"
        case .chineseTraditional: "繁體中文"
        case .japanese, .korean: displayName
        }
    }

    var supportsAutoDetectEnglish: Bool {
        self == .chineseSimplified || self == .chineseTraditional
    }
}

@MainActor
final class SpeechRecognitionSettingsStore: ObservableObject {
    struct PreparedSpeechTarget: Sendable, Equatable {
        let language: SpeechRecognitionLanguage
        let locale: Locale
    }

    struct PreparedRoutingTargets: Sendable, Equatable {
        let primary: PreparedSpeechTarget
        let secondary: PreparedSpeechTarget?
    }

    @Published var selectedEngine: MobileDictationEngine {
        didSet {
            guard selectedEngine != oldValue else { return }
            if !isReloadingDefaults {
                defaults.set(selectedEngine.rawValue, forKey: Self.engineKey)
            }
        }
    }

    @Published var selectedLanguage: SpeechRecognitionLanguage {
        didSet {
            guard selectedLanguage != oldValue else { return }
            if !isReloadingDefaults {
                defaults.set(selectedLanguage.rawValue, forKey: Self.languageKey)
            }
            if let secondary = secondaryLanguage,
                secondary == selectedLanguage || secondary.voxLinguaCode == selectedLanguage.voxLinguaCode
            {
                secondaryLanguage = nil
            }
            statusCheckID = UUID()
            assetStatus = .checking
        }
    }

    @Published var secondaryLanguage: SpeechRecognitionLanguage? {
        didSet {
            let normalized: SpeechRecognitionLanguage? =
                if let candidate = secondaryLanguage,
                    candidate != selectedLanguage,
                    candidate.voxLinguaCode != selectedLanguage.voxLinguaCode
                {
                    candidate
                } else {
                    nil
                }
            if secondaryLanguage != normalized {
                secondaryLanguage = normalized
                return
            }
            guard secondaryLanguage != oldValue else { return }
            if let secondaryLanguage {
                if !isReloadingDefaults {
                    defaults.set(secondaryLanguage.rawValue, forKey: Self.secondaryLanguageKey)
                }
                secondaryStatusCheckID = UUID()
                secondaryAssetStatus = .checking
            } else {
                if !isReloadingDefaults {
                    defaults.removeObject(forKey: Self.secondaryLanguageKey)
                }
                secondaryStatusCheckID = UUID()
                secondaryAssetStatus = nil
            }
        }
    }

    @Published private(set) var assetStatus: AppleSpeechAssetStatus = .checking
    @Published private(set) var secondaryAssetStatus: AppleSpeechAssetStatus?

    private static let engineKey = "dictation.engine"
    private static let languageKey = "dictation.speechRecognitionLanguage"
    private static let secondaryLanguageKey = "dictation.speechSecondaryLanguage"
    private let defaults: UserDefaults
    private var isReloadingDefaults = false
    private var statusCheckID = UUID()
    private var secondaryStatusCheckID = UUID()

    init(defaults: UserDefaults = StetMobileAppGroup.defaults) {
        self.defaults = defaults
        let engine =
            defaults.string(forKey: Self.engineKey).flatMap(MobileDictationEngine.init(rawValue:))
            ?? .appleSpeech
        selectedEngine = engine
        let primary =
            defaults.string(forKey: Self.languageKey).flatMap(SpeechRecognitionLanguage.init(rawValue:))
            ?? Self.preferredLanguage
        selectedLanguage = primary
        let secondary = Self.loadSecondary(from: defaults, primary: primary)
        secondaryLanguage = secondary
        secondaryAssetStatus = secondary == nil ? nil : .checking
    }

    func reloadFromDefaults() {
        let loadedEngine =
            defaults.string(forKey: Self.engineKey).flatMap(MobileDictationEngine.init(rawValue:))
            ?? .appleSpeech
        let loadedLanguage =
            defaults.string(forKey: Self.languageKey).flatMap(SpeechRecognitionLanguage.init(rawValue:))
            ?? Self.preferredLanguage
        let loadedSecondary = Self.loadSecondary(from: defaults, primary: loadedLanguage)
        isReloadingDefaults = true
        defer { isReloadingDefaults = false }
        if selectedEngine != loadedEngine {
            selectedEngine = loadedEngine
        }
        if selectedLanguage != loadedLanguage {
            selectedLanguage = loadedLanguage
        }
        if secondaryLanguage != loadedSecondary {
            secondaryLanguage = loadedSecondary
        }
    }

    func refreshAssetStatus() async {
        await refreshPrimaryAssetStatus()
        await refreshSecondaryAssetStatus()
    }

    func downloadAssetIfNeeded() async throws {
        _ = try await prepareRoutingTargets(allowsDownload: true, allowSecondaryDownload: true)
    }

    func downloadSecondaryAssetIfNeeded() async {
        guard let secondary = secondaryLanguage else { return }
        _ = try? await prepareTarget(for: secondary)
        await reconcileReservedLocales()
    }

    /// Resolves the primary and optional secondary SpeechTranscriber locales for a session.
    /// Primary installation is mandatory; secondary is strictly non-fatal and degrades to `nil`
    /// when unavailable, uninstalled (when `allowSecondaryDownload == false`), or over quota.
    func prepareRoutingTargets(
        allowsDownload: Bool, allowSecondaryDownload: Bool, reservePrimaryIfNeeded: Bool = false
    ) async throws -> PreparedRoutingTargets {
        let primaryLanguage = selectedLanguage
        let secondaryCandidate = secondaryLanguage

        let primary = try await prepareTarget(
            for: primaryLanguage, allowsDownload: allowsDownload, reserveIfNeeded: reservePrimaryIfNeeded)

        var resolvedSecondary: PreparedSpeechTarget?
        if let secondaryCandidate,
            secondaryCandidate != primaryLanguage,
            secondaryCandidate.voxLinguaCode != primaryLanguage.voxLinguaCode
        {
            resolvedSecondary = try? await prepareTarget(
                for: secondaryCandidate, allowsDownload: allowSecondaryDownload)
            try Task.checkCancellation()
        }

        if allowSecondaryDownload {
            await reconcileReservedLocales()
        }

        return PreparedRoutingTargets(
            primary: primary,
            secondary: resolvedSecondary
        )
    }

    private func refreshPrimaryAssetStatus() async {
        let language = selectedLanguage
        let checkID = UUID()
        statusCheckID = checkID

        let status = await Self.queryAssetStatus(for: language)
        guard statusCheckID == checkID, !Task.isCancelled else { return }
        assetStatus = status
    }

    private func refreshSecondaryAssetStatus() async {
        guard let secondary = secondaryLanguage else {
            secondaryAssetStatus = nil
            return
        }
        let checkID = UUID()
        secondaryStatusCheckID = checkID

        let status = await Self.queryAssetStatus(for: secondary)
        guard secondaryStatusCheckID == checkID, !Task.isCancelled else { return }
        secondaryAssetStatus = status
    }

    private func prepareTarget(
        for language: SpeechRecognitionLanguage,
        allowsDownload: Bool = true,
        reserveIfNeeded: Bool = false
    ) async throws -> PreparedSpeechTarget {
        try Task.checkCancellation()
        let manager = AppleSpeechAssetManager.shared

        do {
            let locale = try await Self.resolve(language)
            let modules = [AppleSpeechModule.speech(locale: locale, mode: .streaming)]
            var inventoryStatus = await AssetInventory.status(forModules: modules)
            try Task.checkCancellation()
            if reserveIfNeeded, inventoryStatus == .supported {
                let didReserve = try await AssetInventory.reserve(locale: locale)
                inventoryStatus = await AssetInventory.status(forModules: modules)
                try Task.checkCancellation()
                KeyboardDiagnosticLog.record("asset_reserve locale=\(locale.identifier) ok=\(didReserve)")
            }

            let status = AppleSpeechAssetStatus(inventory: inventoryStatus)
            if !status.isInstalled {
                guard allowsDownload else {
                    publish(status, for: language)
                    throw AppleSpeechAssetError.unavailable
                }
                publish(.downloading, for: language)
                try await manager.ensureInstalled(locale: locale, backend: .speechTranscriber, mode: .streaming)
            }

            try Task.checkCancellation()
            publish(.installed, for: language)
            return PreparedSpeechTarget(language: language, locale: locale)
        } catch {
            if allowsDownload, !Task.isCancelled, !(error is CancellationError) {
                switch error {
                case AppleSpeechAssetError.unsupportedLocale: publish(.unsupportedLocale, for: language)
                case AppleSpeechAssetError.unavailable: publish(.unavailable, for: language)
                default: publish(.failed(error.localizedDescription), for: language)
                }
            }
            throw error
        }
    }

    /// Best-effort reconciliation of `AssetInventory` locale reservations against the active pair.
    /// Never throws so quota limits on a secondary locale never fail primary dictation bootstrap.
    private func reconcileReservedLocales() async {
        var desiredLocales: [Locale] = []
        if let primaryLocale = try? await Self.resolve(selectedLanguage) {
            desiredLocales.append(primaryLocale)
        }
        if let secondary = secondaryLanguage,
            let secondaryLocale = try? await Self.resolve(secondary)
        {
            desiredLocales.append(secondaryLocale)
        }
        guard !desiredLocales.isEmpty else { return }

        let desiredIDs = Set(desiredLocales.map(\.identifier))
        let existingReserved = await AssetInventory.reservedLocales
        for reserved in existingReserved where !desiredIDs.contains(reserved.identifier) {
            _ = await AssetInventory.release(reservedLocale: reserved)
        }

        let remainingReserved = await AssetInventory.reservedLocales
        let reservedIDs = Set(remainingReserved.map(\.identifier))
        let maxAllowed = AssetInventory.maximumReservedLocales
        var currentCount = remainingReserved.count

        for locale in desiredLocales where !reservedIDs.contains(locale.identifier) {
            guard currentCount < maxAllowed else { break }
            if (try? await AssetInventory.reserve(locale: locale)) == true {
                currentCount += 1
            }
        }
    }

    private func publish(_ status: AppleSpeechAssetStatus, for language: SpeechRecognitionLanguage) {
        if selectedLanguage == language {
            statusCheckID = UUID()
            if assetStatus != status { assetStatus = status }
        }
        if secondaryLanguage == language {
            secondaryStatusCheckID = UUID()
            if secondaryAssetStatus != status { secondaryAssetStatus = status }
        }
    }

    private static func queryAssetStatus(for language: SpeechRecognitionLanguage) async -> AppleSpeechAssetStatus {
        await AppleSpeechAssetManager.shared.status(
            for: language.localeIdentifier, backend: .speechTranscriber, mode: .streaming)
    }

    private static func loadSecondary(
        from defaults: UserDefaults, primary: SpeechRecognitionLanguage
    ) -> SpeechRecognitionLanguage? {
        guard let rawValue = defaults.string(forKey: secondaryLanguageKey),
            let language = SpeechRecognitionLanguage(rawValue: rawValue),
            language.voxLinguaCode != primary.voxLinguaCode
        else { return nil }
        return language
    }

    private static var preferredLanguage: SpeechRecognitionLanguage {
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
        if preferred == "zh-hant" || preferred.hasPrefix("zh-hant-") { return .chineseTraditional }
        if preferred == "zh" || preferred.hasPrefix("zh-") { return .chineseSimplified }
        return .englishUS
    }

    private static func resolve(
        _ language: SpeechRecognitionLanguage
    ) async throws -> Locale {
        try await AppleSpeechLocaleResolver.resolve(language.localeIdentifier, backend: .speechTranscriber)
    }
}
