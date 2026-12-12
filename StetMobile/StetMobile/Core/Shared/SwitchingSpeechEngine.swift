import Foundation
import StetCore

/// Owns capture, metering and the single FIFO for both app and keyboard turns.
/// The keyboard may additionally fall back to SFSpeechRecognizer before any PCM is consumed.
@MainActor
final class SwitchingSpeechEngine: @MainActor ASREngine, MobileASREngineFailureReporting,
    MobileASREngineRoutingReporting
{
    var name: String {
        settingsStore.selectedEngine.displayName
    }
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)?

    private let settingsStore: SpeechRecognitionSettingsStore
    private let audioCapture: any ASRAudioCapturing
    private let analyzerEngine: AppleSpeechDictationEngine
    private let legacyEngine: LegacySFSpeechDictationEngine?
    private let qwenEngine: QwenRealtimeDictationEngine
    enum RoutingPurpose { case prepare, start, fallback }
    typealias ResolveTargets =
        @MainActor (RoutingPurpose) async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets
    private let resolveTargets: ResolveTargets
    private let configuration: AppleSpeechDictationEngine.Configuration
    private let backendStartupTimeout: Duration
    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private enum Backend {
        case analyzer
        case legacy
        case qwenRealtime
    }

    @MainActor private final class Session {
        let id: String
        let generation = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        let fifo: AudioSessionFIFO
        let language: SpeechRecognitionLanguage
        let logsKeyboardEvents: Bool
        var backendID: String { generation.uuidString }
        var backend: Backend?
        var backendTask: Task<Void, Never>?
        var backendWatchdog: Task<Void, any Error>?
        var firstFrameWatchdog: Task<Void, any Error>?
        var volumeRelay: ThrottledVolumeRelay?
        var didReturnFromStart = false
        var isStopped = false
        var failure: (any Error)?

        init(id: String, fifo: AudioSessionFIFO, language: SpeechRecognitionLanguage, logsKeyboardEvents: Bool) {
            self.id = id
            self.fifo = fifo
            self.language = language
            self.logsKeyboardEvents = logsKeyboardEvents
        }

        func record(_ stage: String, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            guard logsKeyboardEvents else { return }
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
        audioCapture: any ASRAudioCapturing,
        recognitionBackend: (any AppleSpeechRecognitionBackend)? = nil,
        languageIdentifier: (any SpokenLanguageIdentifying)? = nil,
        legacyEngine: LegacySFSpeechDictationEngine? = nil,
        qwenEngine: QwenRealtimeDictationEngine? = nil,
        configuration: AppleSpeechDictationEngine.Configuration = .default,
        backendStartupTimeout: Duration = .seconds(15),
        resolveTargets: ResolveTargets? = nil
    ) {
        self.settingsStore = settingsStore
        self.audioCapture = audioCapture
        self.configuration = configuration
        self.backendStartupTimeout = backendStartupTimeout
        let keyboard = legacyEngine != nil
        self.resolveTargets =
            resolveTargets ?? { purpose in
                try await settingsStore.prepareRoutingTargets(
                    allowsDownload: !keyboard && purpose != .fallback, allowSecondaryDownload: purpose == .prepare,
                    reservePrimaryIfNeeded: keyboard)
            }
        self.analyzerEngine = AppleSpeechDictationEngine(
            recognitionBackend: recognitionBackend, languageIdentifier: languageIdentifier, configuration: configuration
        )
        self.legacyEngine = legacyEngine
        self.qwenEngine = qwenEngine ?? QwenRealtimeDictationEngine(dictionary: dictionary)
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
        forwardStreams(from: .analyzer, results: analyzerEngine.resultStream, failures: analyzerEngine.failureStream)
        if let legacyEngine {
            forwardStreams(from: .legacy, results: legacyEngine.resultStream, failures: legacyEngine.failureStream)
        }
        forwardStreams(
            from: .qwenRealtime, results: self.qwenEngine.resultStream, failures: self.qwenEngine.failureStream)
    }

    func prepare() async throws {
        guard !isTornDown else { throw CancellationError() }
        if legacyEngine == nil, settingsStore.selectedEngine == .appleSpeech {
            let targets = try await resolveTargets(.prepare)
            guard !isTornDown else { throw CancellationError() }
            analyzerEngine.prepare(targets: targets)
        }
        try await audioCapture.prepare()
    }

    func start(sessionId: String) async throws {
        try Task.checkCancellation()
        guard !isTornDown else { throw CancellationError() }
        cancel()
        let selected = settingsStore.selectedEngine
        let fifo = configuration.makeAudioFIFO(retainForFallback: selected == .qwenRealtime)
        let session = Session(
            id: sessionId, fifo: fifo, language: settingsStore.selectedLanguage, logsKeyboardEvents: legacyEngine != nil
        )
        activeSession = session
        let generation = session.generation
        let relay = ThrottledVolumeRelay(interval: configuration.volumeThrottleInterval) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.activeSession?.generation == generation else { return }
                self.onVolumeUpdate?(level)
            }
        }
        session.volumeRelay = relay
        relay.beginSession(generation: generation)
        session.record("capture_requested")

        // The MainActor capture call submits WebKit startup before yielding on a warm page.
        // Backend work runs across that suspension and can also run while a cold page loads.
        session.backendTask = Task { [weak self, weak session] in
            guard let self, let session else { return }
            await self.startBackend(for: session, selected: selected)
        }
        session.backendWatchdog = Task { [weak self, weak session, backendStartupTimeout] in
            try await Task.sleep(for: backendStartupTimeout)
            guard let session else { return }
            self?.fail(session, error: AppleSpeechDictationEngine.EngineError.analyzerStartTimedOut)
        }

        do {
            try await audioCapture.start(generation: generation) { [weak self] result in
                // Append directly on the capture queue so stop cannot overtake queued MainActor hops.
                let failure: any Error
                switch result {
                case .success(let frame):
                    guard !frame.samples.isEmpty else { return }
                    let first = !fifo.hasReceivedFrames
                    if fifo.append(frame.samples) {
                        relay.publish(frame.level, generation: generation)
                        if first {
                            let receivedAt = ProcessInfo.processInfo.systemUptime
                            Task { @MainActor [weak self] in
                                guard let session = self?.activeSession, session.generation == generation else {
                                    return
                                }
                                session.firstFrameWatchdog?.cancel()
                                session.record("first_pcm", at: receivedAt)
                            }
                        }
                        return
                    }
                    failure = AudioSessionFIFO.FIFOError.backlogExceeded
                case .failure(let error): failure = error
                }
                Task { @MainActor [weak self] in
                    guard let session = self?.activeSession, session.generation == generation, !session.isStopped else {
                        return
                    }
                    self?.fail(session, error: failure)
                }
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
        session.volumeRelay?.endSession(generation: session.generation)
        session.fifo.sealEnd()
        session.firstFrameWatchdog?.cancel()
        switch session.backend {
        case .analyzer: analyzerEngine.stop()
        case .qwenRealtime: qwenEngine.stop()
        case .legacy, nil: break
        }
        session.record(
            "kbd_capture_sealed samples=\(session.fifo.totalReceivedSamples) peak=\(session.fifo.peakUnconsumedSamples)"
        )
    }

    func cancel() {
        guard let session = activeSession else { return }
        activeSession = nil
        audioCapture.stop(generation: session.generation)
        session.volumeRelay?.endSession(generation: session.generation)
        session.backendTask?.cancel()
        session.backendWatchdog?.cancel()
        session.firstFrameWatchdog?.cancel()
        session.fifo.abort()
        switch session.backend {
        case .analyzer: analyzerEngine.cancel()
        case .legacy: legacyEngine?.cancel()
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
        legacyEngine?.teardown()
        qwenEngine.teardown()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    private func startBackend(for session: Session, selected: MobileDictationEngine) async {
        guard activeSession === session, !Task.isCancelled else { return }
        if selected == .qwenRealtime {
            session.backend = .qwenRealtime
            qwenEngine.startBuffered(
                sessionId: session.backendID,
                startedAt: session.startedAt,
                fifo: session.fifo,
                onReady: { [weak session] in
                    session?.backendWatchdog?.cancel()
                    session?.record("backend_ready backend=Qwen3ASRRealtime")
                },
                onFailure: { [weak self, weak session] error in
                    guard let self, let session, self.activeSession === session else { return }
                    session.record("qwen_fallback_to_apple")
                    session.fifo.rewindForFallback()
                    session.backendTask = Task { [weak self, weak session] in
                        guard let self, let session else { return }
                        await self.startAppleBackend(for: session, fallbackError: error)
                    }
                }
            )
            if session.isStopped { qwenEngine.stop() }
            return
        }
        await startAppleBackend(for: session)
    }

    private func startAppleBackend(for session: Session, fallbackError: (any Error)? = nil) async {
        do {
            let targets = try await resolveTargets(fallbackError == nil ? .start : .fallback)
            if legacyEngine == nil {
                _ = try await session.fifo.waitForPrefix(minSamples: 1)
            }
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
            await startLegacy(for: session, analyzerError: fallbackError ?? error)
        }
    }

    private func startLegacy(for session: Session, analyzerError: any Error) async {
        guard activeSession === session, !Task.isCancelled else { return }
        guard let legacyEngine else { return fail(session, error: analyzerError) }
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
            ?? legacyEngine?.routingTelemetry(for: session.backendID)
        if telemetryBySession.count >= 16 { telemetryBySession.removeAll() }
        telemetryBySession[session.id] = telemetry
    }

    private struct BackendFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
}
