#if os(macOS)
    import AppKit
    import Combine
    import Foundation
    import StetVisuals
    import Testing

    @testable import Stet

    @MainActor
    private final class FakePresentationModel: MacAppPresentationModeling {
        private let updatesSubject = PassthroughSubject<Void, Never>()

        var updates: AnyPublisher<Void, Never> {
            updatesSubject.eraseToAnyPublisher()
        }

        var dictationState: DictationState = .idle
        var statusText: String = "Ready"
        var recordingLevel: Double = 0
        var audioFeatures: MacDictationCapsuleVisualSignals = .zero
        var detectedTargetApplication: AppInfo?
        var microphoneAccessNeedsAttention = false
        var microphonePermissionActionTitle: String = "Request Access"
        var autoPasteAccessNeedsAttention = false

        func hidePanel() {}
        func dismissPendingCopy() {}
        func cancelActiveCapture() {}
        func performPrimaryAction() {}
        func requestAutoPasteAccess() {}
        func resolveMicrophoneAccess() {}
        func openAccessibilitySettings() {}
    }

    @MainActor
    @Suite("Mac App Session Controller Action Behavior", .serialized)
    struct MacAppSessionControllerActionTests {
        @Test func microphoneLevelsDoNotPublishAppWideChanges() async throws {
            let subject = SessionFixture()
            subject.workflow.dictationViewModel.startCapture()
            try #require(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .listening })
            try await Task.sleep(for: .milliseconds(30))
            var appWideChanges = 0
            subject.session.onChange = { appWideChanges += 1 }
            await subject.speechService.emitLevel(0.73)
            try #require(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.recordingLevel == 0.73
                })
            try await Task.sleep(for: .milliseconds(30))
            #expect(appWideChanges == 0)
            subject.workflow.dictationViewModel.send(.resetTapped)
            #expect(await TestSupport.eventually { appWideChanges > 0 })
        }

        @Test func hotkeyActionsStartAndStopExactlyOneActiveCapture() async {
            let subject = SessionFixture()

            subject.session.startDictationCapture(from: .hotkey)
            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .listening
                }
            )
            #expect(await subject.speechService.counts().start == 1)

            subject.session.requestDictationCaptureStopIfNeeded()
            #expect(
                await TestSupport.eventuallyAsync {
                    await subject.speechService.counts().stop == 1
                }
            )
        }

        @Test func cancelActiveCaptureHidesPanelAndResetsWorkflowState() {
            let subject = SessionFixture()

            subject.workflow.startDictationCapture(source: .interface) {}

            #expect(subject.workflow.dictationViewModel.state.isCaptureInFlight)
            #expect(subject.workflow.activeRecordingSource == .interface)
            #expect(subject.shell.hidePanelCallCount == 0)

            subject.session.cancelActiveCapture()

            #expect(subject.workflow.activeRecordingSource == nil)
            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(subject.shell.hidePanelCallCount == 1)
            #expect(subject.shell.isPanelVisible == false)
        }

        @Test(arguments: [false, true], [false, true])
        func cancelRestoresAudioOnce(observeStart: Bool, restart: Bool) async throws {
            let clock = TestClock()
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.onboardingCompleted)
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            defaults.set(false, forKey: MacPreferences.interactionSoundsEnabled)
            let subject = SessionFixture(defaults: defaults, clock: clock)
            await subject.speechService.setStartBehavior(.suspended)
            subject.session.handleHotkeyPressed()
            if observeStart {
                await drainMainQueue()
                #expect(subject.session.previousDictationState == .starting)
            }
            subject.session.cancelActiveCapture()
            let first = try #require(subject.workflow.mediaResumeTask)
            await drainMainQueue()
            #expect(subject.session.previousDictationState == .idle)
            #expect(subject.workflow.mediaResumeTask == first)
            #expect(await clock.nextSleep() == .seconds(1))
            if restart {
                await clock.advance(by: .milliseconds(999))
                subject.session.performPrimaryAction()
                #expect(subject.session.dictationState == .starting)
                #expect(first.isCancelled)
                await clock.advance(by: .milliseconds(1))
                await first.value
                #expect(subject.media.resumeCallCount == 0)
                #expect(subject.mute.restoreCallCount == 0)
                subject.session.cancelActiveCapture()
                #expect(await clock.nextSleep() == .seconds(1))
            }
            let last = try #require(subject.workflow.mediaResumeTask)
            await drainMainQueue()
            await clock.advance(by: .seconds(1))
            await last.value
            #expect(subject.workflow.mediaResumeTask == nil)
            #expect(subject.media.pauseCallCount == (restart ? 2 : 1))
            #expect(subject.media.resumeCallCount == 1)
            #expect(subject.mute.activateCallCount == 1)
            #expect(subject.mute.restoreCallCount == 1)
        }

        private func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        @Test func cancelDuringProcessingDoesNotPasteLateTranscript() async {
            let subject = SessionFixture()
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            await subject.speechService.setStopBehavior(.suspended)
            await subject.speechService.setCancelFailsPendingStop(false)

            subject.session.startDictationCapture(from: .interface)
            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .listening
                }
            )

            subject.session.requestDictationCaptureStopIfNeeded()
            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .processing
                }
            )
            #expect(
                await TestSupport.eventuallyAsync {
                    await subject.speechService.counts().stop == 1
                }
            )

            subject.session.cancelActiveCapture()
            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(
                await TestSupport.eventuallyAsync {
                    await subject.speechService.counts().cancel == 1
                }
            )

            await subject.speechService.finishStop(with: "late transcript")
            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .idle
                }
            )
            try? await Task.sleep(for: .milliseconds(80))

            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(subject.textInjectionService.pasteTargets.isEmpty)
            #expect(subject.clipboardService.copiedTexts.isEmpty)
        }

        @Test func dismissPendingCopyHidesPanelAndResetsClipboardPendingState() async {
            let subject = SessionFixture()

            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .clipboardPending("needs copy")
                })
            #expect(subject.shell.hidePanelCallCount == 0)

            subject.session.dismissPendingCopy()

            #expect(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .idle })
            #expect(subject.shell.hidePanelCallCount == 1)
            #expect(subject.shell.isPanelVisible == false)
        }

        @Test func autoDismissPreservesNewerClipboardContents() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(100)
            subject.textInjectionService.pasteOutcome = .verificationFailed
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("transcript A"))
            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)
            subject.clipboardService.copy("new clipboard B", transient: false)
            let writesBeforeDismiss = subject.clipboardService.copiedTexts

            await clock.advance(by: delay - .milliseconds(1))
            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("transcript A"))
            await clock.advance(by: .milliseconds(1))
            await pendingDismiss.value
            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(subject.clipboardService.copiedTexts == writesBeforeDismiss)
        }

        @Test func hotkeyCopyFailureKeepsPendingTranscriptAndDoesNotStartCapture() async {
            let subject = SessionFixture()
            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))
            subject.clipboardService.shouldFailCopy = true

            subject.session.handleHotkeyPressed()

            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("needs copy"))
            #expect(await subject.speechService.counts().start == 0)
            subject.session.cancelActiveCapture()
        }

        @Test(arguments: [false, true])
        func userCopyDuringFailedVerificationRequiresExplicitCopy(explicitCopy: Bool) async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let gate = TestSuspensionGate()
            subject.textInjectionService.pasteGate = gate
            subject.textInjectionService.pasteOutcome = .verificationFailed
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("A"))
            try #require(await TestSupport.eventuallyAsync { await gate.hasWaiter })
            subject.clipboardService.copy("U")
            await gate.open()
            _ = await clock.nextSleep()
            #expect(subject.session.dictationState == .clipboardPending("A"))
            #expect(subject.clipboardService.copiedTexts == ["A", "U"])
            if explicitCopy {
                subject.session.performPrimaryAction()
                #expect(subject.clipboardService.copiedTexts == ["A", "U", "A"])
            } else {
                subject.session.handleHotkeyPressed()
                #expect(subject.session.dictationState == .starting)
                #expect(subject.clipboardService.copiedTexts == ["A", "U"])
                subject.session.cancelActiveCapture()
            }
        }

        @Test func hotkeyPreservesNewerClipboardAndCancelsOldTimeout() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(100)
            // This action starts from an already-delivered pending result.
            // Output failure mapping is covered by verificationFailureFallsBackToClipboardPendingSurface.
            subject.clipboardService.copy("transcript A", transient: false)
            subject.session.pendingResultWithoutAutomaticCopy = "transcript A"
            subject.workflow.dictationViewModel.send(.clipboardPending("transcript A"))
            #expect(await clock.nextSleep() == .milliseconds(100))
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)
            defer { pendingDismiss.cancel() }
            subject.clipboardService.copy("new clipboard B", transient: false)
            let writesBeforeRestart = subject.clipboardService.copiedTexts

            subject.session.handleHotkeyPressed()
            #expect(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .listening })
            try #require(pendingDismiss.isCancelled)
            await pendingDismiss.value
            #expect(subject.session.clipboardPendingDismissTask == nil)

            #expect(subject.clipboardService.copiedTexts == writesBeforeRestart)
            #expect(subject.workflow.dictationViewModel.state == .listening)
            #expect(subject.shell.isPanelVisible)
            #expect(await subject.speechService.counts().start == 1)
            #expect(subject.textInjectionService.pasteTargets.isEmpty)
            subject.session.cancelActiveCapture()
        }

        @Test func hotkeyCopiesUndeliveredTextBeforeStartingCapture() async {
            let subject = SessionFixture()
            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))

            subject.session.handleHotkeyPressed()

            #expect(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .listening })
            #expect(subject.clipboardService.copiedTexts == ["needs copy"])
            #expect(await subject.speechService.counts().start == 1)
            subject.session.cancelActiveCapture()
        }

        @Test func explicitCopyFailureAfterFallbackPreventsAutoDismiss() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(100)
            subject.textInjectionService.pasteOutcome = .verificationFailed
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("transcript A"))
            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)
            subject.clipboardService.shouldFailCopy = true

            subject.session.performPrimaryAction()
            await clock.advance(by: delay)
            await pendingDismiss.value
            #expect(subject.session.clipboardPendingDismissTask == nil)

            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("transcript A"))
            #expect(subject.shell.isPanelVisible)
            #expect(subject.clipboardService.copiedTexts == ["transcript A", "transcript A", "transcript A"])
        }

        @Test func clipboardPendingPanelAutoDismissesAfterDelay() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(300)

            subject.textInjectionService.pasteOutcome = .verificationFailed
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("needs copy"))

            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)
            #expect(subject.shell.isPanelVisible)
            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("needs copy"))

            await clock.advance(by: delay - .milliseconds(1))
            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("needs copy"))
            await clock.advance(by: .milliseconds(1))
            await pendingDismiss.value
            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(subject.shell.hidePanelCallCount == 1)
            #expect(subject.shell.isPanelVisible == false)
            #expect(subject.clipboardService.copiedTexts == ["needs copy", "needs copy"])
        }

        @Test func confirmingPendingCopyCancelsAutoDismiss() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(100)
            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))
            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)

            subject.session.performPrimaryAction()
            // The reset is observed asynchronously by the state subscription.
            await pendingDismiss.value
            #expect(pendingDismiss.isCancelled)
            await clock.advance(by: delay)

            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(subject.clipboardService.copiedTexts == ["needs copy"])
            #expect(subject.shell.hidePanelCallCount == 1)
        }

        @Test func startingCaptureCancelsPendingAutoDismiss() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(100)
            subject.workflow.dictationViewModel.send(.clipboardPending("previous"))
            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)

            subject.workflow.dictationViewModel.send(.resetTapped)
            subject.session.startDictationCapture(from: .hotkey)
            #expect(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .listening })
            try #require(pendingDismiss.isCancelled)
            await pendingDismiss.value
            await clock.advance(by: delay)

            #expect(subject.workflow.dictationViewModel.state == .listening)
            #expect(subject.clipboardService.copiedTexts.isEmpty)
            #expect(subject.shell.isPanelVisible)
            subject.session.cancelActiveCapture()
        }

        @Test func uncopiedPendingResultDoesNotAutoDismissOrCopy() async throws {
            let clock = TestClock()
            let subject = SessionFixture(clock: clock)
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.session.clipboardPendingAutoDismissDelay = .milliseconds(50)
            subject.clipboardService.shouldFailCopy = true
            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))

            let delay = await clock.nextSleep()
            #expect(delay == subject.session.clipboardPendingAutoDismissDelay)
            let pendingDismiss = try #require(subject.session.clipboardPendingDismissTask)
            await clock.advance(by: delay)
            await pendingDismiss.value
            #expect(subject.session.clipboardPendingDismissTask == nil)
            #expect(subject.clipboardService.copiedTexts.isEmpty)
            #expect(subject.workflow.dictationViewModel.state == .clipboardPending("needs copy"))
            #expect(subject.shell.isPanelVisible)
            #expect(subject.shell.hidePanelCallCount == 0)
        }

        @Test func startCaptureShowsTransientPanelOnlyOnceAcrossStartingAndListening() async {
            let subject = SessionFixture()
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)

            subject.workflow.startDictationCapture(source: .interface) {
                subject.shell.showTransientPanel(appModel: presentationModel)
            }

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .listening
                })
            #expect(
                await TestSupport.eventually {
                    subject.shell.showTransientPanelCallCount == 1
                })
            #expect(subject.shell.isPanelVisible)
        }

        @Test func pendingCopyFailureKeepsPanelVisibleAndPreservesTranscript() async {
            let subject = SessionFixture()
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.workflow.dictationViewModel.send(.clipboardPending("needs copy"))
            subject.shell.showTransientPanel(appModel: presentationModel)
            subject.clipboardService.shouldFailCopy = true

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .clipboardPending("needs copy")
                })
            #expect(subject.shell.isPanelVisible)

            subject.session.performPrimaryAction()

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .clipboardPending("needs copy")
                })
            #expect(subject.shell.hidePanelCallCount == 0)
            #expect(subject.shell.isPanelVisible)
        }

        @Test func verificationFailureFallsBackToClipboardPendingSurface() async {
            let subject = SessionFixture()
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.textInjectionService.pasteOutcome = .verificationFailed

            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("transcript"))

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .clipboardPending("transcript")
                })
            #expect(subject.clipboardService.copiedTexts == ["transcript", "transcript"])
            #expect(subject.shell.isPanelVisible)
        }

        @Test(arguments: [
            TextInjectionOutcome.eventPostedVerificationUnavailableInTextInput,
            .verificationFailed, .eventPostedVerificationUnavailable,
        ])
        func vsCodeCompletesWithoutClipboardPendingSurface(outcome: TextInjectionOutcome) async {
            let subject = SessionFixture(bundleID: "com.microsoft.VSCode")
            subject.textInjectionService.pasteOutcome = outcome
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("transcript"))

            #expect(await TestSupport.eventually { subject.workflow.dictationViewModel.state == .idle })
            #expect(subject.clipboardService.copiedTexts == ["transcript"])
            #expect(!subject.textInjectionService.didRequestAccessIfNeeded)
            #expect(!subject.shell.isPanelVisible)
            #expect(subject.shell.showTransientPanelCallCount == 0)
        }

        @Test func nonProfiledGenericVerificationUnavailableStillShowsClipboardPendingSurface() async {
            let subject = SessionFixture(bundleID: "com.apple.TextEdit")
            subject.textInjectionService.pasteOutcome = .eventPostedVerificationUnavailable
            let presentationModel = FakePresentationModel()
            subject.session.activate(presentationModel: presentationModel, showInDock: false)
            subject.workflow.dictationViewModel.send(.transcriptionSucceeded("transcript"))

            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .clipboardPending("transcript")
                })
            #expect(subject.clipboardService.copiedTexts == ["transcript", "transcript"])
            #expect(!subject.textInjectionService.didRequestAccessIfNeeded)
            #expect(subject.shell.isPanelVisible)
        }

        @Test func meetingSessionBlocksDictationCaptureStart() async {
            let subject = SessionFixture()
            var meetingToggleCount = 0
            subject.session.isMeetingSessionBusy = { true }
            subject.session.onMeetingHotkey = { meetingToggleCount += 1 }

            subject.session.requestDictationCaptureStart(from: .hotkey)

            #expect(subject.workflow.dictationViewModel.state == .idle)
            #expect(await subject.speechService.counts().start == 0)
            #expect(meetingToggleCount == 0)
        }

        @Test func dictationCaptureBlocksMeetingHotkey() async {
            let subject = SessionFixture()
            var meetingToggleCount = 0
            subject.session.onMeetingHotkey = { meetingToggleCount += 1 }

            subject.session.startDictationCapture(from: .hotkey)
            #expect(
                await TestSupport.eventually {
                    subject.workflow.dictationViewModel.state == .listening
                }
            )

            subject.session.handleMeetingHotkeyPressed()

            #expect(meetingToggleCount == 0)
            #expect(subject.session.isDictationBlockingMeeting)
        }
    }

#endif
