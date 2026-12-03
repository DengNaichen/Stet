import StetAI
import StetCore
import SwiftUI

@main
struct StetMobileApp: App {
    @StateObject private var speechSettingsStore: SpeechRecognitionSettingsStore
    @StateObject private var rewriteSettingsViewModel: RewriteSettingsViewModel
    @StateObject private var appViewModel: AppViewModel
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var viewModel: SenseVoiceViewModel
    private let activityRecorder: SyncedDictationActivityRecorder
    private let sharedDictionaryModel: DictionaryModel

    init() {
        RetiredDictationModelCleanup.removeWhisperModel()
        StetMobileAppGroup.migrateLegacyStandardDefaultsIfNeeded()

        let dictionaryModel = DictionaryModel(defaults: StetMobileAppGroup.defaults)
        let store = StetMobileAppGroup.makeRewriteSettings()
        store.migrateLegacyModelIfNeeded()
        let speechSettingsStore = SpeechRecognitionSettingsStore(defaults: StetMobileAppGroup.defaults)
        let recorder = SyncedDictationActivityRecorder()
        let dependencies = StetMobileComposition.makeDependencies(
            settingsStore: store,
            speechSettingsStore: speechSettingsStore,
            dictionaryModel: dictionaryModel,
            activityRecorder: recorder
        )
        let dictationViewModel = SenseVoiceViewModel(
            coordinator: dependencies.dictationCoordinator
        )
        dependencies.bindVolumeUpdates { [weak dictationViewModel] level in
            dictationViewModel?.updateRecordingLevel(level)
        }

        let settingsViewModel = RewriteSettingsViewModel(
            settingsStore: store,
            speechSettingsStore: speechSettingsStore
        )
        settingsViewModel.onSpeechAssetBecameReady = { [weak dictationViewModel] in
            dictationViewModel?.ensureMicAlive()
        }

        recorder.drainPendingKeyboardRecords()
        DictationTimingStore.shared.reloadFromDisk()

        self.activityRecorder = recorder
        self.sharedDictionaryModel = dictionaryModel
        _speechSettingsStore = StateObject(wrappedValue: speechSettingsStore)
        _rewriteSettingsViewModel = StateObject(wrappedValue: settingsViewModel)
        _viewModel = StateObject(wrappedValue: dictationViewModel)
        _appViewModel = StateObject(wrappedValue: AppViewModel(dictationViewModel: dictationViewModel))
    }

    var body: some Scene {
        WindowGroup {
            ContentView(
                appViewModel: appViewModel,
                viewModel: viewModel,
                rewriteSettingsViewModel: rewriteSettingsViewModel
            )
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                activityRecorder.drainPendingKeyboardRecords()
                DictationTimingStore.shared.reloadFromDisk()
                _ = sharedDictionaryModel.loadEntries()
                SpeechRecognitionAuthorizationHelper.requestIfNotDetermined()
                viewModel.ensureMicAlive()
                rewriteSettingsViewModel.refreshSyncedAPIKey()
                rewriteSettingsViewModel.refreshSpeechCredentials()
                Task {
                    await rewriteSettingsViewModel.refreshSpeechAssetStatus()
                }
            }
        }
    }
}

@MainActor
private enum StetMobileComposition {
    struct Dependencies {
        let dictationCoordinator: any DictationSessionCoordinating
        let bindVolumeUpdates: (@escaping @MainActor (Float) -> Void) -> Void
    }

    static func makeDependencies(
        settingsStore: RewriteSettingsStore,
        speechSettingsStore: SpeechRecognitionSettingsStore,
        dictionaryModel: DictionaryModel,
        activityRecorder: SyncedDictationActivityRecorder
    ) -> Dependencies {
        let audioCapture = OnDemandASRAudioCapture(strategy: .builtInPreferred)
        let appleEngine = AppleSpeechDictationEngine(
            settingsStore: speechSettingsStore,
            audioCapture: audioCapture,
            allowsAssetDownload: true
        )
        let qwenEngine = QwenRealtimeDictationEngine(
            audioCapture: audioCapture,
            dictionary: dictionaryModel
        )
        let engine = MobileSwitchingSpeechEngine(
            settingsStore: speechSettingsStore,
            appleEngine: appleEngine,
            qwenEngine: qwenEngine,
            audioCapture: audioCapture
        )
        let coordinator = DictationSessionCoordinator(
            engine: engine,
            permissionProvider: SystemMicrophonePermissionProvider(),
            postProcessor: SettingsTranscriptPostProcessor(
                settingsStore: settingsStore,
                dictionary: dictionaryModel
            ),
            activityRecorder: activityRecorder
        )
        return Dependencies(
            dictationCoordinator: coordinator,
            bindVolumeUpdates: { handler in
                engine.onVolumeUpdate = { level in
                    Task { @MainActor in
                        handler(level)
                    }
                }
            }
        )
    }
}
