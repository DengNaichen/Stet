import Foundation
import StetCore

typealias KeyboardAudioHandler = @MainActor (Result<ASRAudioFrame, any Error>) -> Void

@MainActor
protocol KeyboardAudioCapturing: AnyObject {
    func prepare() async throws
    func start(generation: UUID, handler: @escaping KeyboardAudioHandler) async throws
    func stop(generation: UUID)
    func reset() async throws
    func teardown()
}

/// Owns the WebKit microphone and FIFO for a keyboard turn. Only a ready recognizer may
/// advance the FIFO cursor, so a failed SpeechAnalyzer startup can hand off at sample zero.
@MainActor
final class KeyboardHybridSpeechEngine: @MainActor ASREngine, MobileASREngineFailureReporting,
    MobileASREngineRoutingReporting
{
    var name: String {
        settingsStore.selectedEngine.displayName
    }
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)?

    private let settingsStore: SpeechRecognitionSettingsStore
    private let audioCapture: any KeyboardAudioCapturing
    private let analyzerEngine: AppleSpeechDictationEngine
    private let legacyEngine: LegacySFSpeechDictationEngine
    private let qwenEngine: QwenRealtimeDictationEngine
    private let resolveTargets: @MainActor () async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets
    private let configuration: AppleSpeechDictationEngine.Configuration
    private let backendStartupTimeout: Duration
    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private enum Backend {
        case analyzer
        case legacy
        case qwenRealtime
    }

    private final class Session {
        let id: String
        let generation = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        var fifo: AudioSessionFIFO
        let language: SpeechRecognitionLanguage
        var backendID: String { generation.uuidString }
        var backend: Backend?
        var backendTask: Task<Void, Never>?
        var backendWatchdog: Task<Void, any Error>?
        var firstFrameWatchdog: Task<Void, any Error>?
        var nextVolumeUpdate = ContinuousClock.now
        var didReturnFromStart = false
        var isStopped = false
        var failure: (any Error)?

        init(id: String, fifo: AudioSessionFIFO, language: SpeechRecognitionLanguage) {
            self.id = id
            self.fifo = fifo
            self.language = language
        }

        func record(_ stage: String, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            let elapsed = Int(((uptime - startedAt) * 1_000).rounded())
            KeyboardDiagnosticLog.record("kbd_start session=\(id.prefix(8)) ms=\(elapsed) \(stage)")
        }
    }

    private var activeSession: Session?
    private var forwardTasks: [Task<Void, Never>] = []
    private var isTornDown = false
    private var telemetryBySession: [String: DictationRoutingTelemetry] = [:]

    init(
        settingsStore: SpeechRecognitionSettingsStore,
        dictionary: (any DictionaryTermsProviding)? = nil,
        audioCapture: any KeyboardAudioCapturing,
        recognitionBackend: (any AppleSpeechRecognitionBackend)? = nil,
        legacyRecognition: LegacySFSpeechDictationEngine.OpenRecognition? = nil,
        qwenEngine: QwenRealtimeDictationEngine? = nil,
        configuration: AppleSpeechDictationEngine.Configuration = .default,
        backendStartupTimeout: Duration = .seconds(15),
        resolveTargets: (@MainActor () async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets)? = nil
    ) {
        let dictionaryProvider = dictionary ?? AppGroupDictionaryReader()
        self.settingsStore = settingsStore
        self.audioCapture = audioCapture
        self.configuration = configuration
        self.backendStartupTimeout = backendStartupTimeout
        self.resolveTargets =
            resolveTargets ?? {
                try await settingsStore.prepareRoutingTargets(
                    allowsDownload: false, allowSecondaryDownload: false, reservePrimaryIfNeeded: true)
            }
        self.analyzerEngine = AppleSpeechDictationEngine(
            settingsStore: settingsStore,
            audioCapture: nil,
            allowsAssetDownload: false,
            recognitionBackend: recognitionBackend,
            configuration: configuration
        )
        self.legacyEngine = LegacySFSpeechDictationEngine(
            dictionary: dictionaryProvider, openRecognition: legacyRecognition)
        self.qwenEngine = qwenEngine ?? QwenRealtimeDictationEngine(dictionary: dictionaryProvider)
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
        forwardStreams(from: .analyzer, results: analyzerEngine.resultStream, failures: analyzerEngine.failureStream)
        forwardStreams(from: .legacy, results: legacyEngine.resultStream, failures: legacyEngine.failureStream)
        forwardStreams(
            from: .qwenRealtime, results: self.qwenEngine.resultStream, failures: self.qwenEngine.failureStream)
    }

    func prepare() async throws {
        guard !isTornDown else { throw CancellationError() }
        try await audioCapture.prepare()
    }

    func start(sessionId: String) async throws {
        try Task.checkCancellation()
        guard !isTornDown else { throw CancellationError() }
        cancel()
        let session = Session(
            id: sessionId, fifo: configuration.makeAudioFIFO(), language: settingsStore.selectedLanguage)
        activeSession = session
        session.record("capture_requested")

        // The MainActor capture call submits WebKit startup before yielding on a warm page.
        // Backend work runs across that suspension and can also run while a cold page loads.
        session.backendTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            await self.startBackend(for: session)
        }
        session.backendWatchdog = Task { [weak self, weak session, backendStartupTimeout] in
            try await Task.sleep(for: backendStartupTimeout)
            guard let session else { return }
            self?.fail(session, error: AppleSpeechDictationEngine.EngineError.analyzerStartTimedOut)
        }

        do {
            try await audioCapture.start(generation: session.generation) { [weak self, weak session] result in
                guard let session else { return }
                self?.receive(result, for: session)
            }
            try Task.checkCancellation()
        } catch {
            if let failure = session.failure { throw failure }
            guard session.isStopped, !Task.isCancelled, error is CancellationError else {
                if activeSession === session { cancel() }
                throw error
            }
        }

        guard activeSession === session else {
            if let failure = session.failure { throw failure }
            throw CancellationError()
        }
        session.didReturnFromStart = true
        guard !session.isStopped else { return }
        session.record("capture_ready")
        if !session.fifo.hasReceivedFrames {
            session.firstFrameWatchdog = Task { [weak self, weak session, configuration] in
                try await Task.sleep(for: configuration.firstFrameTimeout)
                guard let session, !session.fifo.hasReceivedFrames else { return }
                self?.fail(session, error: AppleSpeechDictationEngine.EngineError.noAudioFrames)
            }
        }
    }

    func stop() {
        guard let session = activeSession, !session.isStopped else { return }
        session.isStopped = true
        audioCapture.stop(generation: session.generation)
        session.fifo.sealEnd()
        session.firstFrameWatchdog?.cancel()
        switch session.backend {
        case .analyzer: analyzerEngine.stop()
        case .qwenRealtime: qwenEngine.stop()
        case .legacy, nil: break
        }
        KeyboardDiagnosticLog.record(
            "kbd_capture_sealed session=\(session.id.prefix(8)) samples=\(session.fifo.totalReceivedSamples) peak=\(session.fifo.peakUnconsumedSamples)"
        )
    }

    func cancel() {
        guard let session = activeSession else { return }
        activeSession = nil
        audioCapture.stop(generation: session.generation)
        session.backendTask?.cancel()
        session.backendWatchdog?.cancel()
        session.firstFrameWatchdog?.cancel()
        session.fifo.abort()
        switch session.backend {
        case .analyzer: analyzerEngine.cancel()
        case .legacy: legacyEngine.cancel()
        case .qwenRealtime: qwenEngine.cancel()
        case nil: break
        }
    }

    func routingTelemetry(for sessionId: String) -> DictationRoutingTelemetry? {
        telemetryBySession[sessionId]
    }

    func resetAudio() async throws {
        cancel()
        try await audioCapture.reset()
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        cancel()
        forwardTasks.forEach { $0.cancel() }
        forwardTasks.removeAll()
        audioCapture.teardown()
        analyzerEngine.teardown()
        legacyEngine.teardown()
        qwenEngine.teardown()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    private func receive(_ result: Result<ASRAudioFrame, any Error>, for session: Session) {
        guard activeSession === session, !session.isStopped else { return }
        switch result {
        case .success(let frame):
            guard !frame.samples.isEmpty else { return }
            let isFirst = !session.fifo.hasReceivedFrames
            guard session.fifo.append(frame.samples) else {
                fail(session, error: AudioSessionFIFO.FIFOError.backlogExceeded)
                return
            }
            if isFirst {
                session.firstFrameWatchdog?.cancel()
                let receivedAt = ProcessInfo.processInfo.systemUptime
                Task { session.record("first_pcm", at: receivedAt) }
            }
            let now = ContinuousClock.now
            if now >= session.nextVolumeUpdate {
                session.nextVolumeUpdate = now + configuration.volumeThrottleInterval
                onVolumeUpdate?(frame.level)
            }
        case .failure(let error):
            fail(session, error: error)
        }
    }

    private func startBackend(for session: Session) async {
        if settingsStore.selectedEngine == .qwenRealtime {
            session.backend = .qwenRealtime
            qwenEngine.startBuffered(
                sessionId: session.backendID,
                startedAt: session.startedAt,
                fifo: session.fifo,
                onReady: { [weak session] in
                    session?.backendWatchdog?.cancel()
                    session?.record("backend_ready backend=Qwen3ASRRealtime")
                },
                onFailure: { [weak self, weak session] error, didStartConsuming, consumedSamples in
                    guard let self, let session else { return }
                    self.fallbackFromQwenToApple(
                        for: session,
                        error: error,
                        didStartConsuming: didStartConsuming,
                        consumedSamples: consumedSamples
                    )
                }
            )
            return
        }

        await startAppleBackend(for: session)
    }

    private func fallbackFromQwenToApple(
        for session: Session,
        error: any Error,
        didStartConsuming: Bool,
        consumedSamples: [Float]
    ) {
        guard activeSession === session else { return }
        session.record("qwen_fallback_to_apple consumed=\(consumedSamples.count) error=\(error.localizedDescription)")

        if didStartConsuming {
            let fallbackFIFO = configuration.makeAudioFIFO()
            if !consumedSamples.isEmpty {
                _ = fallbackFIFO.append(consumedSamples)
            }
            let remaining = session.fifo.drainRemainingImmediately()
            if !remaining.isEmpty {
                _ = fallbackFIFO.append(remaining)
            }
            if session.isStopped {
                fallbackFIFO.sealEnd()
            }
            session.fifo = fallbackFIFO
        }

        session.backendTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            await self.startAppleBackend(for: session)
        }
    }

    private func startAppleBackend(for session: Session) async {
        do {
            let targets = try await resolveTargets()
            guard activeSession === session, !Task.isCancelled else { return }
            session.record("targets_ready")
            session.backend = .analyzer
            try analyzerEngine.startBuffered(
                sessionId: session.backendID,
                startedAt: session.startedAt,
                targets: targets,
                fifo: session.fifo,
                onReady: { [weak session] in
                    session?.backendWatchdog?.cancel()
                    session?.record("backend_ready backend=SpeechAnalyzer")
                },
                onStartupFailure: { [weak self, weak session] error in
                    guard let self, let session else { return }
                    session.backendTask = Task { [weak self, weak session] in
                        guard let session else { return }
                        await self?.startLegacy(for: session, analyzerError: error)
                    }
                }
            )
        } catch {
            await startLegacy(for: session, analyzerError: error)
        }
    }

    private func startLegacy(for session: Session, analyzerError: any Error) async {
        guard activeSession === session, !Task.isCancelled else { return }
        session.record("fallback error=\(analyzerError.localizedDescription)")
        session.backend = .legacy
        do {
            try await legacyEngine.start(
                sessionId: session.backendID, language: session.language, startedAt: session.startedAt,
                fifo: session.fifo)
            guard activeSession === session else { return }
            session.backendWatchdog?.cancel()
            session.record("backend_ready backend=SFSpeechRecognizer")
        } catch {
            fail(session, error: error)
        }
    }

    private func fail(_ session: Session, error: any Error) {
        guard activeSession === session else { return }
        session.failure = error
        session.record("failed error=\(error.localizedDescription)")
        cancel()
        if session.didReturnFromStart {
            failureContinuation.yield(
                MobileASREngineFailure(sessionId: session.id, message: error.localizedDescription))
        }
    }

    private func forwardStreams(
        from backend: Backend, results: AsyncStream<ASRResult>, failures: AsyncStream<MobileASREngineFailure>
    ) {
        forwardTasks.append(
            Task { [weak self] in
                for await result in results {
                    guard let self, let session = self.activeSession,
                        session.backendID == result.sessionId, session.backend == backend
                    else { continue }
                    if result.isFinal {
                        self.recordTelemetry(for: session)
                        self.cancel()
                    }
                    self.resultContinuation.yield(
                        ASRResult(
                            sessionId: session.id,
                            text: result.text,
                            isFinal: result.isFinal,
                            metrics: result.metrics,
                            languageCode: result.languageCode
                        )
                    )
                }
            }
        )
        forwardTasks.append(
            Task { [weak self] in
                for await failure in failures {
                    guard let self, let session = self.activeSession,
                        session.backendID == failure.sessionId, session.backend == backend
                    else { continue }
                    self.fail(session, error: BackendFailure(message: failure.message))
                }
            }
        )
    }

    private func recordTelemetry(for session: Session) {
        let telemetry =
            analyzerEngine.routingTelemetry(for: session.backendID)
            ?? legacyEngine.routingTelemetry(for: session.backendID)
        if telemetryBySession.count >= 16 { telemetryBySession.removeAll() }
        telemetryBySession[session.id] = telemetry
    }

    private struct BackendFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
