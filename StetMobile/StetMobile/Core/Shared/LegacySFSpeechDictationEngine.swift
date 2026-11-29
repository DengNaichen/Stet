@preconcurrency import AVFoundation
import Foundation
import Speech
import StetCore

nonisolated enum LegacySFSpeechError: Error, LocalizedError, Sendable {
    case permissionDenied
    case recognizerUnavailable(String)
    case audioFormatUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Tap to allow Speech Recognition in Stet"
        case .recognizerUnavailable(let locale):
            "Speech recognition is currently unavailable for \(locale)."
        case .audioFormatUnavailable:
            "Could not initialize audio format for speech recognition."
        }
    }
}

/// On-device `SFSpeechRecognizer` + `SFSpeechAudioBufferRecognitionRequest` engine used inside
/// `StetKeyboard` when iOS 26 `SpeechAnalyzer` / `AssetInventory` is unavailable in the keyboard
/// extension sandbox.
@MainActor
final class LegacySFSpeechDictationEngine: @MainActor ASREngine, MobileASREngineFailureReporting {
    let name = "Apple Speech (Legacy)"
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)?

    private let settingsStore: SpeechRecognitionSettingsStore
    private let dictionary: any DictionaryTermsProviding
    private let audioCapture: any ASRAudioCapturing
    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private var activeSession: ActiveSession?
    private var lastCompletedSession: (id: String, locale: Locale)?
    private var isTornDown = false

    init(
        settingsStore: SpeechRecognitionSettingsStore,
        dictionary: any DictionaryTermsProviding = AppGroupDictionaryReader(),
        audioCapture: any ASRAudioCapturing
    ) {
        self.settingsStore = settingsStore
        self.dictionary = dictionary
        self.audioCapture = audioCapture
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        guard !isTornDown else { throw CancellationError() }
        try await audioCapture.prepare()
    }

    func start(sessionId: String) async throws {
        guard !isTornDown else { throw CancellationError() }
        discardActiveSession()

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        KeyboardDiagnosticLog.record("sf_speech_auth status=\(authStatus.rawValue)")
        guard authStatus == .authorized else {
            throw LegacySFSpeechError.permissionDenied
        }

        let language = settingsStore.selectedLanguage
        let locale = Locale(identifier: language.localeIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw LegacySFSpeechError.recognizerUnavailable(language.shortLabel)
        }

        guard
            let pcmFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: ASRAudioFrame.sampleRate,
                channels: 1,
                interleaved: false
            )
        else {
            throw LegacySFSpeechError.audioFormatUnavailable
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        let useOnDevice = recognizer.supportsOnDeviceRecognition
        request.requiresOnDeviceRecognition = useOnDevice
        if dictionary.loadIsEnabled() {
            let hotwords = Array(dictionary.loadRankedActiveEntries().prefix(100))
            if !hotwords.isEmpty {
                request.contextualStrings = hotwords
            }
        }

        KeyboardDiagnosticLog.record(
            "sf_speech_start locale=\(language.localeIdentifier) on_device=\(useOnDevice)"
        )

        let token = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let session = ActiveSession(
            id: sessionId,
            token: token,
            startedAt: startedAt,
            locale: recognizer.locale,
            request: request,
            pcmFormat: pcmFormat
        )
        activeSession = session

        session.task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                self?.handleRecognitionCallback(token: token, result: result, error: error)
            }
        }

        do {
            try await audioCapture.start { [weak self] frameResult in
                Task { @MainActor [weak self] in
                    self?.handleAudioResult(token: token, result: frameResult)
                }
            }
        } catch {
            discardActiveSession()
            throw error
        }
    }

    func routingTelemetry(for sessionId: String) -> DictationRoutingTelemetry? {
        guard let session = lastCompletedSession, session.id == sessionId else { return nil }
        return DictationRoutingTelemetry(
            routedLanguageCode: session.locale.identifier(.bcp47),
            detectedLanguageCode: nil,
            routingReason: .legacyRecognizerFallback,
            lidMs: nil,
            analyzerPrepareMs: nil,
            analyzerFinalizeMs: nil
        )
    }

    func stop() {
        guard let session = activeSession, !session.isStopping else { return }
        session.isStopping = true
        audioCapture.stop()
        session.request.endAudio()
        KeyboardDiagnosticLog.record(
            "sf_speech_stop frames=\(session.frameCount) samples=\(session.sampleCount)"
        )

        if session.sampleCount == 0 {
            completeSession(token: session.token, text: "")
            return
        }

        // Guard against SFSpeechRecognizer occasionally failing to deliver a final callback after endAudio().
        let token = session.token
        session.finalizeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled, let self, let current = self.activeSession, current.token == token else {
                return
            }
            KeyboardDiagnosticLog.record("sf_speech_finalize_timeout using_last_partial")
            self.completeSession(token: token, text: current.lastTranscript)
        }
    }

    func cancel() {
        discardActiveSession()
    }

    func resetAudio() async throws {
        discardActiveSession()
        try await audioCapture.reset()
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        discardActiveSession()
        audioCapture.teardown()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    // MARK: - Private

    private func handleAudioResult(token: UUID, result: Result<ASRAudioFrame, ASRAudioCaptureError>) {
        guard let session = activeSession, session.token == token, !session.isStopping else { return }
        switch result {
        case .success(let frame):
            guard !frame.samples.isEmpty else { return }
            session.frameCount += 1
            session.sampleCount += frame.samples.count
            if session.frameCount == 1 {
                KeyboardDiagnosticLog.record(
                    "sf_speech_first_audio_frame samples=\(frame.samples.count) level=\(String(format: "%.3f", frame.level))"
                )
            }
            onVolumeUpdate?(frame.level)

            let frameCount = AVAudioFrameCount(frame.samples.count)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: session.pcmFormat, frameCapacity: frameCount),
                let channel = buffer.floatChannelData?[0]
            else { return }
            frame.samples.withUnsafeBufferPointer { samples in
                if let base = samples.baseAddress {
                    channel.update(from: base, count: samples.count)
                }
            }
            buffer.frameLength = frameCount
            session.request.append(buffer)

        case .failure(let error):
            failSession(token: token, message: error.localizedDescription)
        }
    }

    private func handleRecognitionCallback(
        token: UUID,
        result: SFSpeechRecognitionResult?,
        error: (any Error)?
    ) {
        guard let session = activeSession, session.token == token else { return }

        if let result {
            let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                session.lastTranscript = text
            }
            if result.isFinal {
                KeyboardDiagnosticLog.record("sf_speech_final_result chars=\(text.count)")
                completeSession(token: token, text: text)
                return
            }
            resultContinuation.yield(ASRResult(sessionId: session.id, text: text, isFinal: false))
        }

        if let error {
            let nsError = error as NSError
            KeyboardDiagnosticLog.record(
                "sf_speech_callback_error domain=\(nsError.domain) code=\(nsError.code) stopping=\(session.isStopping)"
            )
            // After stop(), Apple Speech frequently returns kAFAssistantErrorDomain 1110 ("No speech detected")
            // or a cancellation error even when partial results were already produced.
            if session.isStopping || Self.isNoSpeechError(nsError) {
                completeSession(token: token, text: session.lastTranscript)
            } else {
                failSession(token: token, message: error.localizedDescription)
            }
        }
    }

    private func completeSession(token: UUID, text: String) {
        guard let session = activeSession, session.token == token else { return }
        activeSession = nil
        session.finalizeTimeoutTask?.cancel()
        session.task?.cancel()
        audioCapture.stop()

        lastCompletedSession = (session.id, session.locale)
        let duration = Double(session.sampleCount) / ASRAudioFrame.sampleRate
        let wallDuration = ProcessInfo.processInfo.systemUptime - session.startedAt
        resultContinuation.yield(
            ASRResult(
                sessionId: session.id,
                text: text.trimmingCharacters(in: .whitespacesAndNewlines),
                isFinal: true,
                metrics: ASRMetrics(
                    audioDuration: duration,
                    cpuDuration: 0,
                    wallDuration: wallDuration,
                    rtf: duration > 0 ? wallDuration / duration : 0
                )
            )
        )
    }

    private func failSession(token: UUID, message: String) {
        guard let session = activeSession, session.token == token else { return }
        let sessionId = session.id
        discardActiveSession()
        failureContinuation.yield(MobileASREngineFailure(sessionId: sessionId, message: message))
    }

    private func discardActiveSession() {
        guard let session = activeSession else { return }
        activeSession = nil
        session.finalizeTimeoutTask?.cancel()
        session.task?.cancel()
        audioCapture.stop()
    }

    private static func isNoSpeechError(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain" && (error.code == 1110 || error.code == 203 || error.code == 216)
    }

    private final class ActiveSession {
        let id: String
        let token: UUID
        let startedAt: TimeInterval
        let locale: Locale
        let request: SFSpeechAudioBufferRecognitionRequest
        let pcmFormat: AVAudioFormat
        var task: SFSpeechRecognitionTask?
        var finalizeTimeoutTask: Task<Void, Never>?
        var lastTranscript = ""
        var frameCount = 0
        var sampleCount = 0
        var isStopping = false

        init(
            id: String,
            token: UUID,
            startedAt: TimeInterval,
            locale: Locale,
            request: SFSpeechAudioBufferRecognitionRequest,
            pcmFormat: AVAudioFormat
        ) {
            self.id = id
            self.token = token
            self.startedAt = startedAt
            self.locale = locale
            self.request = request
            self.pcmFormat = pcmFormat
        }
    }
}
