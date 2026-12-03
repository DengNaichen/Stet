import Combine
import Foundation
import StetAI
import StetCore

@MainActor
final class RewriteSettingsViewModel: ObservableObject {
    enum QwenKeyValidationState: Equatable {
        case idle
        case validating
        case success
        case failed(String)
    }

    private let settingsStore: RewriteSettingsStore
    let speechSettingsStore: SpeechRecognitionSettingsStore
    private let qwenCredentialStore: QwenASRCredentialStore
    private let qwenKeyValidator: @Sendable (String) async throws -> Void
    private let catalogStore: RewriteModelCatalogStore
    let credentials: RewriteCredentialEditor
    private var cancellables: Set<AnyCancellable> = []

    @Published var qwenAPIKeyInput = "" {
        didSet {
            if qwenAPIKeyInput != oldValue, qwenKeyValidationState != .idle {
                qwenKeyValidationState = .idle
            }
        }
    }
    @Published private(set) var hasConfiguredQwenAPIKey = false
    @Published private(set) var qwenKeyValidationState: QwenKeyValidationState = .idle

    var onSpeechAssetBecameReady: (() -> Void)?

    init(
        settingsStore: RewriteSettingsStore,
        speechSettingsStore: SpeechRecognitionSettingsStore,
        qwenCredentialStore: QwenASRCredentialStore = QwenASRCredentialStore(),
        qwenKeyValidator: (@Sendable (String) async throws -> Void)? = nil,
        catalogStore: RewriteModelCatalogStore? = nil
    ) {
        let catalogStore = catalogStore ?? .shared
        self.settingsStore = settingsStore
        self.speechSettingsStore = speechSettingsStore
        self.qwenCredentialStore = qwenCredentialStore
        self.qwenKeyValidator =
            qwenKeyValidator ?? { key in
                try await URLSessionQwenRealtimeTransport.validateAPIKey(key)
            }
        self.catalogStore = catalogStore
        credentials = RewriteCredentialEditor(settings: settingsStore, provider: settingsStore.selectedProvider)

        for publisher in [
            catalogStore.objectWillChange, credentials.objectWillChange, speechSettingsStore.objectWillChange,
        ] {
            publisher.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        }
        catalogStore.$catalog.dropFirst().sink { [weak self] _ in self?.refreshSyncedAPIKey() }
            .store(in: &cancellables)
        refreshSpeechCredentials()
    }

    var isRewriteEnabled: Bool {
        get { settingsStore.isRewriteEnabled }
        set {
            objectWillChange.send()
            settingsStore.isRewriteEnabled = newValue
        }
    }

    var selectedProvider: DictationProvider {
        get { settingsStore.selectedProvider }
        set {
            objectWillChange.send()
            settingsStore.selectedProvider = newValue
            refreshSyncedAPIKey()
        }
    }

    var customBaseURL: String {
        get { credentials.customEndpoint.baseURL }
        set {
            credentials.editCustomBaseURL(newValue)
            settingsStore.customEndpoint = credentials.customEndpoint
        }
    }

    var customModelID: String {
        get { credentials.customEndpoint.modelID }
        set {
            credentials.customEndpoint.modelID = newValue
            settingsStore.customModelID = newValue
        }
    }

    var discoveredCustomModels: [String] { credentials.customEndpoint.discoveredModels }
    var availableProviders: [DictationProvider] { settingsStore.availableProviders }
    var availableModels: [RewriteModelDescriptor] { settingsStore.availableModels }
    var selectedModelID: String { settingsStore.selection.resolvedModelID ?? "" }
    func selectModel(_ id: String) {
        objectWillChange.send()
        settingsStore.selectModel(id)
    }
    func isProviderEnabled(_ provider: DictationProvider) -> Bool { settingsStore.isProviderEnabled(provider) }
    var availableThinkingLevels: [RewriteThinkingLevel] { settingsStore.availableThinkingLevels }
    var selectedThinkingLevel: RewriteThinkingLevel {
        get { settingsStore.selection.thinkingLevel ?? .off }
        set {
            objectWillChange.send()
            settingsStore.selectThinkingLevel(newValue)
        }
    }
    var catalogRevision: Int { catalogStore.revision }
    var catalogRefreshState: RewriteModelCatalogStore.RefreshState { catalogStore.refreshState }
    func refreshModelCatalog() async { await catalogStore.refresh() }

    func refreshSyncedAPIKey() {
        credentials.refreshSyncedAPIKey(for: selectedProvider)
    }

    var selectedSpeechEngine: MobileDictationEngine {
        get { speechSettingsStore.selectedEngine }
        set {
            guard speechSettingsStore.selectedEngine != newValue else { return }
            speechSettingsStore.selectedEngine = newValue
            if newValue == .qwenRealtime {
                refreshSpeechCredentials()
                onSpeechAssetBecameReady?()
            } else {
                Task { await refreshSpeechAssetStatus() }
            }
        }
    }

    func refreshSpeechCredentials() {
        let stored = (try? qwenCredentialStore.loadAPIKey()) ?? ""
        hasConfiguredQwenAPIKey = !stored.isEmpty
        if qwenAPIKeyInput != stored {
            qwenAPIKeyInput = stored
        }
    }

    func saveQwenAPIKey() {
        let trimmed = qwenAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try qwenCredentialStore.saveAPIKey(trimmed)
            qwenAPIKeyInput = trimmed
            hasConfiguredQwenAPIKey = !trimmed.isEmpty
            if !trimmed.isEmpty {
                onSpeechAssetBecameReady?()
            }
        } catch {
            qwenKeyValidationState = .failed(error.localizedDescription)
        }
    }

    func verifyAndSaveQwenAPIKey() async {
        let trimmed = qwenAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            qwenKeyValidationState = .failed(QwenRealtimeEngineError.missingAPIKey.localizedDescription)
            return
        }
        qwenKeyValidationState = .validating
        do {
            try await qwenKeyValidator(trimmed)
            try qwenCredentialStore.saveAPIKey(trimmed)
            qwenAPIKeyInput = trimmed
            hasConfiguredQwenAPIKey = true
            qwenKeyValidationState = .success
            onSpeechAssetBecameReady?()
        } catch {
            qwenKeyValidationState = .failed(error.localizedDescription)
        }
    }

    var selectedLanguage: SpeechRecognitionLanguage {
        get { speechSettingsStore.selectedLanguage }
        set {
            guard speechSettingsStore.selectedLanguage != newValue else { return }
            speechSettingsStore.selectedLanguage = newValue
            if !newValue.supportsAutoDetectEnglish {
                speechSettingsStore.secondaryLanguage = nil
            }
            Task { await refreshSpeechAssetStatus() }
        }
    }

    var autoDetectEnglishEnabled: Bool {
        get {
            speechSettingsStore.selectedLanguage.supportsAutoDetectEnglish
                && speechSettingsStore.secondaryLanguage == .englishUS
        }
        set {
            guard speechSettingsStore.selectedLanguage.supportsAutoDetectEnglish else {
                speechSettingsStore.secondaryLanguage = nil
                return
            }
            let target: SpeechRecognitionLanguage? = newValue ? .englishUS : nil
            guard speechSettingsStore.secondaryLanguage != target else { return }
            speechSettingsStore.secondaryLanguage = target
            Task { await refreshSpeechAssetStatus() }
        }
    }

    var canConfigureAutoDetectEnglish: Bool {
        speechSettingsStore.selectedLanguage.supportsAutoDetectEnglish
    }

    var speechSummaryLabel: String {
        switch selectedSpeechEngine {
        case .appleSpeech:
            return languageSummaryLabel
        case .qwenRealtime:
            return MobileDictationEngine.qwenRealtime.displayName
        }
    }

    var languageSummaryLabel: String {
        if autoDetectEnglishEnabled {
            return "\(selectedLanguage.shortLabel) · Auto EN"
        }
        return selectedLanguage.shortLabel
    }

    var rewriteSummary: String {
        guard settingsStore.isRewriteEnabled else { return "Off" }
        if settingsStore.selectedProvider == .custom {
            let modelID = settingsStore.customModelID
            return modelID.isEmpty ? selectedProvider.displayName : modelID
        }
        return availableModels.first { $0.id == selectedModelID }?.displayName
            ?? settingsStore.selectedProvider.displayName
    }

    var speechAssetStatus: AppleSpeechAssetStatus {
        speechSettingsStore.assetStatus
    }

    var secondarySpeechAssetStatus: AppleSpeechAssetStatus? {
        speechSettingsStore.secondaryAssetStatus
    }

    func refreshSpeechAssetStatus() async {
        await speechSettingsStore.refreshAssetStatus()
    }

    func downloadSpeechAsset() async {
        try? await speechSettingsStore.downloadAssetIfNeeded()
        if speechSettingsStore.assetStatus.isInstalled { onSpeechAssetBecameReady?() }
    }

    func downloadSecondarySpeechAsset() async {
        await speechSettingsStore.downloadSecondaryAssetIfNeeded()
        await speechSettingsStore.refreshAssetStatus()
    }
}
