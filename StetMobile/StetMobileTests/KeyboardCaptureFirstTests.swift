import Foundation
import StetCore
import Testing

@testable import StetMobile

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct KeyboardCaptureFirstTests {
    @Test
    func recordsWhileTargetsAndAnalyzerArePendingAndReplaysInOrder() async throws {
        let capture = ControlledKeyboardCapture()
        let analyzer = ControlledKeyboardAnalyzer()
        let targets = GatedKeyboardTargets()
        let engine = makeEngine(capture, analyzer: analyzer, resolveTargets: targets.resolve)
        defer { engine.teardown() }

        var results = engine.resultStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "ordered") }
        let attempt = try #require(await capture.nextAttempt())
        try #require(await targets.requested.next() != nil)
        attempt.emit([0, 1])
        attempt.acknowledge()
        try await start.value
        #expect(analyzer.fedSamples.isEmpty)

        targets.release()
        try #require(await analyzer.started.next() != nil)
        attempt.emit([2, 3, 4])
        #expect(analyzer.fedSamples.isEmpty)
        analyzer.finishStarting()
        try #require(await analyzer.fed.next() != nil)

        attempt.emit([5, 6])
        engine.stop()
        attempt.emit([99])

        let result = try #require(await nextFinal(&results))
        #expect(result.sessionId == "ordered")
        #expect(analyzer.fedSamples == [0, 1, 2, 3, 4, 5, 6])
        #expect(capture.stopped == [attempt.generation])
        #expect(targets.calls == 1)
        #expect(engine.routingTelemetry(for: "ordered")?.routingReason == .singleLanguageBypass)
        let orderedLanguage = engine.routingTelemetry(for: "ordered")?.routedLanguageCode
        #expect(orderedLanguage != nil)
        #expect(result.languageCode == orderedLanguage)
    }

    @Test(arguments: [false, true])
    func analyzerStartupFailureHandsOriginalPCMToLegacy(stopBeforeFallback: Bool) async throws {
        let capture = ControlledKeyboardCapture()
        let analyzer = ControlledKeyboardAnalyzer()
        let legacy = RecordingLegacyRecognizer()
        let engine = makeEngine(capture, analyzer: analyzer, legacy: legacy)
        defer { engine.teardown() }

        var results = engine.resultStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "fallback") }
        let attempt = try #require(await capture.nextAttempt())
        try #require(await analyzer.started.next() != nil)
        attempt.acknowledge()
        try await start.value
        attempt.emit([0, 1, 2])
        attempt.emit([3, 4])

        if stopBeforeFallback { engine.stop() }
        analyzer.finishStarting(throwing: TestAudioError.analyzer)
        try #require(await legacy.opened.next() != nil)
        if !stopBeforeFallback {
            attempt.emit([5, 6])
            engine.stop()
        }
        attempt.emit([99])

        let result = try #require(await nextFinal(&results))
        #expect(result.text == "legacy transcript")
        #expect(result.sessionId == "fallback")
        #expect(analyzer.fedSamples.isEmpty)
        #expect(legacy.samples == (stopBeforeFallback ? [0, 1, 2, 3, 4] : [0, 1, 2, 3, 4, 5, 6]))
        #expect(legacy.ended == 1)
        #expect(capture.started == [attempt.generation])
        #expect(capture.stopped == [attempt.generation])
        #expect(engine.routingTelemetry(for: "fallback")?.routingReason == .legacyRecognizerFallback)
        let fallbackLanguage = engine.routingTelemetry(for: "fallback")?.routedLanguageCode
        #expect(fallbackLanguage != nil)
        #expect(result.languageCode == fallbackLanguage)
    }

    @Test
    func stopDuringWebStartupSealsImmediatelyAndStillDrains() async throws {
        let capture = ControlledKeyboardCapture()
        let analyzer = ControlledKeyboardAnalyzer()
        let targets = GatedKeyboardTargets()
        let engine = makeEngine(capture, analyzer: analyzer, resolveTargets: targets.resolve)
        defer { engine.teardown() }

        var results = engine.resultStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "short") }
        let attempt = try #require(await capture.nextAttempt())
        attempt.emit([1, 2])
        engine.stop()
        try await start.value
        #expect(capture.stopped == [attempt.generation])
        attempt.acknowledge()
        attempt.emit([3])

        targets.release()
        try #require(await analyzer.started.next() != nil)
        analyzer.finishStarting()
        let result = try #require(await nextFinal(&results))
        #expect(result.metrics?.audioDuration == 2 / ASRAudioFrame.sampleRate)
        #expect(analyzer.fedSamples == [1, 2])
    }

    @Test
    func cancelledStartupCannotAcknowledgeFailOrFeedNextGeneration() async throws {
        let capture = ControlledKeyboardCapture()
        let legacy = RecordingLegacyRecognizer()
        let targets = GatedKeyboardTargets()
        let engine = makeEngine(
            capture, legacy: legacy,
            resolveTargets: {
                if targets.calls == 0 { return try await targets.resolve() }
                throw TestAudioError.analyzer
            })
        defer { engine.teardown() }

        var results = engine.resultStream.makeAsyncIterator()
        let oldStart = Task { try await engine.start(sessionId: "reused") }
        let old = try #require(await capture.nextAttempt())
        try #require(await targets.requested.next() != nil)
        old.emit([99])
        oldStart.cancel()
        engine.cancel()

        let newStart = Task { try await engine.start(sessionId: "reused") }
        let current = try #require(await capture.nextAttempt())
        try #require(await legacy.opened.next() != nil)
        old.acknowledge()
        old.emit([98])
        old.interrupt()
        targets.release()
        await #expect(throws: CancellationError.self) { try await oldStart.value }
        #expect(capture.stopped == [old.generation])
        #expect(current.generation != old.generation)

        current.acknowledge()
        try await newStart.value
        current.emit([0, 1])
        engine.stop()
        let result = try #require(await nextFinal(&results))
        #expect(result.sessionId == "reused")
        #expect(legacy.samples == [0, 1])
        #expect(legacy.ended == 1)
    }

    @Test
    func staleLegacyResultCannotCompleteARepeatedSessionID() async throws {
        let capture = ControlledKeyboardCapture()
        let legacy = RecordingLegacyRecognizer()
        let engine = makeEngine(capture, legacy: legacy, resolveTargets: { throw TestAudioError.analyzer })
        defer { engine.teardown() }

        var results = engine.resultStream.makeAsyncIterator()
        let firstStart = Task { try await engine.start(sessionId: "reused") }
        let first = try #require(await capture.nextAttempt())
        first.acknowledge()
        try await firstStart.value
        try #require(await legacy.opened.next() != nil)
        let oldCallback = try #require(legacy.callbacks.first)
        engine.cancel()

        let secondStart = Task { try await engine.start(sessionId: "reused") }
        let second = try #require(await capture.nextAttempt())
        second.acknowledge()
        try await secondStart.value
        try #require(await legacy.opened.next() != nil)
        oldCallback(.init(text: "stale transcript", isFinal: true), nil)
        second.emit([1])
        engine.stop()

        let result = try #require(await nextFinal(&results))
        #expect(result.text == "legacy transcript")
        #expect(legacy.samples == [1])
    }

    @Test
    func previousAnalyzerCleanupDoesNotDelayNewCapture() async throws {
        let capture = ControlledKeyboardCapture()
        let releaseCleanup = KeyboardTestSignal<Void>()
        let previous = ControlledKeyboardAnalyzer(cancelGate: releaseCleanup)
        let current = ControlledKeyboardAnalyzer()
        let engine = makeEngine(capture, analyzer: SequencedKeyboardAnalyzers([previous, current]))
        defer {
            releaseCleanup.send(())
            engine.teardown()
        }

        var results = engine.resultStream.makeAsyncIterator()
        let firstStart = Task { try await engine.start(sessionId: "old-analyzer") }
        let first = try #require(await capture.nextAttempt())
        first.acknowledge()
        try await firstStart.value
        try #require(await previous.started.next() != nil)
        previous.finishStarting()
        first.emit([99])
        try #require(await previous.fed.next() != nil)

        engine.cancel()
        try #require(await previous.cancelling.next() != nil)
        let secondStart = Task { try await engine.start(sessionId: "new-analyzer") }
        let second = try #require(await capture.nextAttempt())
        second.emit([0, 1])
        second.acknowledge()
        try await secondStart.value
        first.emit([98])
        releaseCleanup.send(())

        try #require(await current.started.next() != nil)
        engine.stop()
        current.finishStarting()
        let final = try #require(await nextFinal(&results))
        #expect(final.sessionId == "new-analyzer")
        #expect(current.fedSamples == [0, 1])
    }

    @Test
    func analyzerInputFailureAfterStartupDoesNotReplayThroughLegacy() async throws {
        let capture = ControlledKeyboardCapture()
        let analyzer = ControlledKeyboardAnalyzer(acceptsInput: false)
        let legacy = RecordingLegacyRecognizer()
        let engine = makeEngine(capture, analyzer: analyzer, legacy: legacy)
        defer { engine.teardown() }

        var failures = engine.failureStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "analyzer-runtime-failure") }
        let attempt = try #require(await capture.nextAttempt())
        attempt.acknowledge()
        try await start.value
        try #require(await analyzer.started.next() != nil)
        analyzer.finishStarting()
        attempt.emit([0, 1])

        let failure = try #require(await failures.next())
        #expect(failure.sessionId == "analyzer-runtime-failure")
        #expect(legacy.callbacks.isEmpty)
        #expect(capture.stopped == [attempt.generation])
    }

    @Test
    func captureStartupFailureDoesNotOpenLegacyOrRetryCapture() async throws {
        let capture = ControlledKeyboardCapture()
        let analyzer = ControlledKeyboardAnalyzer()
        let legacy = RecordingLegacyRecognizer()
        let engine = makeEngine(capture, analyzer: analyzer, legacy: legacy)
        defer { engine.teardown() }

        let start = Task { try await engine.start(sessionId: "capture-failed") }
        let attempt = try #require(await capture.nextAttempt())
        try #require(await analyzer.started.next() != nil)
        attempt.rejectStartup()
        await #expect(throws: TestAudioError.capture) { try await start.value }
        #expect(legacy.callbacks.isEmpty)
        #expect(capture.started == [attempt.generation])
        #expect(capture.stopped == [attempt.generation])
    }

    @Test
    func missingPCMClosesCaptureWhileBackendIsStillPending() async throws {
        let capture = ControlledKeyboardCapture()
        let targets = GatedKeyboardTargets()
        let configuration = AppleSpeechDictationEngine.Configuration(
            routingPolicy: .default, maxUnconsumedSamples: 16_000,
            firstFrameTimeout: .milliseconds(40), lidStopBudget: .milliseconds(400),
            analyzerStartTimeout: .seconds(8), volumeThrottleInterval: .milliseconds(40)
        )
        let engine = makeEngine(capture, configuration: configuration, resolveTargets: targets.resolve)
        defer { engine.teardown() }

        var failures = engine.failureStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "no-audio") }
        let attempt = try #require(await capture.nextAttempt())
        attempt.acknowledge()
        try await start.value

        let failure = try #require(await failures.next())
        #expect(failure.sessionId == "no-audio")
        #expect(failure.message == AppleSpeechDictationEngine.EngineError.noAudioFrames.localizedDescription)
        #expect(capture.stopped == [attempt.generation])
    }

    @Test
    func backendDeadlineReleasesActiveCapture() async throws {
        let capture = ControlledKeyboardCapture()
        let targets = GatedKeyboardTargets()
        let engine = makeEngine(
            capture, backendStartupTimeout: .milliseconds(150), resolveTargets: targets.resolve)
        defer { engine.teardown() }

        var failures = engine.failureStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "backend-timeout") }
        let attempt = try #require(await capture.nextAttempt())
        attempt.acknowledge()
        try await start.value
        attempt.emit([0])

        let failure = try #require(await failures.next())
        #expect(failure.sessionId == "backend-timeout")
        #expect(failure.message == AppleSpeechDictationEngine.EngineError.analyzerStartTimedOut.localizedDescription)
        #expect(capture.stopped == [attempt.generation])
    }

    @Test
    func overflowAbortsWhileBackendStillPending() async throws {
        let capture = ControlledKeyboardCapture()
        let targets = GatedKeyboardTargets()
        let configuration = AppleSpeechDictationEngine.Configuration(
            routingPolicy: .default, maxUnconsumedSamples: 4,
            firstFrameTimeout: .seconds(5), lidStopBudget: .milliseconds(400),
            analyzerStartTimeout: .seconds(8), volumeThrottleInterval: .milliseconds(40)
        )
        let engine = makeEngine(capture, configuration: configuration, resolveTargets: targets.resolve)
        defer { engine.teardown() }

        var failures = engine.failureStream.makeAsyncIterator()
        let start = Task { try await engine.start(sessionId: "overflow") }
        let attempt = try #require(await capture.nextAttempt())
        attempt.acknowledge()
        try await start.value
        attempt.emit([0, 1, 2, 3])
        attempt.emit([4])

        let failure = try #require(await failures.next())
        #expect(failure.sessionId == "overflow")
        #expect(failure.message == AudioSessionFIFO.FIFOError.backlogExceeded.localizedDescription)
        #expect(capture.stopped == [attempt.generation])
    }

    private func makeEngine(
        _ capture: ControlledKeyboardCapture,
        analyzer: any AppleSpeechRecognitionBackend = ControlledKeyboardAnalyzer(),
        legacy: RecordingLegacyRecognizer? = nil,
        configuration: AppleSpeechDictationEngine.Configuration = .default,
        backendStartupTimeout: Duration = .seconds(15),
        resolveTargets: @escaping @MainActor () async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets =
            {
                keyboardTestTargets
            }
    ) -> KeyboardHybridSpeechEngine {
        let legacy = legacy ?? RecordingLegacyRecognizer()
        return KeyboardHybridSpeechEngine(
            settingsStore: SpeechRecognitionSettingsStore(),
            audioCapture: capture,
            recognitionBackend: analyzer,
            legacyRecognition: legacy.open,
            configuration: configuration,
            backendStartupTimeout: backendStartupTimeout,
            resolveTargets: resolveTargets
        )
    }

    private func nextFinal(_ results: inout AsyncStream<ASRResult>.AsyncIterator) async -> ASRResult? {
        while let result = await results.next() {
            if result.isFinal { return result }
        }
        return nil
    }
}

private let keyboardTestTargets = SpeechRecognitionSettingsStore.PreparedRoutingTargets(
    primary: .init(language: .englishUS, locale: Locale(identifier: "en-US")), secondary: nil)

private nonisolated enum TestAudioError: Error {
    case analyzer
    case capture
}

@MainActor
private final class GatedKeyboardTargets {
    let requested = KeyboardTestSignal<Void>()
    private let gate = KeyboardTestSignal<Void>()
    private(set) var calls = 0

    func resolve() async throws -> SpeechRecognitionSettingsStore.PreparedRoutingTargets {
        calls += 1
        requested.send(())
        _ = await gate.next()
        try Task.checkCancellation()
        return keyboardTestTargets
    }

    func release() { gate.send(()) }
}

@MainActor
private final class ControlledKeyboardCapture: KeyboardAudioCapturing {
    @MainActor
    final class Attempt {
        let generation: UUID
        private let handler: KeyboardAudioHandler
        private let outcome: AsyncThrowingStream<Void, any Error>
        private let continuation: AsyncThrowingStream<Void, any Error>.Continuation

        init(generation: UUID, handler: @escaping KeyboardAudioHandler) {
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

        func emit(_ samples: [Float]) {
            handler(.success(ASRAudioFrame(samples: samples, level: 0.5)))
        }

        func interrupt() { handler(.failure(TestAudioError.capture)) }
    }

    private let attempts = KeyboardTestSignal<Attempt>()
    private var current: Attempt?
    private(set) var started: [UUID] = []
    private(set) var stopped: [UUID] = []

    func prepare() async throws {}

    func start(generation: UUID, handler: @escaping KeyboardAudioHandler) async throws {
        let attempt = Attempt(generation: generation, handler: handler)
        current = attempt
        started.append(generation)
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

@MainActor
private final class RecordingLegacyRecognizer {
    let opened = KeyboardTestSignal<Void>()
    private(set) var samples: [Float] = []
    private(set) var ended = 0
    private(set) var callbacks: [LegacySFSpeechDictationEngine.RecognitionHandler] = []

    func open(
        language: SpeechRecognitionLanguage, handler: @escaping LegacySFSpeechDictationEngine.RecognitionHandler
    ) throws -> LegacySFSpeechDictationEngine.RecognitionInput {
        callbacks.append(handler)
        opened.send(())
        return .init(
            locale: Locale(identifier: language.localeIdentifier),
            append: { [weak self] in self?.samples.append(contentsOf: $0) },
            endAudio: { [weak self] in
                self?.ended += 1
                Task { @MainActor in handler(.init(text: "legacy transcript", isFinal: true), nil) }
            },
            cancel: {}
        )
    }
}

private nonisolated final class SequencedKeyboardAnalyzers: AppleSpeechRecognitionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [ControlledKeyboardAnalyzer]

    init(_ sessions: [ControlledKeyboardAnalyzer]) { self.sessions = sessions }

    func makeSession(locale: Locale) -> any AppleSpeechRecognitionSession {
        lock.withLock { sessions.removeFirst() }
    }
}

private nonisolated final class ControlledKeyboardAnalyzer:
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

    init(cancelGate: KeyboardTestSignal<Void>? = nil, acceptsInput: Bool = true) {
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

    func feed(samples: [Float]) throws {
        guard acceptsInput else { throw TestAudioError.analyzer }
        lock.withLock { self.samples.append(contentsOf: samples) }
        fed.send(())
    }

    func finalizeAndFinish() async throws {
        results.yield(.init(text: "analyzer transcript", isFinal: true))
        results.finish()
    }

    func cancelAndFinishNow() async {
        results.finish()
        cancelling.send(())
        _ = await cancelGate?.next()
    }
}

private nonisolated struct KeyboardTestSignal<Value: Sendable>: Sendable {
    private let stream: AsyncStream<Value>
    private let continuation: AsyncStream<Value>.Continuation

    init() { (stream, continuation) = AsyncStream.makeStream() }

    func send(_ value: Value) { continuation.yield(value) }

    func next() async -> Value? {
        var iterator = stream.makeAsyncIterator()
        return await iterator.next()
    }
}
