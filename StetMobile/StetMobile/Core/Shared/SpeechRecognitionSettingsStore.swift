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
    struct PreparedSpeechTarget: Sendable {
        let locale: Locale
        let backend: AppleSpeechTranscriberBackend
    }

    private struct AssetKey: Hashable {
        let language: SpeechRecognitionLanguage
        let backend: AppleSpeechTranscriberBackend
    }

    @Published var selectedLanguage: SpeechRecognitionLanguage {
        didSet {
            guard selectedLanguage != oldValue else { return }
            defaults.set(selectedLanguage.rawValue, forKey: Self.languageKey)
            statusCheckID = UUID()
            assetStatus = .checking
        }
    }

    @Published var selectedBackend: AppleSpeechTranscriberBackend {
        didSet {
            guard selectedBackend != oldValue else { return }
            defaults.set(selectedBackend.rawValue, forKey: Self.backendKey)
            statusCheckID = UUID()
            assetStatus = .checking
        }
    }

    @Published private(set) var assetStatus: AppleSpeechAssetStatus = .checking

    private static let languageKey = "dictation.speechRecognitionLanguage"
    private static let backendKey = "dictation.speechTranscriberBackend"
    private let defaults: UserDefaults
    private var statusCheckID = UUID()

    init(defaults: UserDefaults = StetMobileAppGroup.defaults) {
        self.defaults = defaults
        selectedLanguage =
            defaults.string(forKey: Self.languageKey).flatMap(SpeechRecognitionLanguage.init(rawValue:))
            ?? Self.preferredLanguage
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
        if selectedLanguage != loadedLanguage {
            selectedLanguage = loadedLanguage
        }
        if selectedBackend != loadedBackend {
            selectedBackend = loadedBackend
        }
    }

    func refreshAssetStatus() async {
        let key = AssetKey(language: selectedLanguage, backend: selectedBackend)
        let checkID = UUID()
        statusCheckID = checkID

        let status = await AppleSpeechAssetManager.shared.status(
            for: key.language.localeIdentifier, backend: key.backend, mode: .streaming)
        guard statusCheckID == checkID, !Task.isCancelled else { return }
        assetStatus = status
    }

    func downloadAssetIfNeeded() async throws {
        _ = try await prepareTarget(allowsDownload: true)
    }

    func resolvedLocale() async throws -> Locale {
        try await AppleSpeechLocaleResolver.resolve(selectedLanguage.localeIdentifier, backend: selectedBackend)
    }

    func prepareLocale(allowsDownload: Bool = true) async throws -> Locale {
        try await prepareTarget(allowsDownload: allowsDownload).locale
    }

    func installedTargetIfAvailable() async throws -> PreparedSpeechTarget? {
        try Task.checkCancellation()
        let key = AssetKey(language: selectedLanguage, backend: selectedBackend)
        let locale = try await AppleSpeechLocaleResolver.resolve(
            key.language.localeIdentifier, backend: key.backend)
        let modules = AppleSpeechModule(locale: locale, backend: key.backend, mode: .streaming).modules
        let status = AppleSpeechAssetStatus(inventory: await AssetInventory.status(forModules: modules))
        if selectedLanguage == key.language, selectedBackend == key.backend {
            assetStatus = status
        }
        guard status.isInstalled else { return nil }
        return PreparedSpeechTarget(locale: locale, backend: key.backend)
    }

    func prepareTarget(allowsDownload: Bool = true) async throws -> PreparedSpeechTarget {
        try Task.checkCancellation()
        let key = AssetKey(language: selectedLanguage, backend: selectedBackend)
        if !allowsDownload {
            guard let installed = try await installedTargetIfAvailable() else {
                throw AppleSpeechAssetError.unavailable
            }
            return installed
        }

        statusCheckID = UUID()
        if !assetStatus.isInstalled { assetStatus = .downloading }
        do {
            let locale = try await AppleSpeechLocaleResolver.resolve(
                key.language.localeIdentifier, backend: key.backend)
            try await AppleSpeechAssetManager.shared.ensureInstalled(
                locale: locale, backend: key.backend, mode: .streaming)
            if selectedLanguage == key.language, selectedBackend == key.backend {
                statusCheckID = UUID()
                assetStatus = .installed
            }
            return PreparedSpeechTarget(locale: locale, backend: key.backend)
        } catch {
            if selectedLanguage == key.language, selectedBackend == key.backend, !(error is CancellationError) {
                statusCheckID = UUID()
                switch error {
                case AppleSpeechAssetError.unsupportedLocale: assetStatus = .unsupportedLocale
                case AppleSpeechAssetError.unavailable: assetStatus = .unavailable
                default: assetStatus = .failed(error.localizedDescription)
                }
            }
            throw error
        }
    }

    private static var preferredLanguage: SpeechRecognitionLanguage {
        let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
        if preferred == "zh-hant" || preferred.hasPrefix("zh-hant-") { return .chineseTraditional }
        if preferred == "zh" || preferred.hasPrefix("zh-") { return .chineseSimplified }
        return .englishUS
    }
}
