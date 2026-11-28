import Combine
import Foundation

@MainActor
final class AppViewModel: ObservableObject {
    enum Tab: Hashable {
        case overview
        case dictation
        case history
        case dictionary
        case settings
    }

    @Published var selectedTab: Tab = .dictation

    private let dictationViewModel: SenseVoiceViewModel
    private let requestSpeechAuthorization: () -> Void

    init(
        dictationViewModel: SenseVoiceViewModel,
        requestSpeechAuthorization: @escaping () -> Void = SpeechRecognitionAuthorizationHelper.requestIfNotDetermined
    ) {
        self.dictationViewModel = dictationViewModel
        self.requestSpeechAuthorization = requestSpeechAuthorization
    }

    @discardableResult
    func handleIncomingURL(_ url: URL) -> Bool {
        guard url.scheme == "stetmobile" else { return false }
        switch url.host {
        case "settings":
            selectedTab = .settings
            return true
        case "setup", "dictate":
            selectedTab = .dictation
            requestSpeechAuthorization()
            dictationViewModel.ensureMicAlive()
            return true
        default:
            return false
        }
    }
}
