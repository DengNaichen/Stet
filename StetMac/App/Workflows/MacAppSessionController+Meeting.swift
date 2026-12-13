#if os(macOS)
    import Foundation

    extension MacAppSessionController {
        var isDictationBlockingMeeting: Bool {
            workflowController.dictationViewModel.isBusy
        }

        func handleMeetingHotkeyPressed() {
            guard !isDictationBlockingMeeting else { return }

            if requiresOnboarding && !onboardingStepState.allowsAudioCapture {
                presentRequiredPermissionsGateIfNeeded()
                return
            }

            guard hasRequiredPermissions else {
                presentRequiredPermissionsGateIfNeeded()
                return
            }

            onMeetingHotkey()
        }
    }
#endif
