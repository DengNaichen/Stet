import StetCore
import SwiftUI

@main
struct StetMobileApp: App {
    @StateObject private var rewriteSettingsStore: RewriteSettingsStore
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
        let store = RewriteSettingsStore(defaults: StetMobileAppGroup.defaults)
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
        _rewriteSettingsStore = StateObject(wrappedValue: store)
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
        let engine = AppleSpeechDictationEngine(
            settingsStore: speechSettingsStore,
            dictionary: dictionaryModel,
            audioCapture: audioCapture,
            allowsAssetDownload: true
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
