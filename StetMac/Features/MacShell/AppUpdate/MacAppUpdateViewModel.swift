#if os(macOS)
    import Combine
    import Foundation
    import Observation

    @MainActor
    @Observable
    final class MacAppUpdateViewModel: MacAppUpdateCoordinating {
        private let coordinator: any MacAppUpdateCoordinating
        private(set) var updateSnapshot: MacAppUpdateSnapshot
        @ObservationIgnored private var subscription: AnyCancellable?

        init(coordinator: any MacAppUpdateCoordinating) {
            self.coordinator = coordinator
            updateSnapshot = coordinator.updateSnapshot
            subscription = coordinator.updateSnapshots.sink { [weak self] in
                self?.updateSnapshot = $0
            }
        }

        var updateSnapshots: AnyPublisher<MacAppUpdateSnapshot, Never> { coordinator.updateSnapshots }

        var state: MacAppUpdateState { updateSnapshot.state }
        var isConfigured: Bool { updateSnapshot.isConfigured }
        var isChecking: Bool { updateSnapshot.isChecking }
        var canCheckForUpdates: Bool { updateSnapshot.canCheckForUpdates }
        var automaticallyChecksForUpdates: Bool { updateSnapshot.automaticallyChecksForUpdates }

        func checkForUpdates() { coordinator.checkForUpdates() }

        func setAutomaticallyChecksForUpdates(_ enabled: Bool) { coordinator.setAutomaticallyChecksForUpdates(enabled) }
    }
#endif
