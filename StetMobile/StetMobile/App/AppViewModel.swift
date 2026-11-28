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

    init(dictationViewModel: SenseVoiceViewModel) {
        self.dictationViewModel = dictationViewModel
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
            dictationViewModel.ensureMicAlive()
            return true
        default:
            return false
        }
    }
}
