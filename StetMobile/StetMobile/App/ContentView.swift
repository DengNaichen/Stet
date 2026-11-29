import SwiftUI

struct ContentView: View {
    @ObservedObject var appViewModel: AppViewModel
    @ObservedObject var viewModel: SenseVoiceViewModel
    @ObservedObject var rewriteSettingsViewModel: RewriteSettingsViewModel

    var body: some View {
        nativeLinearTabView
            .onOpenURL { url in
                _ = appViewModel.handleIncomingURL(url)
            }
            .task {
                viewModel.start()
            }
    }

    private var nativeLinearTabView: some View {
        TabView(selection: $appViewModel.selectedTab) {
            Tab(value: AppViewModel.Tab.overview) {
                OverviewView()
                    .tint(nil)
            } label: {
                linearTabIcon("house", label: "Overview")
            }

            Tab(value: AppViewModel.Tab.history) {
                HistoryView()
                    .tint(nil)
            } label: {
                linearTabIcon("clock", label: "History")
            }

            Tab(value: AppViewModel.Tab.dictionary) {
                DictionaryView()
                    .tint(nil)
            } label: {
                linearTabIcon("book.closed", label: "Dictionary")
            }

            Tab(value: AppViewModel.Tab.settings) {
                RewriteSettingsView(viewModel: rewriteSettingsViewModel)
                    .tint(nil)
            } label: {
                linearTabIcon("gearshape", label: "Settings")
            }

            Tab(value: AppViewModel.Tab.dictation, role: dictationTabRole) {
                SenseVoiceView(
                    viewModel: viewModel,
                    languageLabel: rewriteSettingsViewModel.languageSummaryLabel,
                    speechAssetStatus: rewriteSettingsViewModel.speechAssetStatus,
                    isRewriteEnabled: rewriteSettingsViewModel.isRewriteEnabled,
                    onOpenSettings: {
                        appViewModel.selectedTab = .settings
                    }
                )
                .tint(nil)
            } label: {
                linearTabIcon("waveform", label: "Dictation")
            }
        }
        .tint(.primary)
    }

    /// Render a template UIImage so UIKit TabBar never forces `.fill` onto outline SF Symbols.
    private func linearTabIcon(_ systemName: String, label: String) -> some View {
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        let rendered = UIImage(systemName: systemName, withConfiguration: config)?
            .withRenderingMode(.alwaysTemplate)
        return Group {
            if let rendered {
                Image(uiImage: rendered)
                    .renderingMode(.template)
            } else {
                Image(systemName: systemName)
            }
        }
        .accessibilityLabel(label)
    }

    private var dictationTabRole: TabRole? {
        if #available(iOS 27.0, *) {
            return .prominent
        }
        return nil
    }
}

#if DEBUG
    #Preview {
        let store = StetMobileAppGroup.makeRewriteSettings()
        let coordinator = PreviewDictationSessionCoordinator()
        let dictationViewModel = SenseVoiceViewModel(coordinator: coordinator)
        ContentView(
            appViewModel: AppViewModel(dictationViewModel: dictationViewModel),
            viewModel: dictationViewModel,
            rewriteSettingsViewModel: RewriteSettingsViewModel(
                settingsStore: store, speechSettingsStore: SpeechRecognitionSettingsStore()
            )
        )
    }

    @MainActor
    private final class PreviewDictationSessionCoordinator: DictationSessionCoordinating {
        let events: AsyncStream<DictationCoordinatorEvent>
        private(set) var phase: DictationCoordinatorPhase = .idle

        private let continuation: AsyncStream<DictationCoordinatorEvent>.Continuation

        init() {
            (events, continuation) = AsyncStream.makeStream()
        }

        func start() {
            continuation.yield(.ready(engineName: "Apple Speech Preview"))
        }

        func recoverAudioSession() {}
        func startRecording(sessionId _: String) {}
        func stopRecording(sessionId _: String?) {}
        func cancelRecording(sessionId _: String) {}
        func shutdown() async {
            continuation.finish()
        }
    }
#endif
