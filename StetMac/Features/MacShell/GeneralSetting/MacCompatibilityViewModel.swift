#if os(macOS)
    import Combine
    import Foundation
    import Observation

    /// Presentation facade over the app compatibility list refresh.
    @MainActor
    @Observable
    final class MacCompatibilityViewModel {
        private let store: AppCompatibilityStore
        private let state: PresentationValue<AppCompatibilityStore.RefreshState>

        init(store: AppCompatibilityStore) {
            self.store = store
            state = PresentationValue(store.refreshState, updates: store.$refreshState)
        }

        var refreshState: AppCompatibilityStore.RefreshState { state.value }

        func refresh() async { await store.refresh() }
    }
#endif
