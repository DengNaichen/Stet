#if os(macOS)
    import Combine
    import Foundation
    import Observation

    /// Presentation facade over the app compatibility list refresh.
    @MainActor
    @Observable
    final class MacCompatibilityViewModel {
        private let store: AppCompatibilityStore
        private(set) var refreshState: AppCompatibilityStore.RefreshState
        @ObservationIgnored private var subscription: AnyCancellable?

        init(store: AppCompatibilityStore) {
            self.store = store
            refreshState = store.refreshState
            subscription = store.$refreshState.sink { [weak self] in
                self?.refreshState = $0
            }
        }

        func refresh() async { await store.refresh() }
    }
#endif
