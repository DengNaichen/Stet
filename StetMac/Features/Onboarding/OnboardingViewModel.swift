#if os(macOS)
    import AuthenticationServices
    import StetAI
    import StetCore
    import Combine
    import FluidAudio
    import Foundation
    import KeyboardShortcuts

    @MainActor
    final class OnboardingViewModel: ObservableObject {
        enum EngineDownloadState: Equatable {
            case idle
            case running(FunASRNanoInstallationProgress?)
            case cancelling
            case ready
            case failed(String)
        }

        @Published var transcriptionPrimaryLanguage: String = "en" {
            didSet {
                settingsStore.saveTranscriptionPrimaryLanguage(transcriptionPrimaryLanguage)
                if oldValue != transcriptionPrimaryLanguage { updateEngineRouting() }
            }
        }

        @Published var transcriptionSecondaryLanguage: String? = nil {
            didSet {
                settingsStore.saveTranscriptionSecondaryLanguage(transcriptionSecondaryLanguage)
                if oldValue != transcriptionSecondaryLanguage { updateEngineRouting() }
            }
        }

        @Published private(set) var transcriptionEngine: TranscriptionEngine = .funASRNano

        @Published private(set) var shortcutSummaryText = String(localized: "Shortcut configured")
        @Published private(set) var onboardingPreviewTheme: MacDictationVisualTheme = .egg
        @Published private(set) var engineDownloadState: EngineDownloadState = .idle

        private let coordinator: any MacPermissionsCoordinating
        private let settingsStore: DictationSettingsStore
        private let credentialValidationService: any ProviderCredentialValidating
        private let fluidAudioModelManager: FluidAudioModelManager
        private let funASRNanoModelManager: FunASRNanoModelManager
        private var engineDownloadTask: Task<Void, Never>?
        private var engineDownloadID: UUID?
        private var cancellables = Set<AnyCancellable>()

        init(
            coordinator: any MacPermissionsCoordinating,
            settingsStore: DictationSettingsStore = DictationSettingsStore(),
            credentialValidationService: (any ProviderCredentialValidating)? = nil,
            fluidAudioModelManager: FluidAudioModelManager = FluidAudioModelManager(),
            funASRNanoModelManager: FunASRNanoModelManager = FunASRNanoModelManager()
        ) {
            self.coordinator = coordinator
            self.settingsStore = settingsStore
            self.credentialValidationService = credentialValidationService ?? ProviderCredentialValidationService()
            self.fluidAudioModelManager = fluidAudioModelManager
            self.funASRNanoModelManager = funASRNanoModelManager

            self.transcriptionPrimaryLanguage = settingsStore.loadTranscriptionPrimaryLanguage()
            self.transcriptionSecondaryLanguage = settingsStore.loadTranscriptionSecondaryLanguage()
            self.transcriptionEngine = TranscriptionLanguageRouting.resolveEngine(
                primary: transcriptionPrimaryLanguage,
                secondary: transcriptionSecondaryLanguage
            )
            coordinator.updates
                .sink { [weak self] _ in
                    self?.objectWillChange.send()
                }
                .store(in: &cancellables)
        }

        var autoPasteStatusText: String {
            coordinator.autoPasteStatusText
        }

        var microphoneAccessStatusText: String {
            coordinator.microphoneAccessStatusText
        }

        var microphoneAccessNeedsAttention: Bool {
            coordinator.microphoneAccessNeedsAttention
        }

        var microphonePermissionActionTitle: String {
            coordinator.microphonePermissionActionTitle
        }

        var autoPasteAccessNeedsAttention: Bool {
            coordinator.autoPasteAccessNeedsAttention
        }

        var hasRequiredPermissions: Bool {
            !microphoneAccessNeedsAttention && !autoPasteAccessNeedsAttention
        }

        var onboardingStep: MacOnboardingStep {
            coordinator.onboardingStep
        }

        var onboardingMode: MacOnboardingMode? {
            coordinator.onboardingMode
        }

        var shortcutTestDetectedPress: Bool {
            coordinator.shortcutTestDetectedPress
        }

        var shortcutTestCompletedRoundTrip: Bool {
            coordinator.shortcutTestCompletedRoundTrip
        }

        var shortcutTestPreviewText: String? {
            coordinator.shortcutTestPreviewText
        }

        var canContinueShortcutOnboarding: Bool {
            coordinator.canContinueShortcutOnboarding
        }

        var firstSuccessPreviewText: String? {
            coordinator.firstSuccessPreviewText
        }

        var firstSuccessFailureMessage: String? {
            coordinator.firstSuccessFailureMessage
        }

        var canContinueFirstSuccessOnboarding: Bool {
            coordinator.canContinueFirstSuccessOnboarding
        }

        var canSkipFirstSuccessOnboarding: Bool {
            coordinator.canSkipFirstSuccessOnboarding
        }

        var canFinishAppearanceOnboarding: Bool {
            coordinator.canFinishAppearanceOnboarding
        }

        var engineDownloadPrimaryButtonTitle: String {
            switch engineDownloadState {
            case .idle: String(localized: "Download")
            case .running: String(localized: "Downloading...")
            case .cancelling: String(localized: "Canceling…")
            case .ready: String(localized: "Continue")
            case .failed: String(localized: "Try again")
            }
        }

        var isEngineDownloadRunning: Bool {
            switch engineDownloadState {
            case .running, .cancelling: true
            default: false
            }
        }
        var canContinueEngineDownload: Bool { engineDownloadState == .ready }

        var engineDownloadStageTitle: String {
            switch engineDownloadState {
            case .running(let progress):
                progress?.title
                    ?? (transcriptionEngine == .fluidAudio
                        ? String(localized: "Downloading Parakeet V3…")
                        : String(localized: "Downloading speech decoder…"))
            case .cancelling:
                String(localized: "Canceling preparation…")
            default:
                ""
            }
        }

        var engineDownloadProgress: FunASRNanoInstallationProgress? {
            if case .running(let progress) = engineDownloadState { return progress }
            return nil
        }

        func requestAutoPasteAccess() {
            coordinator.requestAutoPasteAccess()
        }

        func resolveMicrophoneAccess() {
            coordinator.resolveMicrophoneAccess()
        }

        func openAccessibilitySettings() {
            coordinator.openAccessibilitySettings()
        }

        func chooseOnboardingMode(_ mode: MacOnboardingMode) {
            clearFlowMessages()
            coordinator.chooseOnboardingMode(mode)
        }

        private func updateEngineRouting() {
            transcriptionEngine = TranscriptionLanguageRouting.resolveEngine(
                primary: transcriptionPrimaryLanguage,
                secondary: transcriptionSecondaryLanguage
            )
            if engineDownloadTask != nil {
                cancelEngineDownload()
            } else if coordinator.onboardingStep == .language {
                engineDownloadState = .idle
            }
        }

        func cancelEngineDownload() {
            guard let engineDownloadTask else { return }
            engineDownloadState = .cancelling
            engineDownloadTask.cancel()
        }

        private func prepareTranscriptionEngineIfNeeded() async {
            guard engineDownloadTask == nil, engineDownloadState != .ready else { return }
            let id = UUID()
            let engine = transcriptionEngine
            let nano = funASRNanoModelManager
            let parakeet = fluidAudioModelManager
            engineDownloadID = id
            let task = Task { [weak self] in
                defer {
                    self?.engineDownloadID = nil
                    self?.engineDownloadTask = nil
                }
                do {
                    try Task.checkCancellation()
                    switch engine {
                    case .fluidAudio:
                        if !parakeet.isModelDownloaded() { try await parakeet.downloadModel() }
                    case .funASRNano:
                        if !nano.isModelDownloaded() {
                            try await nano.installDefaultModel { [weak self] progress in
                                DispatchQueue.main.async { [weak self] in
                                    guard let self, self.engineDownloadID == id,
                                        case .running = self.engineDownloadState
                                    else { return }
                                    self.engineDownloadState = .running(progress)
                                }
                            }
                        }
                    }
                    try Task.checkCancellation()
                    self?.engineDownloadState = .ready
                    switch engine {
                    case .fluidAudio:
                        self?.settingsStore.saveTranscriptionEngine(.fluidAudio)
                        Task(priority: .userInitiated) {
                            try? await LocalParakeetContextManager.shared.loadModel(version: .v3) { version in
                                try await FluidAudioModelManager.loadModel(version: version)
                            }
                        }
                    case .funASRNano:
                        self?.settingsStore.saveTranscriptionEngine(.funASRNano)
                    }
                } catch {
                    self?.engineDownloadState =
                        Task.isCancelled || error is CancellationError
                        ? .idle : .failed(error.localizedDescription)
                }
            }
            engineDownloadTask = task
            engineDownloadState = .running(nil)
            await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
        }

        func handleEngineDownloadPrimaryAction() async {
            if canContinueEngineDownload {
                continueOnboarding()
                return
            }

            switch engineDownloadState {
            case .idle, .failed:
                await prepareTranscriptionEngineIfNeeded()
            default:
                break
            }
        }

        func selectOnboardingAppearanceTheme(_ theme: MacDictationVisualTheme) {
            onboardingPreviewTheme = theme
            coordinator.selectOnboardingAppearanceTheme(theme)
        }

        func applyOnboardingAppearanceTheme() {
            coordinator.applyOnboardingAppearanceTheme()
        }

        func continueOnboarding() {
            let stepString: String
            switch coordinator.onboardingStep {
            case .language: stepString = "language"
            case .permissions: stepString = "permissions"
            case .shortcut: stepString = "shortcut"
            case .firstSuccess: stepString = "first_success"
            case .appearance: stepString = "appearance"
            case .done: stepString = "done"
            }
            AnalyticsService.track("onboarding_step_completed", parameters: ["step": stepString])
            coordinator.advanceOnboarding()
        }

        func retreatOnboarding() {
            clearFlowMessages()
            coordinator.retreatOnboarding()
        }

        func finishOnboarding() {
            AnalyticsService.track("onboarding_step_completed", parameters: ["step": "done"])
            coordinator.finishOnboarding()
        }

        func updateShortcutSummary(_ shortcut: KeyboardShortcuts.Shortcut?) {
            shortcutSummaryText = shortcut.map { "\($0)" } ?? String(localized: "Shortcut configured")
        }

        private func clearFlowMessages() {}

    }
#endif
