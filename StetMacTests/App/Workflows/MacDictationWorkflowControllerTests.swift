#if os(macOS)
    import AppKit
    import Foundation
    import StetCore
    import Testing

    @testable import Stet

    @MainActor
    private final class TestInteractionSoundPlayer: InteractionSoundPlaying {
        private(set) var startPromptCallCount = 0
        private(set) var finishCallCount = 0
        private(set) var previewCallCount = 0
        var waitForPromptCompletion = false
        private var promptContinuation: CheckedContinuation<Void, Never>?
        private var shouldFinishPendingPrompt = false

        func playStartPrompt(preset _: InteractionSoundPreset) async {
            startPromptCallCount += 1
            guard waitForPromptCompletion else { return }

            if shouldFinishPendingPrompt {
                shouldFinishPendingPrompt = false
                return
            }

            await withCheckedContinuation { continuation in
                promptContinuation = continuation
            }
        }

        func playFinish(preset _: InteractionSoundPreset) {
            finishCallCount += 1
        }

        func playPreview(preset _: InteractionSoundPreset) {
            previewCallCount += 1
        }

        func finishPrompt() {
            if let promptContinuation {
                self.promptContinuation = nil
                promptContinuation.resume()
            } else {
                shouldFinishPendingPrompt = true
            }
        }
    }

    @MainActor
    @Suite("Mac Dictation Workflow Controller", .serialized)
    struct MacDictationWorkflowControllerTests {

        private func makeController(
            defaults: UserDefaults? = nil,
            speechService: ControllableSpeechService? = nil,
            textInjectionService: TestTextInjectionService? = nil,
            mediaPlaybackController: TestMediaPlaybackController? = nil,
            systemAudioMuting: TestSystemAudioMuting? = nil,
            notificationCenter: NotificationCenter = .default,
            interactionSoundPlayer: TestInteractionSoundPlayer? = nil,
            frontmostBundleIdentifier: String? = nil,
            mediaResumeDelay: Duration = .zero,
            mediaResumeSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) -> (
            controller: MacDictationWorkflowController,
            viewModel: DictationViewModel,
            clipboard: TestClipboardService,
            textInjectionService: TestTextInjectionService,
            mediaPlaybackController: TestMediaPlaybackController,
            systemAudioMuting: TestSystemAudioMuting?,
            interactionSoundPlayer: TestInteractionSoundPlayer
        ) {
            let defaults = defaults ?? TestSupport.makeUserDefaults()
            let speechService = speechService ?? ControllableSpeechService()
            let textInjectionService = textInjectionService ?? TestTextInjectionService()
            let mediaPlaybackController = mediaPlaybackController ?? TestMediaPlaybackController()
            let systemAudioMuting = systemAudioMuting
            let interactionSoundPlayer = interactionSoundPlayer ?? TestInteractionSoundPlayer()
            if defaults.object(forKey: MacPreferences.interactionSoundsEnabled) == nil {
                defaults.set(false, forKey: MacPreferences.interactionSoundsEnabled)
            }
            let settingsStore = DictationSettingsStore(
                defaults: defaults,
                secretStore: TestSecretStore()
            )
            let viewModel = DictationViewModel(
                session: DictationSession(
                    speechService: speechService
                ))
            let clipboard = TestClipboardService()
            let captureCoordinator = MacDictationCaptureCoordinator(
                clipboardService: clipboard,
                textInjectionService: textInjectionService,
                pasteboard: clipboard.pasteboard,
                frontmostBundleIdentifierProvider: { frontmostBundleIdentifier }
            )

            let controller = MacDictationWorkflowController(
                dictationViewModel: viewModel,
                captureCoordinator: captureCoordinator,
                mediaPlaybackController: mediaPlaybackController,
                systemAudioMuting: systemAudioMuting,
                settingsStore: settingsStore,
                interactionSoundPlayer: interactionSoundPlayer,
                notificationCenter: notificationCenter,
                mediaResumeDelay: mediaResumeDelay,
                mediaResumeSleep: mediaResumeSleep
            )

            return (
                controller: controller,
                viewModel: viewModel,
                clipboard: clipboard,
                textInjectionService: textInjectionService,
                mediaPlaybackController: mediaPlaybackController,
                systemAudioMuting: systemAudioMuting,
                interactionSoundPlayer: interactionSoundPlayer
            )
        }

        @Test func startDictationCaptureShowsPanelAndStartsListening() async {
            let subject = makeController()
            var showPanelCount = 0

            subject.controller.startDictationCapture(source: .interface) {
                showPanelCount += 1
            }

            #expect(showPanelCount == 1)
            #expect(subject.viewModel.state.isCaptureInFlight)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })
            #expect(subject.controller.statusText == "Listening...")

            guard case .interface? = subject.controller.activeRecordingSource else {
                Issue.record("Expected interface recording source")
                return
            }

            subject.viewModel.send(.resetTapped)
        }

        @Test func processingStatusTextAlwaysReflectsRewrite() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(DictationProvider.groq.rawValue, forKey: MacPreferences.transcriptionProvider)
            let subject = makeController(defaults: defaults)

            #expect(subject.controller.processingStatusText == "Transcribing with Groq and rewriting...")
        }

        @Test func stateTransitionsPauseAndResumeMediaWhenConfigured() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let subject = makeController(
                defaults: defaults,
                speechService: speechService
            )

            subject.controller.startDictationCapture(source: .hotkey) {}
            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)

            #expect(
                await TestSupport.eventually {
                    subject.mediaPlaybackController.resumeCallCount == 1
                })
            #expect(subject.controller.activeRecordingSource == nil)

            subject.viewModel.send(.resetTapped)
        }

        @Test(arguments: [false, true])
        func systemAudioMuteActivatesBeforeCaptureAndRestoresAfterStop(interactionSoundsEnabled: Bool) async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            defaults.set(interactionSoundsEnabled, forKey: MacPreferences.interactionSoundsEnabled)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let systemAudioMuting = TestSystemAudioMuting()
            let subject = makeController(
                defaults: defaults,
                speechService: speechService,
                systemAudioMuting: systemAudioMuting
            )

            var stateAtMuteActivation: DictationState?
            systemAudioMuting.onActivate = { [viewModel = subject.viewModel] in
                stateAtMuteActivation = viewModel.state
            }

            subject.controller.startDictationCapture(source: .hotkey) {}
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })
            subject.controller.handleCaptureState(.listening)
            #expect(stateAtMuteActivation == .idle)
            #expect(systemAudioMuting.activateCallCount == 1)

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)

            #expect(
                await TestSupport.eventually {
                    systemAudioMuting.restoreCallCount == 1
                })

            subject.viewModel.send(.resetTapped)
        }

        @Test func failedMuteStillReleasesMediaPauseOnCurrentIdle() async throws {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let mute = TestSystemAudioMuting()
            mute.canMute = false
            let subject = makeController(defaults: defaults, systemAudioMuting: mute)
            subject.controller.startDictationCapture(source: .interface) {}
            subject.viewModel.send(.resetTapped)
            subject.controller.handleCaptureState(.idle)
            let task = try #require(subject.controller.mediaResumeTask)
            await task.value
            #expect(mute.activateCallCount == 1)
            #expect(mute.restoreCallCount == 0)
            #expect(subject.mediaPlaybackController.resumeCallCount == 1)
            subject.controller.handleCaptureState(.idle)
            #expect(subject.controller.mediaResumeTask == nil)
        }

        @Test func applicationTerminationRestoresMuteBeforeNotificationReturns() {
            let notifications = NotificationCenter()
            let muting = TestSystemAudioMuting()
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let subject = makeController(
                defaults: defaults, systemAudioMuting: muting, notificationCenter: notifications)
            subject.controller.startDictationCapture(source: .interface) {}

            notifications.post(name: NSApplication.willTerminateNotification, object: nil)

            // Process exit cannot wait for a Task scheduled by deinit.
            #expect(muting.restoreCallCount == 1)
            #expect(subject.mediaPlaybackController.resumeCallCount == 1)
            subject.controller.cancelActiveCapture()
            #expect(subject.controller.mediaResumeTask == nil)
        }

        @Test func completedDictationUsesCaptureCoordinatorPath() async {
            let textInjectionService = TestTextInjectionService()
            textInjectionService.pasteResult = true
            let subject = makeController(textInjectionService: textInjectionService)
            var showPanelCount = 0

            let outcome = await subject.controller.handleCompletedResult(
                text: "hello"
            ) {
                showPanelCount += 1
            }

            #expect(outcome == .completed)
            #expect(subject.clipboard.copiedTexts == ["hello"])
            #expect(subject.textInjectionService.pasteTargets.count == 1)
            #expect(subject.interactionSoundPlayer.finishCallCount == 0)
            #expect(showPanelCount == 0)
        }

        @Test func verificationUnavailableFallsBackToClipboardWithDistinctFailure() async {
            let textInjectionService = TestTextInjectionService()
            textInjectionService.pasteOutcome = .eventPostedVerificationUnavailable
            let subject = makeController(textInjectionService: textInjectionService)
            var showPanelCount = 0

            let outcome = await subject.controller.handleCompletedResult(
                text: "hello"
            ) {
                showPanelCount += 1
            }

            #expect(outcome == .failed(.pasteVerificationUnavailable))
            #expect(subject.clipboard.copiedTexts == ["hello", "hello"])
            #expect(subject.textInjectionService.pasteTargets.count == 1)
            #expect(subject.textInjectionService.didRequestAccessIfNeeded == false)
            #expect(showPanelCount == 0)
        }

        @Test func emptyCompletionTextReturnsEmptyTranscriptionFailure() async {
            let subject = makeController()
            var showPanelCount = 0

            let outcome = await subject.controller.handleCompletedResult(
                text: "  \n "
            ) {
                showPanelCount += 1
            }

            #expect(outcome == .failed(.emptyTranscription))
            #expect(subject.clipboard.copiedTexts.isEmpty)
            #expect(subject.textInjectionService.pasteTargets.isEmpty)
            #expect(subject.textInjectionService.replacementTexts.isEmpty)
            #expect(showPanelCount == 0)
        }

        @Test func startCaptureKeepsHotkeySource() {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let subject = makeController(defaults: defaults)

            subject.controller.startDictationCapture(source: .hotkey) {}

            #expect(subject.controller.activeRecordingSource == .hotkey)
        }

        @Test func stopCaptureClearsHotkeySource() {
            let subject = makeController()
            subject.controller.startDictationCapture(source: .hotkey) {}
            subject.controller.stopActiveCapture()

            #expect(subject.controller.activeRecordingSource == nil)
        }

        @Test func copyPendingResultToClipboardForwardsText() {
            let subject = makeController()

            let success = subject.controller.copyPendingResultToClipboard("needs-review")

            #expect(success)
            #expect(subject.clipboard.copiedTexts == ["needs-review"])
        }

        @Test func copyPendingResultToClipboardReturnsFailureWhenClipboardWriteFails() {
            let subject = makeController()
            subject.clipboard.shouldFailCopy = true

            let success = subject.controller.copyPendingResultToClipboard("needs-review")

            #expect(!success)
            #expect(subject.clipboard.copiedTexts == ["needs-review"])
        }

        @Test func statusTextReflectsDictationStateTransitions() async {
            let subject = makeController()

            #expect(subject.controller.statusText == "Ready")

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(subject.controller.statusText == "Starting microphone...")
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })
            #expect(subject.controller.statusText == "Listening...")

            subject.viewModel.send(.stopTapped)
            #expect(subject.controller.statusText == "Processing...")

            subject.viewModel.send(.transcriptionSucceeded("hello"))
            #expect(subject.controller.statusText == "Transcription complete")

            subject.viewModel.send(.clipboardPending("hello"))
            #expect(subject.controller.statusText == "Copy to clipboard")

            subject.viewModel.send(.transcriptionFailed(.network(code: .notConnectedToInternet, message: "Offline")))
            #expect(subject.controller.statusText == "Network problem")
        }

        @Test func listeningToProcessingTransitionResumesPlaybackImmediately() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let subject = makeController(
                defaults: defaults,
                speechService: speechService
            )

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)

            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(
                await TestSupport.eventually {
                    subject.mediaPlaybackController.resumeCallCount == 1
                })
        }

        @Test func processingToResultTransitionDoesNotResumePlaybackAgain() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let subject = makeController(
                defaults: defaults,
                speechService: speechService
            )

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)
            #expect(
                await TestSupport.eventually {
                    subject.mediaPlaybackController.resumeCallCount == 1
                })

            subject.viewModel.send(.transcriptionSucceeded("done"))
            subject.controller.handleCaptureState(.result("done"))

            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(subject.mediaPlaybackController.resumeCallCount == 1)
        }

        @Test func listeningToProcessingTransitionDefersResumeUntilConfiguredDelayElapses() async throws {
            let clock = TestClock()
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let subject = makeController(
                defaults: defaults,
                speechService: speechService,
                mediaResumeDelay: .milliseconds(120),
                mediaResumeSleep: { try await clock.sleep(for: $0) }
            )

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)

            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(subject.mediaPlaybackController.resumeCallCount == 0)
            let resumeTask = try #require(subject.controller.mediaResumeTask)
            #expect(await clock.nextSleep() == .milliseconds(120))
            await clock.advance(by: .milliseconds(119))
            #expect(subject.mediaPlaybackController.resumeCallCount == 0)
            await clock.advance(by: .milliseconds(1))
            await resumeTask.value
            #expect(subject.mediaPlaybackController.resumeCallCount == 1)
            await speechService.setStopBehavior(.immediate("done"))
            subject.controller.cancelActiveCapture()
            await speechService.cancelRecording()
        }

        @Test func processingToResultTransitionDoesNotCancelDeferredResume() async throws {
            let clock = TestClock()
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let subject = makeController(
                defaults: defaults,
                speechService: speechService,
                mediaResumeDelay: .milliseconds(120),
                mediaResumeSleep: { try await clock.sleep(for: $0) }
            )

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.viewModel.send(.stopTapped)
            subject.controller.handleCaptureState(.processing)

            let resumeTask = try #require(subject.controller.mediaResumeTask)
            #expect(await clock.nextSleep() == .milliseconds(120))
            await clock.advance(by: .milliseconds(119))
            subject.viewModel.send(.transcriptionSucceeded("done"))
            subject.controller.handleCaptureState(.result("done"))
            #expect(subject.controller.mediaResumeTask == resumeTask)
            #expect(subject.mediaPlaybackController.resumeCallCount == 0)
            #expect(subject.mediaPlaybackController.resumeCallCount == 0)
            await clock.advance(by: .milliseconds(1))
            await resumeTask.value
            #expect(subject.mediaPlaybackController.resumeCallCount == 1)
            await speechService.setStopBehavior(.immediate("done"))
            subject.controller.cancelActiveCapture()
            await speechService.cancelRecording()
        }

        @Test func finishSoundDoesNotPlayWhenCaptureStops() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let speechService = ControllableSpeechService()
            await speechService.setStopBehavior(.suspended)
            let interactionSoundPlayer = TestInteractionSoundPlayer()
            let subject = makeController(
                defaults: defaults,
                speechService: speechService,
                interactionSoundPlayer: interactionSoundPlayer
            )

            subject.controller.startDictationCapture(source: .interface) {}
            #expect(await TestSupport.eventually { subject.viewModel.state == .listening })

            subject.controller.stopActiveCapture()

            #expect(await TestSupport.eventually { subject.viewModel.state == .processing })
            #expect(subject.interactionSoundPlayer.finishCallCount == 0)

            subject.viewModel.send(.resetTapped)
        }

        @Test func finishSoundPlaysAfterSuccessfulTextDelivery() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let textInjectionService = TestTextInjectionService()
            textInjectionService.pasteResult = true
            let interactionSoundPlayer = TestInteractionSoundPlayer()
            let subject = makeController(
                defaults: defaults,
                textInjectionService: textInjectionService,
                interactionSoundPlayer: interactionSoundPlayer
            )

            let outcome = await subject.controller.handleCompletedResult(text: "hello") {}
            #expect(outcome == .completed)
            #expect(subject.interactionSoundPlayer.finishCallCount == 1)
        }

        @Test func finishSoundDoesNotPlayWhenTextDeliveryFails() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let textInjectionService = TestTextInjectionService()
            textInjectionService.pasteOutcome = .eventPostedVerificationUnavailable
            let interactionSoundPlayer = TestInteractionSoundPlayer()
            let subject = makeController(
                defaults: defaults,
                textInjectionService: textInjectionService,
                interactionSoundPlayer: interactionSoundPlayer
            )

            let outcome = await subject.controller.handleCompletedResult(text: "hello") {}
            #expect(outcome == .failed(.pasteVerificationUnavailable))
            #expect(subject.interactionSoundPlayer.finishCallCount == 0)
        }

        @Test func finishSoundDoesNotPlayForEmptyTranscription() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let interactionSoundPlayer = TestInteractionSoundPlayer()
            let subject = makeController(
                defaults: defaults,
                interactionSoundPlayer: interactionSoundPlayer
            )

            let outcome = await subject.controller.handleCompletedResult(text: "  \n ") {}
            #expect(outcome == .failed(.emptyTranscription))
            #expect(subject.interactionSoundPlayer.finishCallCount == 0)
        }

        @Test func promptPlaybackRunsInParallelWithWarmupAndDelaysListeningUntilCompletion() async {
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.pauseMediaDuringDictation)
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let speechService = ControllableSpeechService()
            await speechService.setActivationBehavior(.suspended)
            let interactionSoundPlayer = TestInteractionSoundPlayer()
            interactionSoundPlayer.waitForPromptCompletion = true
            let subject = makeController(
                defaults: defaults,
                speechService: speechService,
                interactionSoundPlayer: interactionSoundPlayer
            )

            subject.controller.startDictationCapture(source: .hotkey) {}

            #expect(subject.mediaPlaybackController.pauseCallCount == 1)
            #expect(
                await TestSupport.eventually(timeout: .seconds(3)) {
                    subject.viewModel.state == .starting && subject.viewModel.recordingLevel > 0
                })
            #expect(subject.controller.statusText == "Listening...")
            #expect(await speechService.counts().activate == 0)

            interactionSoundPlayer.finishPrompt()
            #expect(
                await TestSupport.eventuallyAsync(timeout: .seconds(3)) { await speechService.counts().activate == 1 })
            #expect(subject.viewModel.state == .starting)

            await speechService.allowActivation()
            #expect(await TestSupport.eventually(timeout: .seconds(3)) { subject.viewModel.state == .listening })
        }

        @Test(arguments: [false, true])
        func frozenPromptFinishesAtDeadlineOrCancellation(cancel: Bool) async throws {
            let promptClock = TestClock()
            let fallbackClock = TestClock()
            let defaults = TestSupport.makeUserDefaults()
            defaults.set(true, forKey: MacPreferences.interactionSoundsEnabled)
            let speech = ControllableSpeechService()
            let session = DictationSession(
                speechService: speech, fallbackSleep: { try await fallbackClock.sleep(for: $0) })
            var finish: (@MainActor () -> Void)?
            var stops = 0
            let player = InteractionSoundPlayer { _, completion in
                finish = completion
                return { stops += 1 }
            }
            let clipboard = TestClipboardService()
            let controller = MacDictationWorkflowController(
                dictationViewModel: DictationViewModel(session: session),
                captureCoordinator: MacDictationCaptureCoordinator(
                    clipboardService: clipboard, textInjectionService: TestTextInjectionService(),
                    pasteboard: clipboard.pasteboard),
                mediaPlaybackController: TestMediaPlaybackController(),
                settingsStore: DictationSettingsStore(defaults: defaults, secretStore: TestSecretStore()),
                interactionSoundPlayer: player,
                startPromptSleep: { try await promptClock.sleep(for: $0) })

            controller.startDictationCapture(source: .interface) {}
            #expect(await promptClock.nextSleep() == .milliseconds(350))
            #expect(await fallbackClock.nextSleep() == .seconds(1))
            try #require(await TestSupport.eventually { finish != nil })
            let lateFinish = try #require(finish)
            await promptClock.advance(by: .milliseconds(349))
            #expect(await speech.counts().activate == 0)
            #expect(session.state == .starting)
            if cancel {
                controller.cancelActiveCapture()
            } else {
                await promptClock.advance(by: .milliseconds(1))
            }
            try #require(await TestSupport.eventually { stops == 1 })
            try #require(await TestSupport.eventually { session.state == (cancel ? .idle : .listening) })
            #expect(await speech.counts().activate == (cancel ? 0 : 1))
            lateFinish()
            lateFinish()
            await fallbackClock.advance(by: .seconds(1))
            #expect(await speech.counts().activate == (cancel ? 0 : 1))
            #expect(stops == 1)
            if !cancel { controller.cancelActiveCapture() }
        }
    }
#endif
