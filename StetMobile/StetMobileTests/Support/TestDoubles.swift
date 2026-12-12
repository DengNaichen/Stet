import Foundation
import StetCore
@testable import StetMobile

final class FakeASREngine: ASREngine, MobileASREngineFailureReporting {
    enum StartMode {
        case immediate
        case suspended
    }

    let name = "Fake ASR"
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    let startCalls: AsyncStream<String>

    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation
    private let startCallContinuation: AsyncStream<String>.Continuation
    private let startMode: StartMode
    private var suspendedStartContinuation: CheckedContinuation<Void, Never>?

    private(set) var prepareCallCount = 0
    private(set) var stopCallCount = 0
    private(set) var resetAudioCallCount = 0
    private(set) var teardownCallCount = 0
    private(set) var startedSessionIds: [String] = []

    init(startMode: StartMode = .immediate) {
        self.startMode = startMode
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
        (startCalls, startCallContinuation) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        prepareCallCount += 1
    }

    func start(sessionId: String) async throws {
        startedSessionIds.append(sessionId)
        startCallContinuation.yield(sessionId)
        guard startMode == .suspended else { return }
        await withCheckedContinuation { continuation in
            suspendedStartContinuation = continuation
        }
    }

    func stop() {
        stopCallCount += 1
    }

    func resetAudio() async throws {
        resetAudioCallCount += 1
    }

    func teardown() {
        teardownCallCount += 1
        resultContinuation.finish()
        failureContinuation.finish()
        startCallContinuation.finish()
    }

    func resumeStart() {
        suspendedStartContinuation?.resume()
        suspendedStartContinuation = nil
    }

    func emitFinal(
        sessionId: String,
        text: String,
        metrics: ASRMetrics? = nil,
        languageCode: String? = nil
    ) {
        resultContinuation.yield(
            ASRResult(
                sessionId: sessionId,
                text: text,
                isFinal: true,
                metrics: metrics,
                languageCode: languageCode
            )
        )
    }

    func emitFailure(sessionId: String?, message: String) {
        failureContinuation.yield(
            MobileASREngineFailure(sessionId: sessionId, message: message)
        )
    }
}

nonisolated final class TestASRAudioCaptureHardware:
    ASRAudioCaptureHardware, @unchecked Sendable
{
    private struct State {
        var isRunning = false
        var prepareCount = 0
        var rebuildCount = 0
        var teardownCount = 0
        var handler: ASRAudioFrameHandler?
        var rebuildContinuations: [CheckedContinuation<Void, Never>] = []
    }

    let rebuildStarts: AsyncStream<Void>
    let rebuildFinishes: AsyncStream<Void>

    private let rebuildStartContinuation: AsyncStream<Void>.Continuation
    private let rebuildFinishContinuation: AsyncStream<Void>.Continuation
    private let suspendsRebuilds: Bool
    private let routeResolution: ASRAudioRouteResolution
    private let lock = NSLock()
    private var state = State()

    init(
        suspendsRebuilds: Bool = false,
        routeResolution: ASRAudioRouteResolution = .preferredInputActive
    ) {
        self.suspendsRebuilds = suspendsRebuilds
        self.routeResolution = routeResolution
        (rebuildStarts, rebuildStartContinuation) = AsyncStream.makeStream()
        (rebuildFinishes, rebuildFinishContinuation) = AsyncStream.makeStream()
    }

    var prepareResolution: ASRAudioRouteResolution {
        routeResolution
    }

    var isRunning: Bool {
        lock.withLock { state.isRunning }
    }

    var prepareCount: Int {
        lock.withLock { state.prepareCount }
    }

    var rebuildCount: Int {
        lock.withLock { state.rebuildCount }
    }

    var teardownCount: Int {
        lock.withLock { state.teardownCount }
    }

    func prepare(frameHandler: @escaping ASRAudioFrameHandler) async throws
        -> ASRAudioRouteResolution
    {
        lock.withLock {
            state.prepareCount += 1
            state.isRunning = true
            state.handler = frameHandler
        }
        return routeResolution
    }

    func rebuild(frameHandler: @escaping ASRAudioFrameHandler) async throws
        -> ASRAudioRouteResolution
    {
        lock.withLock {
            state.rebuildCount += 1
            state.isRunning = true
            state.handler = frameHandler
        }
        if suspendsRebuilds {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    state.rebuildContinuations.append(continuation)
                }
                rebuildStartContinuation.yield()
            }
        } else {
            rebuildStartContinuation.yield()
        }
        rebuildFinishContinuation.yield()
        return routeResolution
    }

    func teardown() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            state.teardownCount += 1
            state.isRunning = false
            state.handler = nil
            defer { state.rebuildContinuations.removeAll() }
            return state.rebuildContinuations
        }
        for continuation in continuations {
            continuation.resume()
        }
        rebuildStartContinuation.finish()
        rebuildFinishContinuation.finish()
    }

    func emit(_ result: Result<ASRAudioFrame, ASRAudioCaptureError>) {
        let handler = lock.withLock { state.handler }
        handler?(result)
    }

    func resumeNextRebuild() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !state.rebuildContinuations.isEmpty else { return nil }
            return state.rebuildContinuations.removeFirst()
        }
        continuation?.resume()
    }
}

nonisolated enum TestAudioError: Error {
    case analyzer
    case capture
}

@MainActor
final class FakeAudioCapture: ASRAudioCapturing {
    @MainActor
    final class Attempt {
        let generation: UUID
        private let handler: ASRCaptureHandler
        private let outcome: AsyncThrowingStream<Void, any Error>
        private let continuation: AsyncThrowingStream<Void, any Error>.Continuation

        init(generation: UUID, handler: @escaping ASRCaptureHandler) {
            self.generation = generation
            self.handler = handler
            (outcome, continuation) = AsyncThrowingStream.makeStream()
        }

        func awaitAcknowledgement() async throws {
            var iterator = outcome.makeAsyncIterator()
            _ = try await iterator.next()
            try Task.checkCancellation()
        }

        func acknowledge() { continuation.finish() }
        func rejectStartup() { continuation.finish(throwing: TestAudioError.capture) }
        func cancel() { continuation.finish(throwing: CancellationError()) }

        func emit(_ samples: [Float], level: Float = 0.5) {
            handler(.success(ASRAudioFrame(samples: samples, level: level)))
        }

        func interrupt() { handler(.failure(TestAudioError.capture)) }
    }

    private let automatic: Bool

    init(automatic: Bool = true) { self.automatic = automatic }

    func emit(samples: [Float], level: Float = 0.5) { current?.emit(samples, level: level) }

    private let attempts = KeyboardTestSignal<Attempt>()
    private var current: Attempt?
    private(set) var started: [UUID] = []
    private(set) var stopped: [UUID] = []

    func prepare() async throws {}

    func start(generation: UUID, handler: @escaping ASRCaptureHandler) async throws {
        let attempt = Attempt(generation: generation, handler: handler)
        current = attempt
        started.append(generation)
        if automatic { return }
        attempts.send(attempt)
        try await attempt.awaitAcknowledgement()
    }

    func stop(generation: UUID) {
        guard current?.generation == generation else { return }
        stopped.append(generation)
        current?.cancel()
        current = nil
    }

    func reset() async throws {}
    func teardown() {}

    func nextAttempt() async -> Attempt? { await attempts.next() }
}

nonisolated final class FakeRecognitionSession:
    AppleSpeechRecognitionBackend, AppleSpeechRecognitionSession, @unchecked Sendable
{
    let started = KeyboardTestSignal<Void>()
    let fed = KeyboardTestSignal<Void>()
    let cancelling = KeyboardTestSignal<Void>()
    let updates: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>
    private let results: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>.Continuation
    private let startup: AsyncThrowingStream<Void, any Error>
    private let startupContinuation: AsyncThrowingStream<Void, any Error>.Continuation
    private let lock = NSLock()
    private let cancelGate: KeyboardTestSignal<Void>?
    private let acceptsInput: Bool
    private var samples: [Float] = []

    var fedSamples: [Float] { lock.withLock { samples } }

    private let finalText: String

    init(
        finalText: String = "analyzer transcript", cancelGate: KeyboardTestSignal<Void>? = nil,
        acceptsInput: Bool = true
    ) {
        self.finalText = finalText
        self.cancelGate = cancelGate
        self.acceptsInput = acceptsInput
        (updates, results) = AsyncThrowingStream.makeStream()
        (startup, startupContinuation) = AsyncThrowingStream.makeStream()
    }

    func makeSession(locale: Locale) -> any AppleSpeechRecognitionSession { self }

    func start() async throws {
        started.send(())
        var iterator = startup.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    }

    func finishStarting(throwing error: (any Error)? = nil) { startupContinuation.finish(throwing: error) }

    func resumeCancel() { cancelGate?.send(()) }

    func feed(samples: [Float]) throws {
        guard acceptsInput else { throw TestAudioError.analyzer }
        lock.withLock { self.samples.append(contentsOf: samples) }
        fed.send(())
    }

    func finalizeAndFinish() async throws {
        if !finalText.isEmpty { results.yield(.init(text: finalText, isFinal: true)) }
        results.finish()
    }

    func cancelAndFinishNow() async {
        results.finish()
        cancelling.send(())
        if let cancelGate {
            // Teardown may run inside the already cancelled analyzer startup task.
            // Keep the gate closed until the test releases it explicitly.
            _ = await Task.detached { await cancelGate.next() }.value
        }
    }
}

nonisolated struct KeyboardTestSignal<Value: Sendable>: Sendable {
    private let stream: AsyncStream<Value>
    private let continuation: AsyncStream<Value>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func send(_ value: Value) { continuation.yield(value) }

    func next() async -> Value? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}

nonisolated final class FakeAppleSpeechBackend: AppleSpeechRecognitionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let finalTextByLocale: [String: String]
    private let suspendFirstCancel: Bool
    private var sequence: [FakeRecognitionSession]
    private var locales: [String] = []
    private var created: [FakeRecognitionSession] = []
    var createdLocales: [String] { lock.withLock { locales } }
    var sessions: [FakeRecognitionSession] { lock.withLock { created } }

    init(
        finalTextByLocale: [String: String] = [:], suspendFirstCancel: Bool = false,
        sequence: [FakeRecognitionSession] = []
    ) {
        self.sequence = sequence
        self.finalTextByLocale = finalTextByLocale
        self.suspendFirstCancel = suspendFirstCancel
    }

    func makeSession(locale: Locale) -> any AppleSpeechRecognitionSession {
        lock.withLock {
            let id = locale.identifier
            locales.append(id)
            let session: FakeRecognitionSession
            if sequence.isEmpty {
                session = FakeRecognitionSession(
                    finalText: finalTextByLocale[id] ?? "",
                    cancelGate: suspendFirstCancel && created.isEmpty ? KeyboardTestSignal<Void>() : nil)
                session.finishStarting()
            } else {
                session = sequence.removeFirst()
            }
            created.append(session)
            return session
        }
    }
}

nonisolated final class LockedFrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        lock.withLock { value }
    }

    var isEmpty: Bool {
        lock.withLock { value == 0 }
    }

    func increment() {
        lock.withLock { value += 1 }
    }
}
