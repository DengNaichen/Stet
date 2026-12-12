#if os(macOS)
    import Foundation

    extension MacAppSessionController {
        func advanceOnboarding() {
            guard requiresOnboarding else {
                onboardingStepState = .done
                notifyChange()
                return
            }

            switch onboardingStepState {
            case .language:
                onboardingStepState = .permissions
            case .permissions:
                guard hasRequiredPermissions else { return }
                onboardingStepState = .shortcut
            case .shortcut:
                prepareFirstSuccessStep()
                onboardingStepState = .firstSuccess
            case .firstSuccess:
                guard canContinueFirstSuccessOnboarding || canSkipFirstSuccessOnboarding else { return }
                onboardingStepState = .appearance
            case .appearance, .done:
                break
            }

            notifyChange()
        }

        func retreatOnboarding() {
            guard requiresOnboarding else {
                onboardingStepState = .done
                notifyChange()
                return
            }

            switch onboardingStepState {
            case .language:
                break
            case .permissions:
                onboardingStepState = .language
            case .shortcut:
                onboardingStepState = .permissions
            case .firstSuccess:
                onboardingStepState = .shortcut
            case .appearance:
                onboardingStepState = .firstSuccess
            case .done:
                onboardingStepState = .appearance
            }

            notifyChange()
        }

        func finishOnboarding() {
            defaults.set(true, forKey: MacPreferences.onboardingCompleted)
            onboardingStepState = .done
            permissionGateController.hide()
            notifyChange()
        }

        func setDebugForceOnboardingEnabled(_ enabled: Bool) {
            defaults.set(enabled, forKey: MacPreferences.debugForceOnboarding)

            #if DEBUG
                if !enabled {
                    defaults.set(true, forKey: MacPreferences.onboardingCompleted)
                }
            #endif

            resetOnboardingProgressIfNeeded()
            notifyChange()
        }

        func resetOnboardingForDebug() {
            defaults.set(false, forKey: MacPreferences.onboardingCompleted)
            resetOnboardingProgressIfNeeded(forceRestart: true)
            notifyChange()
        }
    }

    extension MacAppSessionController {
        func updateOnboardingProgress(state: DictationState) {
            if onboardingStepState == .firstSuccess {
                switch state {
                case .result(let text), .clipboardPending(let text):
                    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    firstSuccessPreviewText = trimmedText.isEmpty ? nil : trimmedText
                    firstSuccessFailureMessage = nil
                case .error(let failure):
                    firstSuccessFailureCount += 1
                    firstSuccessFailureMessage = inferredFirstSuccessFailureMessage(for: failure)
                default: break
                }
            }

            notifyChange()
        }

        func prepareFirstSuccessStep() {
            firstSuccessPreviewText = nil
            firstSuccessFailureMessage = nil
            firstSuccessFailureCount = 0

            switch dictationState {
            case .result, .error, .clipboardPending:
                workflowController.dictationViewModel.send(.resetTapped)
            case .idle, .starting, .listening, .processing:
                break
            }
        }

        func inferredFirstSuccessFailureMessage(for failure: DictationFailure) -> String {
            if failure == .autoPastePermissionMissing {
                return String(
                    localized:
                        "Unable to paste automatically, please grant Input Monitoring or Accessibility access.")
            }

            switch failure.classification {
            case .authentication:
                return String(localized: "Connection unavailable, please re-verify your login status.")
            case .configuration:
                return String(localized: "Model configuration unavailable, please check provider settings.")
            case .network:
                return String(localized: "Processing failed, please check your network or model configuration.")
            case .permissions:
                return String(localized: "Unable to access microphone, please check system permissions.")
            case .noSpeech:
                return String(localized: "No voice input detected, please try again.")
            case .output:
                return String(localized: "Text output failed, but your transcription is available.")
            case .service, .state, .unknown:
                return String(localized: "Dictation failed, please try again.")
            }
        }

        func resetOnboardingProgressIfNeeded(forceRestart: Bool = false) {
            guard requiresOnboarding else {
                onboardingStepState = .done
                return
            }

            guard forceRestart || onboardingStepState == .done else {
                return
            }

            onboardingStepState = .language
        }
    }
#endif
