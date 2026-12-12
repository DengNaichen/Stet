#if os(macOS)
    import Combine
    import Foundation
    import Observation

    @MainActor
    @Observable
    final class MacAppUpdateViewModel: MacAppUpdateCoordinating {
        private let coordinator: any MacAppUpdateCoordinating
        private let observed: PresentationValue<MacAppUpdateSnapshot>
        private var snapshot: MacAppUpdateSnapshot { observed.value }

        init(coordinator: any MacAppUpdateCoordinating) {
            self.coordinator = coordinator
            observed = PresentationValue(coordinator.updateSnapshot, updates: coordinator.updateSnapshots)
        }

        var updateSnapshot: MacAppUpdateSnapshot { snapshot }
        var updateSnapshots: AnyPublisher<MacAppUpdateSnapshot, Never> { coordinator.updateSnapshots }

        var state: MacAppUpdateState { snapshot.state }
        var isConfigured: Bool { snapshot.isConfigured }
        var isChecking: Bool { snapshot.isChecking }
        var canCheckForUpdates: Bool { snapshot.canCheckForUpdates }
        var automaticallyChecksForUpdates: Bool { snapshot.automaticallyChecksForUpdates }

        func checkForUpdates() { coordinator.checkForUpdates() }

        func setAutomaticallyChecksForUpdates(_ enabled: Bool) { coordinator.setAutomaticallyChecksForUpdates(enabled) }
    }
#endif
