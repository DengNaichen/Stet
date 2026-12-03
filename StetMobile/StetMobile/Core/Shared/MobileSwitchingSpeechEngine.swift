import Foundation
import OSLog
import StetCore

@MainActor
protocol MobileASREngineVolumeReporting: AnyObject {
    var onVolumeUpdate: ((Float) -> Void)? { get set }
}

/// Routes in-app dictation sessions between Apple Speech and Qwen3 ASR Realtime
/// based on `SpeechRecognitionSettingsStore.selectedEngine`.
///
/// When Qwen3 ASR is selected and an `audioCapture` + buffered `AppleSpeechDictationEngine`
/// are supplied, the switcher owns the session's `AudioSessionFIFO` so network, auth, or
/// balance/quota failures fall back to on-device Apple Speech for that session without
/// losing captured audio or mutating the user's saved engine preference.
@MainActor
final class MobileSwitchingSpeechEngine: @MainActor ASREngine, MobileASREngineFailureReporting,
    MobileASREngineRoutingReporting, MobileASREngineVolumeReporting
{
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile",
        category: "MobileSwitchingSpeechEngine"
    )

    var name: String {
        settingsStore.selectedEngine.displayName
    }

    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)? {
        didSet {
            (appleEngine as? any MobileASREngineVolumeReporting)?.onVolumeUpdate = { [weak self] level in
                guard self?.activeBackend == .appleSpeech, self?.bufferedSession == nil else { return }
                self?.onVolumeUpdate?(level)
            }
            (qwenEngine as? any MobileASREngineVolumeReporting)?.onVolumeUpdate = { [weak self] level in
                guard self?.activeBackend == .qwenRealtime, self?.bufferedSession == nil else { return }
                self?.onVolumeUpdate?(level)
            }
        }
    }

    private final class BufferedSession: @unchecked Sendable {
        let id: String
        let generation = UUID()
        let startedAt = ProcessInfo.processInfo.systemUptime
        private let lock = NSLock()
        private var currentFIFO: AudioSessionFIFO
        private var stopped = false
        var fallbackTask: Task<Void, Never>?

        init(id: String, fifo: AudioSessionFIFO) {
            self.id = id
            self.currentFIFO = fifo
        }

        var isStopped: Bool {
            lock.withLock { stopped }
        }

        var fifo: AudioSessionFIFO {
            lock.withLock { currentFIFO }
        }

        func appendSamples(_ samples: [Float]) -> Bool {
            lock.withLock {
                guard !stopped else { return true }
                return currentFIFO.append(samples)
            }
        }

        func markStoppedAndSeal() -> Bool {
            let fifoToSeal: AudioSessionFIFO? = lock.withLock {
                guard !stopped else { return nil }
                stopped = true
                return currentFIFO
            }
            guard let fifoToSeal else { return false }
            fifoToSeal.sealEnd()
            return true
        }

        func swapFIFOForFallback(
            consumedSamples: [Float],
            makeFIFO: () -> AudioSessionFIFO
        ) -> AudioSessionFIFO {
            lock.withLock {
                let fallbackFIFO = makeFIFO()
                if !consumedSamples.isEmpty {
                    _ = fallbackFIFO.append(consumedSamples)
                }
                let remaining = currentFIFO.drainRemainingImmediately()
                if !remaining.isEmpty {
                    _ = fallbackFIFO.append(remaining)
                }
                if stopped {
                    fallbackFIFO.sealEnd()
                }
                currentFIFO = fallbackFIFO
                return fallbackFIFO
            }
        }
    }

    private let settingsStore: SpeechRecognitionSettingsStore
    private let audioCapture: (any ASRAudioCapturing)?
    private let appleEngine: any ASREngine
    private let bufferedAppleEngine: AppleSpeechDictationEngine?
    private let qwenEngine: any ASREngine
    private let bufferedQwenEngine: QwenRealtimeDictationEngine?
    private let resolveFallbackTargets:
        @MainActor () async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets
    private let configuration: AppleSpeechDictationEngine.Configuration

    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation
    private var volumeRelay: ThrottledVolumeRelay?
    private var activeBackend: MobileDictationEngine?
    private var bufferedSession: BufferedSession?
    private var forwardTasks: [Task<Void, Never>] = []
    private var isTornDown = false

    init(
        settingsStore: SpeechRecognitionSettingsStore,
        appleEngine: any ASREngine,
        qwenEngine: any ASREngine,
        audioCapture: (any ASRAudioCapturing)? = nil,
        configuration: AppleSpeechDictationEngine.Configuration = .default,
        resolveFallbackTargets: (
            @MainActor () async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets
        )? = nil
    ) {
        self.settingsStore = settingsStore
        self.audioCapture = audioCapture
        self.appleEngine = appleEngine
        self.bufferedAppleEngine = appleEngine as? AppleSpeechDictationEngine
        self.qwenEngine = qwenEngine
        self.bufferedQwenEngine = qwenEngine as? QwenRealtimeDictationEngine
        self.configuration = configuration
        self.resolveFallbackTargets =
            resolveFallbackTargets ?? {
                try await settingsStore.prepareRoutingTargets(
                    allowsDownload: false,
                    allowSecondaryDownload: false
                )
            }
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()

        self.volumeRelay = ThrottledVolumeRelay(interval: configuration.volumeThrottleInterval) { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.bufferedSession != nil else { return }
                self.onVolumeUpdate?(level)
            }
        }

        forwardStreams(from: .appleSpeech, engine: appleEngine)
        forwardStreams(from: .qwenRealtime, engine: qwenEngine)
    }

    func prepare() async throws {
        guard !isTornDown else { throw CancellationError() }
        switch settingsStore.selectedEngine {
        case .appleSpeech:
            try await appleEngine.prepare()
        case .qwenRealtime:
            try await qwenEngine.prepare()
        }
    }

    func start(sessionId: String) async throws {
        guard !isTornDown else { throw CancellationError() }
        cancel()
        let selected = settingsStore.selectedEngine
        if selected == .qwenRealtime,
            let audioCapture,
            let bufferedQwenEngine,
            bufferedAppleEngine != nil
        {
            try await startBufferedQwenWithAppleFallback(
                sessionId: sessionId,
                audioCapture: audioCapture,
                qwenEngine: bufferedQwenEngine
            )
            return
        }

        activeBackend = selected
        do {
            try await backendEngine(for: selected).start(sessionId: sessionId)
        } catch {
            if activeBackend == selected {
                activeBackend = nil
            }
            throw error
        }
    }

    func stop() {
        if let session = bufferedSession {
            guard session.markStoppedAndSeal() else { return }
            audioCapture?.stop()
            volumeRelay?.endSession(generation: session.generation)
            if let activeBackend {
                backendEngine(for: activeBackend).stop()
            }
            return
        }

        guard let activeBackend else { return }
        backendEngine(for: activeBackend).stop()
    }

    func cancel() {
        if let session = bufferedSession {
            bufferedSession = nil
            session.fallbackTask?.cancel()
            audioCapture?.stop()
            volumeRelay?.endSession(generation: session.generation)
            session.fifo.abort()
        }
        guard let activeBackend else { return }
        self.activeBackend = nil
        backendEngine(for: activeBackend).cancel()
    }

    func resetAudio() async throws {
        cancel()
        try await appleEngine.resetAudio()
        try await qwenEngine.resetAudio()
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        cancel()
        volumeRelay?.stopAll()
        forwardTasks.forEach { $0.cancel() }
        forwardTasks.removeAll()
        appleEngine.teardown()
        qwenEngine.teardown()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    func routingTelemetry(for sessionId: String) -> DictationRoutingTelemetry? {
        (appleEngine as? any MobileASREngineRoutingReporting)?.routingTelemetry(for: sessionId)
    }

    // MARK: - Buffered Qwen Session with Lossless Apple Speech Fallback

    private func startBufferedQwenWithAppleFallback(
        sessionId: String,
        audioCapture: any ASRAudioCapturing,
        qwenEngine: QwenRealtimeDictationEngine
    ) async throws {
        let session = BufferedSession(id: sessionId, fifo: configuration.makeAudioFIFO())
        bufferedSession = session
        activeBackend = .qwenRealtime

        volumeRelay?.beginSession(generation: session.generation)
        do {
            try await audioCapture.start { [weak self, weak session, volumeRelay] result in
                switch result {
                case .success(let frame):
                    volumeRelay?.publish(frame.level, generation: session?.generation ?? UUID())
                    guard let session else { return }
                    if !session.appendSamples(frame.samples) {
                        Task { @MainActor [weak self, weak session] in
                            guard let self, let session, self.bufferedSession === session else { return }
                            self.failBufferedSession(
                                session, message: AudioSessionFIFO.FIFOError.backlogExceeded.localizedDescription)
                        }
                    }
                case .failure(let error):
                    Task { @MainActor [weak self, weak session] in
                        guard let self, let session, self.bufferedSession === session else { return }
                        self.failBufferedSession(session, message: error.localizedDescription)
                    }
                }
            }
        } catch {
            volumeRelay?.endSession(generation: session.generation)
            if bufferedSession === session {
                bufferedSession = nil
                activeBackend = nil
            }
            session.fifo.abort(with: error)
            throw error
        }

        guard bufferedSession === session else {
            audioCapture.stop()
            volumeRelay?.endSession(generation: session.generation)
            throw CancellationError()
        }

        qwenEngine.startBuffered(
            sessionId: session.id,
            startedAt: session.startedAt,
            fifo: session.fifo,
            onReady: nil,
            onFailure: { [weak self, weak session] error, didStartConsuming, consumedSamples in
                guard let self, let session else { return }
                self.fallbackFromQwenToApple(
                    for: session,
                    qwenError: error,
                    didStartConsuming: didStartConsuming,
                    consumedSamples: consumedSamples
                )
            }
        )
    }

    private func fallbackFromQwenToApple(
        for session: BufferedSession,
        qwenError: any Error,
        didStartConsuming: Bool,
        consumedSamples: [Float]
    ) {
        guard bufferedSession === session, let bufferedAppleEngine else { return }
        Self.logger.warning(
            "event=mobile_qwen_fallback_to_apple session=\(session.id.prefix(8), privacy: .public) consumed=\(consumedSamples.count) error=\(qwenError.localizedDescription, privacy: .public)"
        )

        let handoffFIFO: AudioSessionFIFO
        if didStartConsuming {
            handoffFIFO = session.swapFIFOForFallback(
                consumedSamples: consumedSamples,
                makeFIFO: { configuration.makeAudioFIFO() }
            )
        } else {
            handoffFIFO = session.fifo
        }

        activeBackend = .appleSpeech
        session.fallbackTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session, self.bufferedSession === session else { return }
            do {
                let targets = try await self.resolveFallbackTargets()
                guard self.bufferedSession === session, !Task.isCancelled else { return }
                try bufferedAppleEngine.startBuffered(
                    sessionId: session.id,
                    startedAt: session.startedAt,
                    targets: targets,
                    fifo: handoffFIFO,
                    onReady: {},
                    onStartupFailure: { [weak self, weak session] appleError in
                        guard let self, let session else { return }
                        self.failBufferedSession(session, message: appleError.localizedDescription)
                    }
                )
            } catch {
                self.failBufferedSession(session, message: qwenError.localizedDescription)
            }
        }
    }

    private func failBufferedSession(_ session: BufferedSession, message: String) {
        guard bufferedSession === session else { return }
        cancel()
        failureContinuation.yield(MobileASREngineFailure(sessionId: session.id, message: message))
    }

    private func backendEngine(for engine: MobileDictationEngine) -> any ASREngine {
        switch engine {
        case .appleSpeech: appleEngine
        case .qwenRealtime: qwenEngine
        }
    }

    private func forwardStreams(from backend: MobileDictationEngine, engine: any ASREngine) {
        let results = engine.resultStream
        forwardTasks.append(
            Task { [weak self] in
                for await result in results {
                    guard let self, self.activeBackend == backend else { continue }
                    if result.isFinal {
                        if let session = self.bufferedSession {
                            self.bufferedSession = nil
                            self.audioCapture?.stop()
                            self.volumeRelay?.endSession(generation: session.generation)
                        }
                        self.activeBackend = nil
                    }
                    self.resultContinuation.yield(result)
                }
            }
        )

        if let failureReporter = engine as? any MobileASREngineFailureReporting {
            let failures = failureReporter.failureStream
            forwardTasks.append(
                Task { [weak self] in
                    for await failure in failures {
                        guard let self, self.activeBackend == backend else { continue }
                        if let session = self.bufferedSession {
                            self.bufferedSession = nil
                            self.audioCapture?.stop()
                            self.volumeRelay?.endSession(generation: session.generation)
                        }
                        self.activeBackend = nil
                        self.failureContinuation.yield(failure)
                    }
                }
            )
        }
    }
}
