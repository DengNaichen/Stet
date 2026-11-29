import Combine
import Foundation
import Speech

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

extension AppleSpeechTranscriberBackend {
    var displayName: String {
        switch self {
        case .speechTranscriber: "SpeechTranscriber"
        case .dictationTranscriber: "DictationTranscriber"
        }
    }

    var subtitle: String {
        switch self {
        case .speechTranscriber: "Newer general speech model (better continuous Chinese; hotwords via Cloud Rewrite)"
        case .dictationTranscriber: "Keyboard dictation model (supports on-device contextual hotwords)"
        }
    }
}

@MainActor
final class SpeechRecognitionSettingsStore: ObservableObject {
    struct PreparedSpeechTarget: Sendable, Equatable {
        let language: SpeechRecognitionLanguage
        let locale: Locale
        let backend: AppleSpeechTranscriberBackend
    }

    struct PreparedRoutingTargets: Sendable, Equatable {
        let primary: PreparedSpeechTarget
        let secondary: PreparedSpeechTarget?
        let backend: AppleSpeechTranscriberBackend
    }

    private struct AssetKey: Hashable {
        let language: SpeechRecognitionLanguage
        let backend: AppleSpeechTranscriberBackend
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

    @Published var selectedBackend: AppleSpeechTranscriberBackend {
        didSet {
            guard selectedBackend != oldValue else { return }
            if !isReloadingDefaults {
                defaults.set(selectedBackend.rawValue, forKey: Self.backendKey)
            }
            statusCheckID = UUID()
            assetStatus = .checking
            if secondaryLanguage != nil {
                secondaryStatusCheckID = UUID()
                secondaryAssetStatus = .checking
            }
        }
    }

    @Published private(set) var assetStatus: AppleSpeechAssetStatus = .checking
    @Published private(set) var secondaryAssetStatus: AppleSpeechAssetStatus?

    private static let languageKey = "dictation.speechRecognitionLanguage"
    private static let secondaryLanguageKey = "dictation.speechSecondaryLanguage"
    private static let backendKey = "dictation.speechTranscriberBackend"
    private let defaults: UserDefaults
    private var isReloadingDefaults = false
    private var statusCheckID = UUID()
    private var secondaryStatusCheckID = UUID()

    init(defaults: UserDefaults = StetMobileAppGroup.defaults) {
        self.defaults = defaults
        let primary =
            defaults.string(forKey: Self.languageKey).flatMap(SpeechRecognitionLanguage.init(rawValue:))
            ?? Self.preferredLanguage
        selectedLanguage = primary
        let secondary = Self.loadSecondary(from: defaults, primary: primary)
        secondaryLanguage = secondary
        secondaryAssetStatus = secondary == nil ? nil : .checking
        selectedBackend =
            defaults.string(forKey: Self.backendKey).flatMap(AppleSpeechTranscriberBackend.init(rawValue:))
            ?? .speechTranscriber
    }

    func reloadFromDefaults() {
        let loadedLanguage =
            defaults.string(forKey: Self.languageKey).flatMap(SpeechRecognitionLanguage.init(rawValue:))
            ?? Self.preferredLanguage
        let loadedBackend =
            defaults.string(forKey: Self.backendKey).flatMap(AppleSpeechTranscriberBackend.init(rawValue:))
            ?? .speechTranscriber
        let loadedSecondary = Self.loadSecondary(from: defaults, primary: loadedLanguage)
        isReloadingDefaults = true
        defer { isReloadingDefaults = false }
        if selectedLanguage != loadedLanguage {
            selectedLanguage = loadedLanguage
        }
        if selectedBackend != loadedBackend {
            selectedBackend = loadedBackend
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
        _ = try? await prepareTarget(for: secondary, backend: selectedBackend)
        await reconcileReservedLocales()
    }

    func resolvedLocale() async throws -> Locale {
        try await Self.resolve(selectedLanguage, backend: selectedBackend)
    }

    /// Freezes the active backend and resolves primary + optional secondary targets for a session.
    /// Primary installation is mandatory; secondary is strictly non-fatal and degrades to `nil`
    /// when unavailable, uninstalled (when `allowSecondaryDownload == false`), or over quota.
    func prepareRoutingTargets(allowsDownload: Bool, allowSecondaryDownload: Bool) async throws
        -> PreparedRoutingTargets
    {
        let backend = selectedBackend
        let primaryLanguage = selectedLanguage
        let secondaryCandidate = secondaryLanguage

        let primary = try await prepareTarget(
            for: primaryLanguage, backend: backend, allowsDownload: allowsDownload)

        var resolvedSecondary: PreparedSpeechTarget?
        if let secondaryCandidate,
            secondaryCandidate != primaryLanguage,
            secondaryCandidate.voxLinguaCode != primaryLanguage.voxLinguaCode
        {
            resolvedSecondary = try? await prepareTarget(
                for: secondaryCandidate, backend: backend, allowsDownload: allowSecondaryDownload)
            try Task.checkCancellation()
        }

        if allowSecondaryDownload {
            await reconcileReservedLocales()
        }

        return PreparedRoutingTargets(
            primary: primary,
            secondary: resolvedSecondary,
            backend: backend
        )
    }

    private func refreshPrimaryAssetStatus() async {
        let key = AssetKey(language: selectedLanguage, backend: selectedBackend)
        let checkID = UUID()
        statusCheckID = checkID

        let status = await Self.queryAssetStatus(for: key)
        guard statusCheckID == checkID, !Task.isCancelled else { return }
        assetStatus = status
    }

    private func refreshSecondaryAssetStatus() async {
        guard let secondary = secondaryLanguage else {
            secondaryAssetStatus = nil
            return
        }
        let key = AssetKey(language: secondary, backend: selectedBackend)
        let checkID = UUID()
        secondaryStatusCheckID = checkID

        let status = await Self.queryAssetStatus(for: key)
        guard secondaryStatusCheckID == checkID, !Task.isCancelled else { return }
        secondaryAssetStatus = status
    }

    private func prepareTarget(
        for language: SpeechRecognitionLanguage,
        backend: AppleSpeechTranscriberBackend,
        allowsDownload: Bool = true
    ) async throws -> PreparedSpeechTarget {
        try Task.checkCancellation()
        let key = AssetKey(language: language, backend: backend)
        let manager = AppleSpeechAssetManager.shared

        do {
            let locale = try await Self.resolve(language, backend: backend)
            let modules = AppleSpeechModule(locale: locale, backend: backend, mode: .streaming).modules
            let status = AppleSpeechAssetStatus(inventory: await AssetInventory.status(forModules: modules))
            try Task.checkCancellation()
            if !status.isInstalled {
                guard allowsDownload else {
                    publish(status, for: key)
                    throw AppleSpeechAssetError.unavailable
                }
                publish(.downloading, for: key)
                try await manager.ensureInstalled(locale: locale, backend: backend, mode: .streaming)
            }

            try Task.checkCancellation()
            publish(.installed, for: key)
            return PreparedSpeechTarget(language: language, locale: locale, backend: backend)
        } catch {
            if allowsDownload, !Task.isCancelled, !(error is CancellationError) {
                switch error {
                case AppleSpeechAssetError.unsupportedLocale: publish(.unsupportedLocale, for: key)
                case AppleSpeechAssetError.unavailable: publish(.unavailable, for: key)
                default: publish(.failed(error.localizedDescription), for: key)
                }
            }
            throw error
        }
    }

    /// Best-effort reconciliation of `AssetInventory` locale reservations against the active pair.
    /// Never throws so quota limits on a secondary locale never fail primary dictation bootstrap.
    private func reconcileReservedLocales() async {
        var desiredLocales: [Locale] = []
        if let primaryLocale = try? await Self.resolve(selectedLanguage, backend: selectedBackend) {
            desiredLocales.append(primaryLocale)
        }
        if let secondary = secondaryLanguage,
            let secondaryLocale = try? await Self.resolve(secondary, backend: selectedBackend)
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

    private func publish(_ status: AppleSpeechAssetStatus, for key: AssetKey) {
        guard selectedBackend == key.backend else { return }
        if selectedLanguage == key.language {
            statusCheckID = UUID()
            if assetStatus != status { assetStatus = status }
        }
        if secondaryLanguage == key.language {
            secondaryStatusCheckID = UUID()
            if secondaryAssetStatus != status { secondaryAssetStatus = status }
        }
    }

    private static func queryAssetStatus(for key: AssetKey) async -> AppleSpeechAssetStatus {
        await AppleSpeechAssetManager.shared.status(
            for: key.language.localeIdentifier, backend: key.backend, mode: .streaming)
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
        _ language: SpeechRecognitionLanguage, backend: AppleSpeechTranscriberBackend
    ) async throws -> Locale {
        try await AppleSpeechLocaleResolver.resolve(language.localeIdentifier, backend: backend)
    }
}
