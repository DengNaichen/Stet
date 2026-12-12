#if os(macOS) && DEBUG
    import Combine

    @MainActor
    final class MockOnboardingCoordinator: MacPermissionsCoordinating, ObservableObject {
        var updates: AnyPublisher<Void, Never> { objectWillChange.eraseToAnyPublisher() }

        @Published var onboardingStep: MacOnboardingStep
        @Published var microphoneAccessNeedsAttention = false
        @Published var autoPasteAccessNeedsAttention = false
        let microphonePermissionActionTitle = "Grant"
        let firstSuccessPreviewText: String? = "Tomorrow at 3 PM, help me book it."
        let canContinueFirstSuccessOnboarding = true
        let canSkipFirstSuccessOnboarding = true

        init(step: MacOnboardingStep = .language) { onboardingStep = step }

        func requestAutoPasteAccess() { autoPasteAccessNeedsAttention = false }
        func resolveMicrophoneAccess() { microphoneAccessNeedsAttention = false }
        func openAccessibilitySettings() {}

        func advanceOnboarding() {
            onboardingStep = MacOnboardingStep(rawValue: onboardingStep.rawValue + 1) ?? .done
        }

        func retreatOnboarding() {
            onboardingStep =
                onboardingStep == .done
                ? .firstSuccess : MacOnboardingStep(rawValue: onboardingStep.rawValue - 1) ?? .language
        }

        func finishOnboarding() { onboardingStep = .done }
    }
#endif
