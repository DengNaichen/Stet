#if os(macOS)
    import AppKit
    import StetCore
    import Foundation

    @MainActor
    final class MacDictationWorkflowController {
        enum PrimaryActionSource {
            case interface
            case hotkey
        }

        typealias CompletionOutcome = MacDictationCaptureCoordinator.CompletionOutcome

        let dictationViewModel: DictationViewModel

        private let captureCoordinator: MacDictationCaptureCoordinator
        private let mediaPlaybackController: any MediaPlaybackControlling
        private let systemAudioMuting: (any SystemAudioMuting)?
        private let settingsStore: DictationSettingsStore
        private let interactionSoundPlayer: any InteractionSoundPlaying
        private let mediaResumeDelay: Duration
        private let mediaResumeSleep: @Sendable (Duration) async throws -> Void
        private let startPromptSleep: @Sendable (Duration) async throws -> Void

        private var lastTargetApplication: NSRunningApplication?
        private var lastTargetBundleID: String?
        private var lastTargetAppName: String?
        private(set) var activeRecordingSource: PrimaryActionSource?
        private(set) var mediaResumeTask: Task<Void, Never>?
        private var ownsSystemMute = false
        private var requestedMediaPause = false
        private var startActivationTask: Task<Void, Never>?
        private var sessionStartDate: Date?
        private var pendingSessionDuration: TimeInterval?
        private let statsModel: DictationStatsModel?
        private let notificationCenter: NotificationCenter
        private var terminationObserver: NSObjectProtocol?

        init(
            dictationViewModel: DictationViewModel,
            captureCoordinator: MacDictationCaptureCoordinator,
            mediaPlaybackController: any MediaPlaybackControlling,
            systemAudioMuting: (any SystemAudioMuting)? = nil,
            settingsStore: DictationSettingsStore,
            interactionSoundPlayer: any InteractionSoundPlaying,
            statsModel: DictationStatsModel? = nil,
            notificationCenter: NotificationCenter = .default,
            mediaResumeDelay: Duration = .seconds(1),
            startPromptSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
            mediaResumeSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) {
            self.dictationViewModel = dictationViewModel
            self.captureCoordinator = captureCoordinator
            self.mediaPlaybackController = mediaPlaybackController
            self.systemAudioMuting = systemAudioMuting
            self.settingsStore = settingsStore
            self.interactionSoundPlayer = interactionSoundPlayer
            self.statsModel = statsModel
            self.mediaResumeDelay = mediaResumeDelay
            self.mediaResumeSleep = mediaResumeSleep
            self.startPromptSleep = startPromptSleep
            self.notificationCenter = notificationCenter
            terminationObserver = notificationCenter.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.restoreBackgroundAudio()
                }
            }
        }

        isolated deinit {
            if let terminationObserver { notificationCenter.removeObserver(terminationObserver) }
            mediaResumeTask?.cancel()
            startActivationTask?.cancel()
            restoreBackgroundAudio()
        }

        var statusText: String {
            switch dictationViewModel.state {
            case .idle:
                return "Ready"
            case .starting:
                if dictationViewModel.recordingLevel > 0 {
                    return "Listening..."
                }
                return "Starting microphone..."
            case .listening:
                return "Listening..."
            case .processing:
                return "Processing..."
            case .result:
                return "Transcription complete"
            case .clipboardPending:
                return "Copy to clipboard"
            case .error(let failure):
                return failure.statusText
            }
        }

        var processingStatusText: String {
            let providerName = settingsSnapshot.provider.displayName
            return "Transcribing with \(providerName) and rewriting..."
        }

        func startDictationCapture(
            source: PrimaryActionSource,
            allowCurrentAppTarget: Bool = false,
            showTransientPanel: @escaping @MainActor () -> Void
        ) {
            captureCoordinator.stopCorrectionLearning()
            DictationRuntimeProbe.shared.markAction("startDictationCapture")

            AnalyticsService.track(
                "dictation_started", parameters: ["source": source == .hotkey ? "hotkey" : "interface"])
            refreshTargetApplication(allowingCurrentAppTarget: allowCurrentAppTarget)
            activeRecordingSource = source
            sessionStartDate = Date()
            mediaResumeTask?.cancel()
            mediaResumeTask = nil

            let settings = settingsSnapshot
            if settings.shouldPauseMediaDuringDictation {
                requestedMediaPause = true
                mediaPlaybackController.pausePlaybackIfNeeded()
                // Capture can save startup buffers before the session enters .listening.
                ownsSystemMute = ownsSystemMute || systemAudioMuting?.activateMuteIfNeeded() == true
            }

            let shouldDelayActivationForPrompt = settings.interactionSoundsEnabled
            dictationViewModel.startCapture(activateWhenReady: !shouldDelayActivationForPrompt)
            showTransientPanel()

            startActivationTask?.cancel()
            guard shouldDelayActivationForPrompt else {
                startActivationTask = nil
                return
            }

            startActivationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if !Task.isCancelled { startActivationTask = nil }
                }

                await awaitStartPromptBeforeActivation(preset: settings.interactionSoundPreset)

                guard !Task.isCancelled else { return }
                dictationViewModel.activateCaptureWindow()
            }
        }

        func stopActiveCapture() {
            AnalyticsService.track("dictation_capture_ended")
            if let start = sessionStartDate {
                let duration = Date().timeIntervalSince(start)
                pendingSessionDuration = duration >= 1 ? duration : nil
                sessionStartDate = nil
            }
            activeRecordingSource = nil
            startActivationTask?.cancel()
            startActivationTask = nil
            DictationRuntimeProbe.shared.markAction("stopActiveCapture")

            dictationViewModel.stopCapture()
        }

        func cancelActiveCapture() {
            AnalyticsService.track("dictation_cancelled")
            sessionStartDate = nil
            pendingSessionDuration = nil
            activeRecordingSource = nil
            startActivationTask?.cancel()
            startActivationTask = nil
            DictationRuntimeProbe.shared.markAction("cancelActiveCapture")

            dictationViewModel.send(.resetTapped)
            // The queued starting event may already be stale after reset.
            scheduleMediaResumeIfNeeded()
        }

        func handleCaptureState(_ state: DictationState) {
            DictationRuntimeProbe.shared.markAction("workflowHandleStateTransition")
            guard !state.isCaptureInFlight else { return }
            activeRecordingSource = nil
            startActivationTask?.cancel()
            startActivationTask = nil
            scheduleMediaResumeIfNeeded()
        }

        func prewarm() async {
            await dictationViewModel.prewarm()
        }

        func handleCompletedResult(
            text: String,
            showTransientPanel: @escaping @MainActor () -> Void
        ) async -> CompletionOutcome {
            DictationRuntimeProbe.shared.markAction("handleCompletedResult")

            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                await DictationLatencyProbe.shared.record(.systemWriteSkipped, note: "empty_text")
                pendingSessionDuration = nil
                return .failed(.emptyTranscription)
            }

            guard !Task.isCancelled else {
                pendingSessionDuration = nil
                return .cancelled
            }

            if let duration = pendingSessionDuration {
                let wordCount = Self.countWords(in: text)
                statsModel?.record(
                    startedAt: Date().addingTimeInterval(-duration),
                    durationSeconds: duration,
                    wordCount: wordCount,
                    targetBundleID: lastTargetBundleID,
                    targetAppName: lastTargetAppName,
                    sourcePlatform: "macOS"
                )

                AnalyticsService.track(
                    "dictation_completed",
                    parameters: [
                        "word_count": String(wordCount),
                        "duration_seconds": String(format: "%.1f", duration),
                        "provider": settingsSnapshot.transcriptionProvider.rawValue,
                        "rewrite_enabled": settingsSnapshot.isRewriteEnabled ? "true" : "false",
                    ])
                pendingSessionDuration = nil

            }

            let outcome = await captureCoordinator.handleCompletedCapture(
                text: text,
                targetApplication: lastTargetApplication,
                settings: captureSettings,
                showPanel: showTransientPanel
            )
            guard !Task.isCancelled else { return .cancelled }
            let settings = settingsSnapshot
            if outcome == .completed, settings.interactionSoundsEnabled {
                interactionSoundPlayer.playFinish(preset: settings.interactionSoundPreset)
            }
            return outcome
        }

        func copyPendingResultToClipboard(_ text: String) -> Bool {
            DictationRuntimeProbe.shared.markAction("copyPendingResultToClipboard")

            let copied = captureCoordinator.copyToClipboard(text)
            if copied {
                finalizePendingResultHistory(text)
            }
            return copied
        }

        func finalizePendingResultHistory(_ text: String) {
            DictationHistoryService.shared.updateFinal(
                text,
                targetBundleID: lastTargetBundleID,
                targetAppName: lastTargetAppName,
                status: .clipboardPending
            )
        }

        private func refreshTargetApplication(allowingCurrentAppTarget: Bool) {
            let frontmostApplication = NSWorkspace.shared.frontmostApplication
            guard let frontmostApplication,
                allowingCurrentAppTarget || frontmostApplication.bundleIdentifier != Bundle.main.bundleIdentifier
            else {
                return
            }

            lastTargetApplication = frontmostApplication
            lastTargetBundleID = frontmostApplication.bundleIdentifier
            lastTargetAppName = frontmostApplication.localizedName
        }

        private var settingsSnapshot: DictationSettingsSnapshot {
            settingsStore.loadSnapshot()
        }

        private var captureSettings: MacDictationCaptureCoordinator.CaptureSettings {
            MacDictationCaptureCoordinator.CaptureSettings(
                shouldCopyToClipboard: false,
                shouldAutoPaste: true,
                shouldRevealPanelOnCapture: false
            )
        }

        private func awaitStartPromptBeforeActivation(preset: InteractionSoundPreset) async {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { [interactionSoundPlayer] in
                    await interactionSoundPlayer.playStartPrompt(preset: preset)
                }
                group.addTask { [startPromptSleep] in
                    try? await startPromptSleep(.milliseconds(350))
                }

                await group.next()
                group.cancelAll()
            }
        }

        private func scheduleMediaResumeIfNeeded() {
            guard mediaResumeTask == nil, ownsSystemMute || requestedMediaPause else { return }

            mediaResumeTask = Task { @MainActor [weak self, mediaResumeDelay, mediaResumeSleep] in
                // Let macOS release capture-side routing before restoring external audio.
                if mediaResumeDelay > .zero {
                    try? await mediaResumeSleep(mediaResumeDelay)
                }
                guard let self, !Task.isCancelled else { return }
                mediaResumeTask = nil
                guard !dictationViewModel.state.isCaptureInFlight else { return }

                restoreBackgroundAudio()
            }
        }

        private func restoreBackgroundAudio() {
            if ownsSystemMute {
                ownsSystemMute = false
                systemAudioMuting?.restoreMuteIfNeeded()
            }
            if requestedMediaPause {
                requestedMediaPause = false
                mediaPlaybackController.resumePlaybackIfNeeded()
            }
        }

        private static func countWords(in text: String) -> Int {
            DictationWordCounter.displayUnits(in: text)
        }
    }
#endif
