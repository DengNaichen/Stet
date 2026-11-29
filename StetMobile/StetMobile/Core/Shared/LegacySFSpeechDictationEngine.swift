@preconcurrency import AVFoundation
import Foundation
import Speech
import StetCore

nonisolated enum LegacySFSpeechError: Error, LocalizedError, Sendable {
    case permissionDenied
    case recognizerUnavailable(String)
    case audioFormatUnavailable
    case audioBufferUnavailable

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            "Tap to allow Speech Recognition in Stet"
        case .recognizerUnavailable(let locale):
            "Speech recognition is currently unavailable for \(locale)."
        case .audioFormatUnavailable:
            "Could not initialize audio format for speech recognition."
        case .audioBufferUnavailable:
            "Could not prepare microphone audio for speech recognition."
        }
    }
}

/// Consumes the session FIFO when the keyboard selects SFSpeechRecognizer.
@MainActor
final class LegacySFSpeechDictationEngine: MobileASREngineFailureReporting, MobileASREngineRoutingReporting {
    struct RecognitionInput {
        let locale: Locale
        let append: ([Float]) throws -> Void
        let endAudio: () -> Void
        let cancel: () -> Void
    }

    typealias RecognitionHandler = @MainActor (AppleSpeechPartialUpdate?, NSError?) -> Void
    typealias OpenRecognition =
        @MainActor (SpeechRecognitionLanguage, @escaping RecognitionHandler) throws
        -> RecognitionInput

    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    private let dictionary: any DictionaryTermsProviding
    private let openRecognition: OpenRecognition?
    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private var activeSession: ActiveSession?
    private var lastCompletedSession: (id: String, locale: Locale)?

    init(dictionary: any DictionaryTermsProviding, openRecognition: OpenRecognition? = nil) {
        self.dictionary = dictionary
        self.openRecognition = openRecognition
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
    }

    func start(sessionId: String, language: SpeechRecognitionLanguage, startedAt: TimeInterval, fifo: AudioSessionFIFO)
        async throws
    {
        let token = UUID()
        let handler: RecognitionHandler = { [weak self] update, error in
            self?.handleRecognitionCallback(token: token, update: update, error: error)
        }
        let input: RecognitionInput
        if let openRecognition {
            try Task.checkCancellation()
            input = try openRecognition(language, handler)
        } else {
            let request = try await Self.prepareLiveRecognition(language: language, dictionary: dictionary)
            try Task.checkCancellation()
            input = Self.openLiveRecognition(request, handler: handler)
        }
        let session = ActiveSession(id: sessionId, token: token, startedAt: startedAt, input: input)
        activeSession = session

        fifo.releasePrefixRetention()
        session.drainTask = Task { [weak self, weak session] in
            do {
                while let chunk = try await fifo.nextChunk() {
                    try Task.checkCancellation()
                    guard let session else { return }
                    try session.input.append(chunk)
                    session.sampleCount += chunk.count
                }
                self?.finishInput(token: token)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failSession(token: token, message: error.localizedDescription)
            }
        }
    }

    private nonisolated struct PreparedRecognition {
        let recognizer: SFSpeechRecognizer
        let request: SFSpeechAudioBufferRecognitionRequest
        let format: AVAudioFormat
    }

    @concurrent
    private static func prepareLiveRecognition(
        language: SpeechRecognitionLanguage, dictionary: any DictionaryTermsProviding
    ) async throws -> sending PreparedRecognition {
        let authStatus = SFSpeechRecognizer.authorizationStatus()
        KeyboardDiagnosticLog.record("sf_speech_auth status=\(authStatus.rawValue)")
        guard authStatus == .authorized else {
            throw LegacySFSpeechError.permissionDenied
        }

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

        return PreparedRecognition(recognizer: recognizer, request: request, format: pcmFormat)
    }

    private static func openLiveRecognition(
        _ prepared: PreparedRecognition, handler: @escaping RecognitionHandler
    ) -> RecognitionInput {
        let request = prepared.request
        let task = prepared.recognizer.recognitionTask(with: request) { result, error in
            let update = result.map {
                AppleSpeechPartialUpdate(text: $0.bestTranscription.formattedString, isFinal: $0.isFinal)
            }
            let error = error.map { $0 as NSError }
            Task { @MainActor in handler(update, error) }
        }

        return RecognitionInput(
            locale: prepared.recognizer.locale,
            append: { samples in
                let count = AVAudioFrameCount(samples.count)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: prepared.format, frameCapacity: count),
                    let channel = buffer.floatChannelData?[0]
                else { throw LegacySFSpeechError.audioBufferUnavailable }
                samples.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress {
                        channel.update(from: base, count: source.count)
                    }
                }
                buffer.frameLength = count
                request.append(buffer)
            },
            endAudio: { request.endAudio() },
            cancel: { task.cancel() }
        )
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

    private func finishInput(token: UUID) {
        guard let session = activeSession, session.token == token else { return }
        session.hasEndedInput = true
        session.input.endAudio()
        guard activeSession === session else { return }
        KeyboardDiagnosticLog.record("sf_speech_stop samples=\(session.sampleCount)")

        if session.sampleCount == 0 {
            completeSession(token: session.token, text: "")
            return
        }

        // Guard against SFSpeechRecognizer occasionally failing to deliver a final callback after endAudio().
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

    func teardown() {
        discardActiveSession()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    private func handleRecognitionCallback(
        token: UUID,
        update: AppleSpeechPartialUpdate?,
        error: NSError?
    ) {
        guard let session = activeSession, session.token == token else { return }

        if let update {
            let text = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                session.lastTranscript = text
            }
            if update.isFinal {
                KeyboardDiagnosticLog.record("sf_speech_final_result chars=\(text.count)")
                completeSession(token: token, text: text)
                return
            }
            resultContinuation.yield(ASRResult(sessionId: session.id, text: text, isFinal: false))
        }

        if let error {
            KeyboardDiagnosticLog.record(
                "sf_speech_callback_error domain=\(error.domain) code=\(error.code) stopping=\(session.hasEndedInput)"
            )
            // After stop(), Apple Speech frequently returns kAFAssistantErrorDomain 1110 ("No speech detected")
            // or a cancellation error even when partial results were already produced.
            if session.hasEndedInput || Self.isNoSpeechError(error) {
                completeSession(token: token, text: session.lastTranscript)
            } else {
                failSession(token: token, message: error.localizedDescription)
            }
        }
    }

    private func completeSession(token: UUID, text: String) {
        guard let session = activeSession, session.token == token else { return }
        discardActiveSession()

        lastCompletedSession = (session.id, session.input.locale)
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
                ),
                languageCode: session.input.locale.identifier(.bcp47)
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
        session.drainTask?.cancel()
        session.input.cancel()
    }

    private static func isNoSpeechError(_ error: NSError) -> Bool {
        error.domain == "kAFAssistantErrorDomain" && (error.code == 1110 || error.code == 203 || error.code == 216)
    }

    private final class ActiveSession {
        let id: String
        let token: UUID
        let startedAt: TimeInterval
        let input: RecognitionInput
        var drainTask: Task<Void, Never>?
        var finalizeTimeoutTask: Task<Void, Never>?
        var lastTranscript = ""
        var sampleCount = 0
        var hasEndedInput = false

        init(id: String, token: UUID, startedAt: TimeInterval, input: RecognitionInput) {
            self.id = id
            self.token = token
            self.startedAt = startedAt
            self.input = input
        }
    }
}
