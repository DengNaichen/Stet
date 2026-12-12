#if os(macOS)
    import Combine
    import Foundation

    @MainActor
    final class MacSettingsShellViewModel: ObservableObject {
        let coordinator: any MacSettingsShellCoordinating

        init(coordinator: any MacSettingsShellCoordinating) {
            self.coordinator = coordinator
        }

        func openSettings(using action: () -> Void) { coordinator.openSettings(using: action) }

    }
#endif
