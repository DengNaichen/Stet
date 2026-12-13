#if os(macOS)
    import Combine
    import Foundation
    import os

    extension MacAppSessionController {
        func performPrimaryAction() {
            performPrimaryAction(source: .interface)
        }
    }

    extension MacAppSessionController {
        func performPrimaryAction(source: PrimaryActionSource) {
            DictationRuntimeProbe.shared.markAction("performPrimaryAction:\(source)")

            if requiresOnboarding && !onboardingStepState.allowsAudioCapture {
                presentRequiredPermissionsGateIfNeeded()
                return
            }

            switch dictationState {
            case .idle, .result, .error:
                if source == .interface {
                    DictationStartupProbe.shared.begin(trigger: .interface)
                }
                requestDictationCaptureStart(from: source)
            case .clipboardPending(let text):
                commitPendingCopy(text)
            case .starting, .listening:
                requestDictationCaptureStopIfNeeded()
            case .processing:
                break
            }
        }

        func handleHotkeyPressed() {
            let action = hotkeyInteraction.handleKeyDown(for: dictationState)
            if action == .startCapture {
                DictationStartupProbe.shared.begin(trigger: .hotkey)
            }
            performHotkeyAction(action)
        }

        func showTransientPanel() {
            guard let presentationModel else { return }
            shellPresentationController.showTransientPanel(appModel: presentationModel)
            DictationRuntimeProbe.shared.markPanelShown()
            DictationStartupProbe.shared.record(.panelShown)
        }

        func bindState() {
            workflowController.dictationViewModel.$state
                .dropFirst()
                .map { [weak self] state in
                    (state, self?.workflowController.dictationViewModel.captureSessionID)
                }
                .receive(on: DispatchQueue.main)
                .sink { [weak self] state, sessionID in
                    guard let self, sessionID == workflowController.dictationViewModel.captureSessionID else { return }
                    handleDictationStateChange(state)
                }
                .store(in: &cancellables)
        }

        func handleDictationStateChange(_ state: DictationState) {
            handleStateTransitionObservation(for: state)
            handlePanelAndIdleLifecycle(for: state)
            handleResultLifecycle(for: state)
        }

        func handleStateTransitionObservation(for state: DictationState) {
            let previousState = previousDictationState
            previousDictationState = state
            DictationRuntimeProbe.shared.markStateTransition(from: previousState, to: state)
            if state == .idle, previousState != .idle {
                DictationRuntimeProbe.shared.endRun(
                    reason: "state_idle", details: "from=\(stateLabel(previousState))")
            }

            cancelPendingStateTasks()
            updateOnboardingProgress(state: state)
            workflowController.handleCaptureState(state)
        }

        func handlePanelAndIdleLifecycle(for state: DictationState) {
            switch state {
            case .starting, .listening, .error:
                showTransientPanelIfNeeded()
            case .clipboardPending:
                showTransientPanelIfNeeded()
                scheduleClipboardPendingAutoDismiss()
            case .idle:
                guard workflowController.activeRecordingSource == nil else { return }
                scheduleTransientPanelHideIfNeeded()
            case .processing, .result:
                break
            }
        }

        func handleResultLifecycle(for state: DictationState) {
            guard case .result(let text) = state else { return }
            pendingResultWithoutAutomaticCopy = nil

            completionHandlingTask = Task { @MainActor [weak self] in
                guard let self else { return }
                guard !Task.isCancelled, case .result = dictationState else {
                    Self.logger.info(
                        "OutputTrace stage=session_result_mapping_skipped reason=cancelled_or_state_changed currentState=\(self.stateLabel(self.dictationState))"
                    )
                    return
                }
                let outcome = await workflowController.handleCompletedResult(
                    text: text,
                    showTransientPanel: showTransientPanel
                )
                let recoveredTextPreserved =
                    if case .failed(let failure) = outcome {
                        failure.preservesRecoveredTextInClipboard
                    } else {
                        false
                    }
                DictationRuntimeProbe.shared.markResultHandled(
                    clipboardPending: outcome == .clipboardPending || outcome == .clipboardSuperseded
                        || recoveredTextPreserved,
                    textLength: text.count
                )

                guard !Task.isCancelled else {
                    Self.logger.info(
                        "OutputTrace stage=session_result_mapping_skipped reason=task_cancelled outcome=\(outcome.traceLabel)"
                    )
                    return
                }
                guard case .result = dictationState else {
                    Self.logger.info(
                        "OutputTrace stage=session_result_mapping_skipped reason=state_changed currentState=\(self.stateLabel(self.dictationState)) outcome=\(outcome.traceLabel)"
                    )
                    return
                }

                Self.logger.info(
                    "OutputTrace stage=session_result_mapping_apply outcome=\(outcome.traceLabel) recoveredTextPreserved=\(recoveredTextPreserved) panelVisible=\(self.isPanelVisible)"
                )

                switch outcome {
                case .completed:
                    hidePanel()
                    workflowController.dictationViewModel.send(.resetTapped)
                case .clipboardPending, .clipboardSuperseded:
                    // A later hotkey must not repeat an override the user already replaced.
                    if outcome == .clipboardSuperseded { pendingResultWithoutAutomaticCopy = text }
                    if !isPanelVisible {
                        showTransientPanel()
                    }
                    workflowController.dictationViewModel.send(.clipboardPending(text))
                case .cancelled:
                    hidePanel()
                    if case .result = dictationState {
                        workflowController.dictationViewModel.send(.resetTapped)
                    }
                case .failed(let failure):
                    if failure.preservesRecoveredTextInClipboard {
                        pendingResultWithoutAutomaticCopy = text
                        if !isPanelVisible {
                            showTransientPanel()
                        }
                        workflowController.dictationViewModel.send(.clipboardPending(text))
                    } else {
                        workflowController.dictationViewModel.send(.transcriptionFailed(failure))
                    }
                }
            }
        }

        func cancelPendingStateTasks() {
            completionHandlingTask?.cancel()
            completionHandlingTask = nil
            clipboardPendingDismissTask?.cancel()
            clipboardPendingDismissTask = nil
            shellPresentationController.cancelScheduledPanelHide()
        }

        // A timeout must never replace something the user copied during or after delivery.
        func scheduleClipboardPendingAutoDismiss() {
            clipboardPendingDismissTask?.cancel()
            clipboardPendingDismissTask = Task { @MainActor [weak self] in
                guard let self else { return }
                try? await clipboardPendingAutoDismissSleep(clipboardPendingAutoDismissDelay)
                guard !Task.isCancelled else { return }
                guard case .clipboardPending(let text) = dictationState else { return }
                clipboardPendingDismissTask = nil
                guard resolvePendingResult(text, copyIfNeeded: false) else { return }
                hidePanel()
                workflowController.dictationViewModel.send(.resetTapped)
            }
        }

        func scheduleTransientPanelHideIfNeeded() {
            shellPresentationController.scheduleTransientPanelHideIfNeeded { [weak self] in
                self?.dictationState ?? .idle
            }
        }

        func showTransientPanelIfNeeded() {
            guard !isPanelVisible else { return }
            showTransientPanel()
        }

        func registerHotkeys() {
            hotkeyRegistrar.clearDictationHandlers()
            hotkeyRegistrar.clearMeetingHandlers()
            hotkeyRegistrar.registerDictationKeyDown { [weak self] in
                self?.handleHotkeyPressed()
            }
            hotkeyRegistrar.registerMeetingKeyDown { [weak self] in
                self?.handleMeetingHotkeyPressed()
            }
        }

        func performHotkeyAction(_ action: MacDictationHotkeyInteraction.Action) {
            switch action {
            case .none:
                break
            case .startCapture:
                requestDictationCaptureStart(from: .hotkey)
            case .stopCapture:
                requestDictationCaptureStopIfNeeded()
            }
        }

        func requestDictationCaptureStart(from source: PrimaryActionSource) {
            if isMeetingSessionBusy() {
                return
            }

            if requiresOnboarding && !onboardingStepState.allowsAudioCapture {
                DictationStartupProbe.shared.record(.failed, note: "onboarding_gate")

                presentRequiredPermissionsGateIfNeeded()
                return
            }

            guard hasRequiredPermissions else {
                DictationStartupProbe.shared.record(.failed, note: "permissions_gate")

                presentRequiredPermissionsGateIfNeeded()
                return
            }
            DictationStartupProbe.shared.record(.permissionsVerified)
            DictationRuntimeProbe.shared.endRun(reason: "start_requested_after_previous")
            DictationRuntimeProbe.shared.beginRun(
                trigger: "captureStart",
                source: "MacAppSessionController",
                panelVisible: isPanelVisible
            )
            DictationRuntimeProbe.shared.markCaptureStartRequested()

            switch dictationState {
            case .idle:
                startDictationCapture(from: source)
            case .result, .error:
                workflowController.dictationViewModel.send(.resetTapped)
                startDictationCapture(from: source)
            case .clipboardPending(let text):
                guard resolvePendingResult(text, copyIfNeeded: true) else { return }
                workflowController.dictationViewModel.send(.resetTapped)
                startDictationCapture(from: source)
            case .starting, .listening, .processing:
                break
            }
        }

        func startDictationCapture(from source: PrimaryActionSource) {
            cancelPendingStateTasks()
            pendingResultWithoutAutomaticCopy = nil
            workflowController.startDictationCapture(
                source: source,
                allowCurrentAppTarget: requiresOnboarding && onboardingStepState == .firstSuccess,
                showTransientPanel: { [weak self] in
                    self?.showTransientPanel()
                }
            )
            DictationRuntimeProbe.shared.markAction("startDictationCapture")
        }

        func requestDictationCaptureStopIfNeeded() {
            DictationRuntimeProbe.shared.markCaptureStopRequested()

            guard dictationState.isCaptureInFlight else { return }
            workflowController.stopActiveCapture()
        }

        private func resolvePendingResult(_ text: String, copyIfNeeded: Bool) -> Bool {
            if pendingResultWithoutAutomaticCopy == text {
                workflowController.finalizePendingResultHistory(text)
            } else {
                guard copyIfNeeded, workflowController.copyPendingResultToClipboard(text) else { return false }
            }
            pendingResultWithoutAutomaticCopy = nil
            return true
        }

        func commitPendingCopy(_ text: String) {
            pendingResultWithoutAutomaticCopy = nil
            let copied = workflowController.copyPendingResultToClipboard(text)
            guard copied else {
                return
            }

            hidePanel()
            workflowController.dictationViewModel.send(.resetTapped)
            DictationRuntimeProbe.shared.markPendingCopyCommitted()
        }

        func stateLabel(_ state: DictationState) -> String {
            switch state {
            case .idle:
                return "idle"
            case .starting:
                return "starting"
            case .listening:
                return "listening"
            case .processing:
                return "processing"
            case .result:
                return "result"
            case .clipboardPending:
                return "clipboardPending"
            case .error:
                return "error"
            }
        }

    }
#endif
