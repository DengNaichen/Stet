#if os(macOS)
    import AppKit
    import Combine
    import Foundation
    import os

    @MainActor
    final class MacAppSessionController {
        static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
            category: "perfTrace"
        )
        static let permissionsLogger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
            category: "permissions"
        )
        typealias PrimaryActionSource = MacDictationWorkflowController.PrimaryActionSource

        var onChange: (() -> Void)?

        let workflowController: MacDictationWorkflowController
        let shellPresentationController: any MacShellPresenting
        let permissionGateController: any MacPermissionGatePresenting
        let onboardingWindowController = HostedWindowController(.onboarding)
        let permissionManager: MacPermissionManager
        let appBranchMonitor: AppBranchMonitor
        let defaults: UserDefaults
        let notificationCenter: NotificationCenter
        let hotkeyRegistrar: any MacDictationHotkeyRegistering
        var isMeetingSessionBusy: () -> Bool = { false }
        var onMeetingHotkey: () -> Void = {}
        var cancellables = Set<AnyCancellable>()
        var completionHandlingTask: Task<Void, Never>?
        var audioPrewarmTask: Task<Void, Never>?
        var pendingResultWithoutAutomaticCopy: String?
        var clipboardPendingDismissTask: Task<Void, Never>?
        var clipboardPendingAutoDismissDelay: Duration = .seconds(4)
        var clipboardPendingAutoDismissSleep: @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
        let hotkeyInteraction = MacDictationHotkeyInteraction()
        var previousDictationState: DictationState = .idle
        weak var presentationModel: (any MacAppPresentationModeling)?
        var onboardingStepState: MacOnboardingStep
        var firstSuccessPreviewText: String?
        var firstSuccessFailureMessage: String?
        var firstSuccessFailureCount = 0
        var detectedTargetApplication: AppInfo?
        var appBranchObserverID: UUID?
        var appLifecycleState = "active"

        init(
            workflowController: MacDictationWorkflowController,
            shellPresentationController: any MacShellPresenting,
            permissionGateController: any MacPermissionGatePresenting,
            permissionManager: MacPermissionManager,
            appBranchMonitor: AppBranchMonitor? = nil,
            defaults: UserDefaults = .standard,
            notificationCenter: NotificationCenter = .default,
            hotkeyRegistrar: any MacDictationHotkeyRegistering
        ) {
            self.workflowController = workflowController
            self.shellPresentationController = shellPresentationController
            self.permissionGateController = permissionGateController
            self.permissionManager = permissionManager
            self.appBranchMonitor = appBranchMonitor ?? .shared
            self.defaults = defaults
            self.notificationCenter = notificationCenter
            self.hotkeyRegistrar = hotkeyRegistrar
            self.onboardingStepState = .done
            configure()
        }

        isolated deinit {
            audioPrewarmTask?.cancel()
            completionHandlingTask?.cancel()
            clipboardPendingDismissTask?.cancel()
            if let appBranchObserverID {
                appBranchMonitor.removeObserver(appBranchObserverID)
            }
        }

        func configure() {
            workflowController.dictationViewModel.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.notifyChange()
                }
                .store(in: &cancellables)

            shellPresentationController.onVisibilityChange = { [weak self] in
                self?.notifyChange()
            }

            configureAppBranchMonitoring()
            bindState()
            bindLifecycleNotifications()
            registerHotkeys()
        }

        var dictationState: DictationState { workflowController.dictationViewModel.state }

        var isPanelVisible: Bool { shellPresentationController.isPanelVisible }

        var hasRequiredPermissions: Bool { permissionManager.hasRequiredPermissions }

        var onboardingStep: MacOnboardingStep { requiresOnboarding ? onboardingStepState : .done }

        var canContinueFirstSuccessOnboarding: Bool {
            !(firstSuccessPreviewText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }

        var canSkipFirstSuccessOnboarding: Bool { firstSuccessFailureCount >= 2 }

        var currentShowInDockPreference: Bool { defaults.object(forKey: MacPreferences.showInDock) as? Bool ?? false }

        var requiresOnboarding: Bool {
            isDebugForceOnboardingEnabled || !defaults.bool(forKey: MacPreferences.onboardingCompleted)
        }

        var shouldPresentOnboardingGate: Bool { requiresOnboarding && !onboardingStepState.allowsAudioCapture }

        var shouldPresentRuntimePermissionFailureWindow: Bool { !hasRequiredPermissions }

        var shouldPresentPermissionGate: Bool {
            shouldPresentOnboardingGate || shouldPresentRuntimePermissionFailureWindow
        }

        var isDebugForceOnboardingEnabled: Bool {
            if defaults.bool(forKey: MacPreferences.debugForceOnboarding) {
                return true
            }

            if ProcessInfo.processInfo.arguments.contains("--force-onboarding") {
                return true
            }

            guard let value = ProcessInfo.processInfo.environment["STET_FORCE_ONBOARDING"] else {
                return false
            }

            return ["1", "true", "yes", "on"].contains(value.lowercased())
        }
    }
#endif
