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
                finalizeTimeout: .seconds(5)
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

        fifo.sealEnd()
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
        engine.startBuffered(
            sessionId: "session-missing-key",
            startedAt: ProcessInfo.processInfo.systemUptime,
            fifo: fifo,
            onFailure: { error in
                startupError = error
            }
        )

        for _ in 0..<40 where startupError == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(startupError as? QwenRealtimeEngineError == .missingAPIKey)
        #expect(fifo.totalReceivedSamples == 0)
        engine.teardown()
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func fallbackPreservesCapturedAudioAndSelectedEngine(keyboard: Bool) async throws {
        let suiteName = "QwenFallbackTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SpeechRecognitionSettingsStore(defaults: defaults)
        settings.selectedEngine = .qwenRealtime
        settings.selectedLanguage = .chineseSimplified
        let connection = MockRealtimeConnection()
        let transport: any QwenRealtimeTransport =
            keyboard
            ? MockRealtimeTransport(connection: connection)
            : FailingRealtimeTransport(error: QwenRealtimeEngineError.connectionTimedOut)
        let capture = FakeAudioCapture()
        let apple = FakeAppleSpeechBackend(finalTextByLocale: ["zh-CN": "offline rescue"])
        let engine = SwitchingSpeechEngine(
            settingsStore: settings, audioCapture: capture, recognitionBackend: apple,
            legacyEngine: keyboard
                ? LegacySFSpeechDictationEngine(dictionary: StaticDictionaryProvider(entries: [])) : nil,
            qwenEngine: QwenRealtimeDictationEngine(
                credentialStore: QwenASRCredentialStore(secretStore: StaticSecretStore(apiKey: "sk-test")),
                transport: transport, configuration: .init(chunkSampleCount: 160)),
            resolveTargets: { _ in
                .init(primary: .init(language: .chineseSimplified, locale: Locale(identifier: "zh-CN")), secondary: nil)
            })
        defer { engine.teardown() }
        try await engine.start(sessionId: "fallback")
        if keyboard {
            connection.enqueueInbound(#"{"type":"session.created"}"#)
            _ = try await connection.nextSentMessage()
        }
        let spoken = [Float](repeating: 0.3, count: keyboard ? 160 : 320)
        capture.emit(samples: spoken)
        if keyboard {
            _ = try await connection.nextSentMessage()
            connection.enqueueInbound(#"{"type":"error","error":{"code":"Arrearage","message":"Account overdue"}}"#)
        }
        engine.stop()
        let final = await engine.resultStream.first { $0.isFinal }
        #expect(final?.text == "offline rescue")
        #expect(apple.sessions.first?.fedSamples == spoken)
        #expect(settings.selectedEngine == .qwenRealtime)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func switchingEngineRoutesPrepareAndStartToSelectedBackend() async throws {
        let suiteName = "SwitchingEngineTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let settings = SpeechRecognitionSettingsStore(defaults: defaults)
        settings.selectedEngine = .qwenRealtime
        let connection = MockRealtimeConnection()
        let apple = FakeAppleSpeechBackend(finalTextByLocale: ["en-US": "from apple"])
        let capture = FakeAudioCapture()
        var preparedApple = 0
        let switcher = SwitchingSpeechEngine(
            settingsStore: settings, audioCapture: capture, recognitionBackend: apple,
            qwenEngine: QwenRealtimeDictationEngine(
                credentialStore: QwenASRCredentialStore(secretStore: StaticSecretStore(apiKey: "sk-test")),
                transport: MockRealtimeTransport(connection: connection)),
            resolveTargets: { purpose in
                if purpose == .prepare { preparedApple += 1 }
                return .init(primary: .init(language: .englishUS, locale: Locale(identifier: "en-US")), secondary: nil)
            })
        defer { switcher.teardown() }
        try await switcher.prepare()
        #expect(preparedApple == 0)
        try await switcher.start(sessionId: "s1")
        connection.enqueueInbound(#"{"type":"session.created"}"#)
        _ = try await connection.nextSentMessage()
        capture.emit(samples: [0.25])
        switcher.stop()
        for _ in 0..<3 { _ = try await connection.nextSentMessage() }
        connection.enqueueInbound(
            #"{"type":"conversation.item.input_audio_transcription.completed","transcript":"from qwen"}"#)
        let first = await switcher.resultStream.first { $0.isFinal }
        #expect(first?.sessionId == "s1")
        #expect(first?.text == "from qwen")
        #expect(apple.sessions.isEmpty)

        settings.selectedEngine = .appleSpeech
        try await switcher.prepare()
        #expect(preparedApple == 1)
        try await switcher.start(sessionId: "s2")
        capture.emit(samples: [0.5])
        switcher.stop()
        let second = await switcher.resultStream.first { $0.isFinal }
        #expect(second?.sessionId == "s2")
        #expect(second?.text == "from apple")
        #expect(capture.started.count == 2)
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
