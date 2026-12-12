#if os(macOS)
    import Combine
    import Foundation

    @MainActor
    final class MacDictationCommandsViewModel: ObservableObject {
        private let coordinator: any MacDictationCommandsCoordinating
        var objectWillChange: AnyPublisher<Void, Never> { coordinator.updates }

        init(coordinator: any MacDictationCommandsCoordinating) {
            self.coordinator = coordinator
        }

        var menuBarSymbolName: String { coordinator.menuBarSymbolName }

        var primaryButtonTitle: String { coordinator.primaryButtonTitle }

        var panelButtonTitle: String { coordinator.panelButtonTitle }

        func performPrimaryAction() { coordinator.performPrimaryAction() }

        func togglePanel() { coordinator.togglePanel() }
    }
#endif
