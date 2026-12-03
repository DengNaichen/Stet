import Foundation
import StetCore
import Testing
@testable import StetMobile

struct QwenRealtimeDictationEngineTests {
    @Test func protocolUsesBeijingEndpointAndRealtimeHeaders() {
        #expect(
            QwenRealtimeProtocol.beijingEndpoint.absoluteString
                == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime"
        )
        let headers = QwenRealtimeProtocol.headers(apiKey: "sk-test")
        #expect(headers["Authorization"] == "Bearer sk-test")
        #expect(headers["OpenAI-Beta"] == "realtime=v1")
    }

    @Test func sessionUpdateDisablesServerVADAndEncodesCorpus() throws {
        let jsonText = try QwenRealtimeProtocol.sessionUpdateJSON(
            corpusText: "Stet, DashScope, Qwen3",
            eventID: "evt_fixed"
        )
        let data = try #require(jsonText.data(using: .utf8))
        let payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let session = try #require(payload["session"] as? [String: Any])
        let transcription = try #require(session["input_audio_transcription"] as? [String: Any])
        let corpus = try #require(transcription["corpus"] as? [String: Any])

        #expect(payload["event_id"] as? String == "evt_fixed")
        #expect(payload["type"] as? String == "session.update")
        #expect(session["input_audio_format"] as? String == "pcm")
        #expect(session["sample_rate"] as? Int == 16_000)
        #expect(session["turn_detection"] is NSNull)
        #expect(transcription["language"] == nil)
        #expect(corpus["text"] as? String == "Stet, DashScope, Qwen3")
    }

    @Test func pcm16ConversionClampsAndEncodesLittleEndian() {
        let data = QwenRealtimeProtocol.pcm16Data(from: [-2.0, -1.0, 0.0, 1.0, 2.0, .nan])
        #expect(data.count == 12)

        let values: [Int16] = data.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: Int16.self)
            return buffer.map { Int16(littleEndian: $0) }
        }
        #expect(values == [-32_768, -32_768, 0, 32_767, 32_767, 0])
    }

    @Test func serverEventDecoderParsesPartialCompletedAndErrors() {
        let partial = QwenRealtimeProtocol.decodeServerEvent(
            from:
                #"{"type":"conversation.item.input_audio_transcription.text","text":"你好","stash":"世界","language":"zh"}"#
        )
        #expect(partial == .partial(text: "你好", stash: "世界", language: "zh"))

        let completed = QwenRealtimeProtocol.decodeServerEvent(
            from:
                #"{"type":"conversation.item.input_audio_transcription.completed","transcript":"你好 world","language":"zh"}"#
        )
        #expect(completed == .completed(transcript: "你好 world", language: "zh"))

        let errorEvent = QwenRealtimeProtocol.decodeServerEvent(
            from: #"{"type":"error","error":{"code":"invalid_api_key","message":"Invalid API key"}}"#
        )
        #expect(errorEvent == .error(code: "invalid_api_key", message: "Invalid API key"))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func bufferedSessionStreamsAudioEmitsPartialAndCommitsOnStop() async throws {
        let connection = MockRealtimeConnection()
        let transport = MockRealtimeTransport(connection: connection)
        let secretStore = StaticSecretStore(apiKey: "sk-beijing")
        let dictionary = StaticDictionaryProvider(entries: ["Stet", "Qwen3"])
        let engine = QwenRealtimeDictationEngine(
            dictionary: dictionary,
            credentialStore: QwenASRCredentialStore(secretStore: secretStore),
            transport: transport,
            configuration: QwenRealtimeDictationEngine.Configuration(
                endpoint: QwenRealtimeProtocol.beijingEndpoint,
                chunkSampleCount: 160,
                finalizeTimeout: .seconds(5),
                volumeThrottleInterval: .milliseconds(20),
                maxFIFOBufferSeconds: 10
            )
        )

        var ready = false
        let fifo = AudioSessionFIFO()
        engine.startBuffered(
            sessionId: "session-1",
            startedAt: ProcessInfo.processInfo.systemUptime,
            fifo: fifo,
            onReady: { ready = true }
        )

        connection.enqueueInbound(#"{"type":"session.created","session":{"id":"sess_1"}}"#)
        let updateMessage = try await connection.nextSentMessage()
        #expect(updateMessage.contains(#""type":"session.update""#))
        #expect(updateMessage.contains("Stet, Qwen3"))
        #expect(ready)

        fifo.append([Float](repeating: 0.25, count: 160))
        let appendMessage = try await connection.nextSentMessage()
        #expect(appendMessage.contains(#""type":"input_audio_buffer.append""#))

        connection.enqueueInbound(
            #"{"type":"conversation.item.input_audio_transcription.text","text":"测试 ","stash":"Qwen3","language":"zh"}"#
        )

        var iterator = engine.resultStream.makeAsyncIterator()
        let partial = await iterator.next()
        #expect(partial?.isFinal == false)
        #expect(partial?.text == "测试 Qwen3")
        #expect(partial?.languageCode == "zh")

        engine.stop()
        let commitMessage = try await connection.nextSentMessage()
        let finishMessage = try await connection.nextSentMessage()
        #expect(commitMessage.contains(#""type":"input_audio_buffer.commit""#))
        #expect(finishMessage.contains(#""type":"session.finish""#))

        connection.enqueueInbound(
            #"{"type":"conversation.item.input_audio_transcription.completed","transcript":"测试 Qwen3 Realtime","language":"zh"}"#
        )

        let finalResult = await iterator.next()
        #expect(finalResult?.isFinal == true)
        #expect(finalResult?.text == "测试 Qwen3 Realtime")
        #expect(finalResult?.languageCode == "zh")
        #expect((finalResult?.metrics?.audioDuration ?? 0) > 0)

        engine.teardown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func missingAPIKeyReportsActionableFailure() async {
        let transport = MockRealtimeTransport(connection: MockRealtimeConnection())
        let engine = QwenRealtimeDictationEngine(
            credentialStore: QwenASRCredentialStore(secretStore: StaticSecretStore(apiKey: nil)),
            transport: transport
        )

        let fifo = AudioSessionFIFO()
        var startupError: (any Error)?
        var consumed = false
        engine.startBuffered(
            sessionId: "session-missing-key",
            startedAt: ProcessInfo.processInfo.systemUptime,
            fifo: fifo,
            onFailure: { error, didStartConsuming, _ in
                startupError = error
                consumed = didStartConsuming
            }
        )

        for _ in 0..<40 where startupError == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(startupError as? QwenRealtimeEngineError == .missingAPIKey)
        #expect(!consumed)
        engine.teardown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func keyboardEngineFallsBackToAppleSpeechWhenQwenQuotaOrNetworkFails() async throws {
        let suiteName = "KeyboardQwenFallbackTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = SpeechRecognitionSettingsStore(defaults: defaults)
        settingsStore.selectedEngine = .qwenRealtime
        settingsStore.selectedLanguage = .chineseSimplified

        let qwenConnection = MockRealtimeConnection()
        let qwenEngine = QwenRealtimeDictationEngine(
            credentialStore: QwenASRCredentialStore(secretStore: StaticSecretStore(apiKey: "sk-empty-balance")),
            transport: MockRealtimeTransport(connection: qwenConnection),
            configuration: QwenRealtimeDictationEngine.Configuration(chunkSampleCount: 160)
        )
        let capture = StubKeyboardCapture()
        let appleBackend = StubAppleBackend(finalText: "fallback from apple")
        let target = SpeechRecognitionSettingsStore.PreparedRoutingTargets(
            primary: .init(language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
            secondary: nil
        )
        let hybrid = KeyboardHybridSpeechEngine(
            settingsStore: settingsStore,
            audioCapture: capture,
            recognitionBackend: appleBackend,
            qwenEngine: qwenEngine,
            resolveTargets: { target }
        )

        try await hybrid.start(sessionId: "kbd-fallback")
        qwenConnection.enqueueInbound(#"{"type":"session.created"}"#)
        _ = try await qwenConnection.nextSentMessage()  // session.update

        let spoken = [Float](repeating: 0.3, count: 160)
        capture.emit(samples: spoken)
        _ = try await qwenConnection.nextSentMessage()  // input_audio_buffer.append

        // Simulate DashScope returning an Arrearage / balance exhausted error mid-session.
        qwenConnection.enqueueInbound(
            #"{"type":"error","error":{"code":"Arrearage","message":"Account overdue"}}"#
        )
        hybrid.stop()

        var final: ASRResult?
        for await result in hybrid.resultStream where result.isFinal {
            final = result
            break
        }
        #expect(final?.isFinal == true)
        #expect(final?.text == "fallback from apple")
        #expect(appleBackend.receivedSampleCount == 160)
        #expect(settingsStore.selectedEngine == .qwenRealtime)

        hybrid.teardown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func mobileSwitchingEngineFallsBackToAppleSpeechWithoutLosingAudio() async throws {
        let suiteName = "MobileQwenFallbackTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = SpeechRecognitionSettingsStore(defaults: defaults)
        settingsStore.selectedEngine = .qwenRealtime
        settingsStore.selectedLanguage = .chineseSimplified

        let failingTransport = FailingRealtimeTransport(error: QwenRealtimeEngineError.connectionTimedOut)
        let capture = StubAppAudioCapture()
        let appleBackend = StubAppleBackend(finalText: "apple offline rescue")
        let appleEngine = AppleSpeechDictationEngine(
            settingsStore: settingsStore,
            audioCapture: capture,
            allowsAssetDownload: false,
            recognitionBackend: appleBackend
        )
        let qwenEngine = QwenRealtimeDictationEngine(
            audioCapture: capture,
            credentialStore: QwenASRCredentialStore(secretStore: StaticSecretStore(apiKey: "sk-beijing")),
            transport: failingTransport
        )
        let target = SpeechRecognitionSettingsStore.PreparedRoutingTargets(
            primary: .init(language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
            secondary: nil
        )
        let switcher = MobileSwitchingSpeechEngine(
            settingsStore: settingsStore,
            appleEngine: appleEngine,
            qwenEngine: qwenEngine,
            audioCapture: capture,
            resolveFallbackTargets: { target }
        )

        try await switcher.start(sessionId: "app-fallback")
        capture.emit(samples: [Float](repeating: 0.2, count: 320))
        switcher.stop()

        var final: ASRResult?
        for await result in switcher.resultStream where result.isFinal {
            final = result
            break
        }
        #expect(final?.isFinal == true)
        #expect(final?.text == "apple offline rescue")
        #expect(appleBackend.receivedSampleCount == 320)
        #expect(settingsStore.selectedEngine == .qwenRealtime)

        switcher.teardown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func switchingEngineRoutesPrepareAndStartToSelectedBackend() async throws {
        let suiteName = "SwitchingEngineTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settingsStore = SpeechRecognitionSettingsStore(defaults: defaults)
        settingsStore.selectedEngine = .qwenRealtime

        let apple = StubASREngine(name: "Apple Speech")
        let qwen = StubASREngine(name: "Qwen3 ASR")
        let switcher = MobileSwitchingSpeechEngine(
            settingsStore: settingsStore,
            appleEngine: apple,
            qwenEngine: qwen
        )

        try await switcher.prepare()
        #expect(apple.prepareCount == 0)
        #expect(qwen.prepareCount == 1)

        try await switcher.start(sessionId: "s1")
        #expect(qwen.startedSessionIDs == ["s1"])
        #expect(apple.startedSessionIDs.isEmpty)

        qwen.emit(ASRResult(sessionId: "s1", text: "from qwen", isFinal: true))
        var iterator = switcher.resultStream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first?.text == "from qwen")

        settingsStore.selectedEngine = .appleSpeech
        try await switcher.start(sessionId: "s2")
        #expect(apple.startedSessionIDs == ["s2"])

        apple.emit(ASRResult(sessionId: "s2", text: "from apple", isFinal: true))
        let second = await iterator.next()
        #expect(second?.text == "from apple")

        switcher.teardown()
    }

    @Test func validateAPIKeySucceedsOnSessionCreatedAndRejectsAuthError() async throws {
        let okConnection = MockRealtimeConnection()
        okConnection.enqueueInbound(#"{"type":"session.created"}"#)
        try await URLSessionQwenRealtimeTransport.validateAPIKey(
            "sk-ok",
            transport: MockRealtimeTransport(connection: okConnection)
        )

        let badConnection = MockRealtimeConnection()
        badConnection.enqueueInbound(#"{"type":"error","error":{"code":"invalid_api_key","message":"Unauthorized"}}"#)
        await #expect(throws: QwenRealtimeEngineError.invalidAPIKey) {
            try await URLSessionQwenRealtimeTransport.validateAPIKey(
                "sk-bad",
                transport: MockRealtimeTransport(connection: badConnection)
            )
        }
    }
}

private nonisolated final class MockRealtimeTransport: QwenRealtimeTransport, @unchecked Sendable {
    private let connection: MockRealtimeConnection

    init(connection: MockRealtimeConnection) {
        self.connection = connection
    }

    func connect(url _: URL, headers _: [String: String]) async throws -> any QwenRealtimeTransportConnection {
        connection
    }
}

private nonisolated final class MockRealtimeConnection: QwenRealtimeTransportConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var inboundQueue: [Result<String, any Error>] = []
    private var inboundWaiter: CheckedContinuation<String, any Error>?
    private var sentQueue: [String] = []
    private var sentWaiter: CheckedContinuation<String, any Error>?
    private var closed = false

    func enqueueInbound(_ text: String) {
        let waiter: CheckedContinuation<String, any Error>? = lock.withLock {
            if let current = inboundWaiter {
                inboundWaiter = nil
                return current
            }
            inboundQueue.append(.success(text))
            return nil
        }
        waiter?.resume(returning: text)
    }

    func nextSentMessage() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let immediate: String? = lock.withLock {
                if !sentQueue.isEmpty {
                    return sentQueue.removeFirst()
                }
                sentWaiter = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    func send(text: String) async throws {
        let waiter: CheckedContinuation<String, any Error>? = lock.withLock {
            if let current = sentWaiter {
                sentWaiter = nil
                return current
            }
            sentQueue.append(text)
            return nil
        }
        waiter?.resume(returning: text)
    }

    func receive() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<String, any Error>? = lock.withLock {
                    if !inboundQueue.isEmpty {
                        return inboundQueue.removeFirst()
                    }
                    if closed {
                        return .failure(CancellationError())
                    }
                    inboundWaiter = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let pending: CheckedContinuation<String, any Error>? = lock.withLock {
                let current = inboundWaiter
                inboundWaiter = nil
                return current
            }
            pending?.resume(throwing: CancellationError())
        }
    }

    func close() {
        let pending: CheckedContinuation<String, any Error>? = lock.withLock {
            closed = true
            let current = inboundWaiter
            inboundWaiter = nil
            return current
        }
        pending?.resume(throwing: CancellationError())
    }
}

private nonisolated final class FailingRealtimeTransport: QwenRealtimeTransport, @unchecked Sendable {
    let error: any Error

    init(error: any Error) {
        self.error = error
    }

    func connect(url _: URL, headers _: [String: String]) async throws -> any QwenRealtimeTransportConnection {
        throw error
    }
}

@MainActor
private final class StubKeyboardCapture: KeyboardAudioCapturing {
    private var handler: KeyboardAudioHandler?

    func prepare() async throws {}

    func start(generation _: UUID, handler: @escaping KeyboardAudioHandler) async throws {
        self.handler = handler
    }

    func stop(generation _: UUID) {
        handler = nil
    }

    func reset() async throws {
        handler = nil
    }

    func teardown() {
        handler = nil
    }

    func emit(samples: [Float]) {
        handler?(.success(ASRAudioFrame(samples: samples, level: 0.5)))
    }
}

private nonisolated final class StubAppAudioCapture: ASRAudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ASRAudioFrameHandler?

    func prepare() async throws {}

    func start(handler: @escaping ASRAudioFrameHandler) async throws {
        lock.withLock { self.handler = handler }
    }

    func stop() {
        lock.withLock { handler = nil }
    }

    func reset() async throws {
        stop()
    }

    func teardown() {
        stop()
    }

    func emit(samples: [Float]) {
        let current = lock.withLock { handler }
        current?(.success(ASRAudioFrame(samples: samples, level: 0.5)))
    }
}

private nonisolated final class StubAppleBackend: AppleSpeechRecognitionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let finalText: String
    private var fedSamples = 0

    init(finalText: String) {
        self.finalText = finalText
    }

    var receivedSampleCount: Int {
        lock.withLock { fedSamples }
    }

    func makeSession(locale _: Locale) -> any AppleSpeechRecognitionSession {
        StubAppleSession(finalText: finalText) { [weak self] count in
            self?.lock.withLock { self?.fedSamples += count }
        }
    }
}

private nonisolated final class StubAppleSession: AppleSpeechRecognitionSession, @unchecked Sendable {
    let updates: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>
    private let continuation: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>.Continuation
    private let finalText: String
    private let onFeed: @Sendable (Int) -> Void

    init(finalText: String, onFeed: @escaping @Sendable (Int) -> Void) {
        self.finalText = finalText
        self.onFeed = onFeed
        (updates, continuation) = AsyncThrowingStream.makeStream()
    }

    func start() async throws {}

    func feed(samples: [Float]) throws {
        onFeed(samples.count)
    }

    func finalizeAndFinish() async throws {
        continuation.yield(AppleSpeechPartialUpdate(text: finalText, isFinal: true))
        continuation.finish()
    }

    func cancelAndFinishNow() async {
        continuation.finish()
    }
}

private nonisolated struct StaticSecretStore: DictationSecretStore {
    let apiKey: String?

    func loadString(forAccount _: String) throws -> String? { apiKey }
    func saveString(_: String, forAccount _: String) throws {}
    func deleteString(forAccount _: String) throws {}
}

private nonisolated struct StaticDictionaryProvider: DictionaryTermsProviding {
    let entries: [String]

    func loadEntries() -> [String] { entries }
    func loadIsEnabled() -> Bool { true }
}

@MainActor
private final class StubASREngine: @MainActor ASREngine, MobileASREngineFailureReporting {
    let name: String
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)?

    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private(set) var prepareCount = 0
    private(set) var startedSessionIDs: [String] = []

    init(name: String) {
        self.name = name
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()
    }

    func prepare() async throws {
        prepareCount += 1
    }

    func start(sessionId: String) async throws {
        startedSessionIDs.append(sessionId)
    }

    func stop() {}
    func cancel() {}
    func resetAudio() async throws {}
    func teardown() {
        resultContinuation.finish()
        failureContinuation.finish()
    }

    func emit(_ result: ASRResult) {
        resultContinuation.yield(result)
    }
}
