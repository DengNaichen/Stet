import AVFoundation
import Foundation
import StetAI
import StetCore
import Testing

@testable import Stet

private func makeSettingsStore(
    provider: DictationProvider = .openAI,
    transcriptionProvider: DictationProvider? = nil,
    rewriteProvider: DictationProvider? = nil,
    rewriteEnabled: Bool = false,
    apiKey: String? = "sk-test",
    openAIAPIKey: String? = nil,
    groqAPIKey: String? = nil,
    transcriptionPrimaryLanguage: String = "en",
    transcriptionSecondaryLanguage: String? = nil,
    preferredSpellings: [String] = []
) throws -> DictationSettingsStore {
    let defaults = TestSupport.makeUserDefaults()
    let secretStore = TestSecretStore()
    let selectedTranscriptionProvider = transcriptionProvider ?? provider
    let selectedRewriteProvider = rewriteProvider ?? selectedTranscriptionProvider
    defaults.set(selectedTranscriptionProvider.rawValue, forKey: MacPreferences.transcriptionProvider)
    defaults.set(transcriptionPrimaryLanguage, forKey: MacPreferences.transcriptionPrimaryLanguage)
    if let transcriptionSecondaryLanguage {
        defaults.set(transcriptionSecondaryLanguage, forKey: MacPreferences.transcriptionSecondaryLanguage)
    }

    if let openAIAPIKey {
        try secretStore.saveString(openAIAPIKey, forAccount: "openai.api_key")
    }

    if let groqAPIKey {
        try secretStore.saveString(groqAPIKey, forAccount: "groq.api_key")
    }

    if let apiKey, openAIAPIKey == nil, groqAPIKey == nil {
        try secretStore.saveString(
            apiKey,
            forAccount: selectedTranscriptionProvider == .openAI ? "openai.api_key" : "groq.api_key"
        )
    }

    let store = DictationSettingsStore(defaults: defaults, secretStore: secretStore)
    store.rewriteSettings.selectedProvider = selectedRewriteProvider
    store.rewriteSettings.isRewriteEnabled = rewriteEnabled
    if !preferredSpellings.isEmpty {
        store.savePersonalDictionaryEnabled(true)
        store.savePersonalDictionary(preferredSpellings)
    }

    return store
}

private func makeDictationService(
    _ store: DictationSettingsStore,
    _ direct: TestTranscriptionService,
    _ rewrite: RecordingRewriteService = RecordingRewriteService(),
    capture: any AudioCaptureService,
    audience: (@Sendable () async -> AppAudience)? = nil,
    processor: (any AudioPostProcessing)? = nil,
    recorder: NoHotwordTranscriptRecorder? = nil
) -> ConfigurableSpeechService {
    let record: (@Sendable (String) async -> Void)?
    if let recorder {
        record = { await recorder.record($0) }
    } else {
        record = nil
    }
    return ConfigurableSpeechService(
        settingsStore: store,
        pipelineFactory: DictationPipelineFactory(
            makeLocalTranscriptionService: { direct },
            makeRewriteService: { _, _ in rewrite },
            recordsNoHotwordTranscript: recorder != nil
        ),
        audienceProvider: audience,
        audioPostProcessor: processor,
        captureService: capture,
        recordNoHotwordTranscript: record
    )
}

private func makeProcessedAudioResult(
    processedURL: URL,
    sourceURL: URL? = nil,
    duration: TimeInterval? = 1.2,
    shouldDiscardAsNoSpeech: Bool = false
) -> AudioPostProcessingResult {
    AudioPostProcessingResult(
        url: processedURL,
        duration: duration,
        cleanupURLs: Array(Set([processedURL, sourceURL].compactMap { $0 })),
        shouldDiscardAsNoSpeech: shouldDiscardAsNoSpeech
    )
}

@Suite("Configurable Speech Service", .serialized)
struct ConfigurableSpeechServiceTests {
    @Test(.timeLimit(.minutes(1)))
    func cancellationDuringTargetLookupDoesNotStartRewrite() async throws {
        let store = try makeSettingsStore(rewriteEnabled: true)
        let (prewarmed, prewarmContinuation) = AsyncStream<Void>.makeStream()
        let (lookupStarted, lookupContinuation) = AsyncStream<Void>.makeStream()
        defer {
            prewarmContinuation.finish()
            lookupContinuation.finish()
        }
        let gate = TestSuspensionGate(onWait: { lookupContinuation.yield() })
        let direct = TestTranscriptionService(result: "old transcript")
        let rewrite = RecordingRewriteService(onPrewarm: { prewarmContinuation.yield() })
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }),
            audienceProvider: {
                if await direct.callCount() > 0 { await gate.wait() }
                return .ai
            },
            captureService: TestAudioCaptureService(audioFileURL: try TestSupport.makeAudioFile())
        )
        try await service.startRecordingAndActivate()
        // Synchronize with the actual events; runner scheduling is not part of this contract.
        var warmups = prewarmed.makeAsyncIterator()
        try #require(await warmups.next() != nil)
        let stop = Task { try await service.stopRecording() }
        var lookups = lookupStarted.makeAsyncIterator()
        try #require(await lookups.next() != nil)
        await service.cancelRecording()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func cancelledTranscriptionCannotClearRestartedCapture(fails: Bool) async throws {
        let store = try makeSettingsStore()
        let (transcriptionStarted, startedContinuation) = AsyncStream<Void>.makeStream()
        let gate = TestSuspensionGate(onWait: { startedContinuation.yield() })
        let direct = TestTranscriptionService(result: "old")
        await direct.setGate(gate)
        let source = try TestSupport.makeAudioFile()
        let capture = TestAudioCaptureService(audioFileURL: source)
        let service = makeDictationService(
            store, direct, capture: capture,
            processor: TestAudioPostProcessor(result: .passthrough(url: source, duration: nil)))
        try await service.startRecordingAndActivate()
        let oldStop = Task {
            defer { startedContinuation.finish() }
            return try await service.stopRecording()
        }
        var starts = transcriptionStarted.makeAsyncIterator()
        try #require(await starts.next() != nil)
        await service.cancelRecording()
        // ASR is still blocked; starting the next microphone must not wait for it.
        try await service.startRecordingAndActivate()
        if fails { await direct.setOutcome(.failure(TestError.expected)) }
        await gate.open()
        do {
            _ = try await oldStop.value
            Issue.record("Cancelled processing returned a transcript")
        } catch {}
        await direct.setOutcome(.success("new"))
        let result = try await service.stopRecording()
        #expect(result.text == "new")
        #expect(await capture.counts().start == 2)
    }

    @Test func restartWaitsForCancelledMicrophoneStartupAndTeardown() async throws {
        let store = try makeSettingsStore()
        let startGate = TestSuspensionGate()
        let cancelGate = TestSuspensionGate()
        let capture = TestAudioCaptureService(
            audioFileURL: try TestSupport.makeAudioFile(), startGate: startGate, cancelGate: cancelGate
        )
        let direct = TestTranscriptionService(result: "new")
        let service = makeDictationService(store, direct, capture: capture)
        let first = Task { try await service.startRecordingAndActivate() }
        try #require(await TestSupport.eventuallyAsync { await startGate.hasWaiter })
        let cancel = Task { await service.cancelRecording() }
        try #require(await TestSupport.eventuallyAsync { await startGate.observedCancellation })
        let second = Task { try await service.startRecordingAndActivate() }
        await startGate.open()
        try #require(await TestSupport.eventuallyAsync { await cancelGate.hasWaiter })
        #expect(await capture.counts().start == 1)
        await cancelGate.open()
        await cancel.value
        await #expect(throws: CancellationError.self) { try await first.value }
        try await second.value
        #expect(await capture.counts().start == 2)
        #expect(await capture.counts().activate == 1)
        #expect(try await service.stopRecording().text == "new")
    }

    @Test func cancellationDrainsDelayedStopBeforeRecorderReuseAndDeletesItsAudio() async throws {
        let store = try makeSettingsStore()
        let stopGate = TestSuspensionGate()
        let source = try TestSupport.makeAudioFile()
        let capture = TestAudioCaptureService(audioFileURL: source, stopGate: stopGate)
        let direct = TestTranscriptionService(result: "new")
        let service = makeDictationService(store, direct, capture: capture)
        try await service.startRecordingAndActivate()
        let stop = Task { try await service.stopRecording() }
        try #require(await TestSupport.eventuallyAsync { await stopGate.hasWaiter })
        let cancel = Task { await service.cancelRecording() }
        try #require(await TestSupport.eventuallyAsync { await stopGate.observedCancellation })
        let restart = Task { try await service.startRecordingAndActivate() }
        #expect(await capture.counts().start == 1)
        #expect(await capture.counts().cancel == 0)
        await stopGate.open()
        await cancel.value
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(!FileManager.default.fileExists(atPath: source.path))
        try await restart.value
        #expect(await capture.counts().start == 2)
        await service.cancelRecording()
    }

    @Test func cancelDuringPostProcessingDeletesAllOwnedAudio() async throws {
        let store = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let source = try TestSupport.makeAudioFile()
        let processed = try TestSupport.makeAudioFile()
        let gate = TestSuspensionGate()
        let direct = TestTranscriptionService(result: "unused")
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            audioPostProcessor: TestAudioPostProcessor(
                result: .rewritten(sourceURL: source, rewrittenURL: processed, duration: 1),
                onProcessAudioFile: { await gate.wait() }
            ),
            captureService: TestAudioCaptureService(audioFileURL: source)
        )
        try await service.startRecordingAndActivate()
        let stop = Task { try await service.stopRecording() }
        try #require(await TestSupport.eventuallyAsync(timeout: .seconds(3)) { await gate.hasWaiter })
        await service.cancelRecording()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(!FileManager.default.fileExists(atPath: processed.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(await direct.callCount() == 0)
    }

    @Test func cancelDuringCaptureStoppedCallbackDeletesSourceAudio() async throws {
        let store = try makeSettingsStore()
        let source = try TestSupport.makeAudioFile()
        let gate = TestSuspensionGate()
        let direct = TestTranscriptionService(result: "unused")
        let service = makeDictationService(store, direct, capture: TestAudioCaptureService(audioFileURL: source))
        try await service.startRecordingAndActivate()
        let stop = Task { try await service.stopRecording(onCaptureStopped: { await gate.wait() }) }
        try #require(await TestSupport.eventuallyAsync(timeout: .seconds(3)) { await gate.hasWaiter })
        await service.cancelRecording()
        await gate.open()
        await #expect(throws: CancellationError.self) { try await stop.value }
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(await direct.callCount() == 0)
    }

    private actor LevelLog {
        private var levels: [Double] = []

        func append(_ level: Double) {
            levels.append(level)
        }

        func snapshot() -> [Double] {
            levels
        }
    }

    private actor EventLog {
        private var events: [String] = []

        func append(_ event: String) {
            events.append(event)
        }

        func snapshot() -> [String] {
            events
        }
    }

    @Test func byokWithoutSessionAllowsLocalTranscriptionWhenRewriteIsDisabled() async throws {
        let defaults = TestSupport.makeUserDefaults()
        defaults.set(DictationProvider.openAI.rawValue, forKey: MacPreferences.transcriptionProvider)

        let store = DictationSettingsStore(
            defaults: defaults,
            secretStore: TestSecretStore()
        )

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { TestTranscriptionService(result: "test") },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            captureService: TestAudioCaptureService(audioFileURL: try TestSupport.makeAudioFile())
        )

        try await service.startRecording()
        await service.cancelRecording()
    }

    @Test func missingLocalModelFailsBeforeCaptureStarts() async throws {
        let store = try makeSettingsStore(
            rewriteProvider: .openAI,
            openAIAPIKey: "sk-test"
        )
        let capture = TestAudioCaptureService(audioFileURL: try TestSupport.makeAudioFile())
        let missingAssets = [URL(fileURLWithPath: "/tmp/funasr-encoder-f16.gguf")]
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: {
                    throw FunASRNanoModelError.missingAssets(missingAssets)
                },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            captureService: capture
        )

        await #expect(throws: FunASRNanoModelError.missingAssets(missingAssets)) {
            try await service.startRecording()
        }

        let counts = await capture.counts()
        #expect(counts.start == 0)
    }

    @Test func defaultCaptureServiceFactoryIsNotInvokedUntilRecordingStarts() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let factory = CountingAudioCaptureFactory(audioFileURL: audioFileURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureServiceFactory: {
                factory.makeCaptureService()
            }
        )

        #expect(factory.invocationCount == 0)
        _ = await service.makeAudioLevelStream()
        #expect(factory.invocationCount == 0)

        try await service.startRecording()

        #expect(factory.invocationCount == 1)
        await service.cancelRecording()
    }

    @MainActor
    @Test func preparedSessionRejectsReentryAndKeepsRecorderCancellable() async throws {
        let url = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: url) }
        let capture = TestAudioCaptureService(audioFileURL: url)
        let service = makeDictationService(
            try makeSettingsStore(), TestTranscriptionService(result: "source"), capture: capture)
        let clock = TestClock()
        let session = DictationSession(speechService: service, fallbackSleep: { try await clock.sleep(for: $0) })
        session.startCapture(activateWhenReady: false)
        #expect(await clock.nextSleep() == .seconds(1))
        let firstID = session.captureSessionID
        session.startCapture()
        #expect(session.captureSessionID == firstID)
        #expect(session.hasPreparedCapture)
        #expect(session.state == .starting)
        #expect(await capture.counts().start == 1)
        await clock.advance(by: .seconds(1))
        try #require(await TestSupport.eventually { session.state == .listening })
        #expect(await capture.counts().activate == 1)
        session.cancel()
        try #require(await TestSupport.eventually { !session.isReleasingCapture })
        #expect(await capture.counts().cancel == 1)
        #expect(session.state == .idle)
        try await service.startRecording()
        #expect(await capture.counts().start == 2)
        await service.cancelRecording()
    }

    @Test func startRecordingCanBeCalledOnlyOnceUntilStopOrCancel() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(store, direct, rewrite, capture: capture, audience: { .ai })

        try await service.startRecording()
        await #expect(throws: SpeechServiceError.alreadyRecording) {
            try await service.startRecording()
        }

        #expect(await capture.counts().start == 1)
        await service.cancelRecording()
    }

    @Test func cancelRecordingClearsPipelineAndPreventsStop() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        await service.cancelRecording()

        #expect(await capture.counts().cancel == 1)
        await #expect(throws: SpeechServiceError.notRecording) {
            try await service.stopRecording()
        }
    }

    @Test func activateRecordingWindowForwardsToCaptureService() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        try await service.activateRecordingWindow()

        #expect(await capture.counts().activate == 1)

        await service.cancelRecording()
    }

    @Test func audioLevelStreamSurvivesMultipleRecordingSessions() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(store, direct, rewrite, capture: capture)

        let levelLog = LevelLog()
        let stream = await service.makeAudioLevelStream()
        let levelTask = Task<Void, Never> {
            for await level in stream {
                await levelLog.append(level)
            }
        }
        defer { levelTask.cancel() }

        try await service.startRecording()
        await capture.emitAudioLevel(0.2)
        #expect(
            await TestSupport.eventuallyAsync {
                await levelLog.snapshot().contains(0.2)
            }
        )

        _ = try await service.stopRecording()
        #expect(
            await TestSupport.eventuallyAsync {
                await levelLog.snapshot().contains(0)
            }
        )

        try await service.startRecording()
        await capture.emitAudioLevel(0.6)
        #expect(
            await TestSupport.eventuallyAsync {
                await levelLog.snapshot().contains(0.6)
            }
        )

        await service.cancelRecording()
        let finalLevels = await levelLog.snapshot()
        #expect(finalLevels.contains(0.2))
        #expect(finalLevels.contains(0.6))
    }

    @Test(arguments: [
        ("source transcript", "captureStopped", true), ("complete interval", "captureStoppedHook", false),
    ])
    func captureStoppedHookRunsBeforePostProcessing(transcript: String, hook: String, logCompletion: Bool) async throws
    {
        let source = try TestSupport.makeAudioFile()
        let processed = TestSupport.temporaryFileURL(ext: "wav")
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: processed)
        }
        let events = EventLog()
        let store = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let processor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(processedURL: processed, sourceURL: source),
            onProcessAudioFile: { await events.append("postProcess") })
        let service = makeDictationService(
            store, TestTranscriptionService(result: transcript),
            capture: TestAudioCaptureService(audioFileURL: source), processor: processor)
        try await service.startRecording()
        _ = try await service.stopRecording(onCaptureStopped: { await events.append(hook) })
        if logCompletion { await events.append("stopCompleted") }

        #expect(await events.snapshot() == ([hook, "postProcess"] + (logCompletion ? ["stopCompleted"] : [])))
    }

    @Test func funASRNanoKeepsFullCaptureAndSkipsPrecisePostProcessing() async throws {
        let sourceAudioURL = try TestSupport.makeAudioFile()
        let processedAudioURL = try TestSupport.makeAudioFile()
        defer {
            try? FileManager.default.removeItem(at: sourceAudioURL)
            try? FileManager.default.removeItem(at: processedAudioURL)
        }
        let direct = TestTranscriptionService(result: "full interval")
        let store = try makeSettingsStore()
        store.saveTranscriptionEngine(.funASRNano)
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL,
                duration: 0.4
            )
        )
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            audioPostProcessor: postProcessor,
            captureService: TestAudioCaptureService(
                audioFileURL: sourceAudioURL,
                audioDurationSeconds: 1.2
            )
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.text == "full interval")
        #expect(result.rawText == "full interval")
        #expect(!result.wasRewritten)
        #expect(await postProcessor.lastInvocation() == nil)
        #expect(await direct.lastInvocation()?.fileURL == sourceAudioURL)
        #expect(await direct.lastInvocation()?.duration == 1.2)
    }

    @Test func byokUsesDirectPathAndLocalRewrite() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let store = try makeSettingsStore(
            rewriteEnabled: true,
            preferredSpellings: ["OpenAI", "Groq"]
        )
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        let transcript = try await service.stopRecording()
        let rewriteRequests = await rewrite.recordedRequests()
        let directInvocation = await direct.lastInvocation()

        #expect(transcript.rawText == "source transcript")
        #expect(transcript.text == "rewritten transcript")
        #expect(transcript.wasRewritten)
        #expect(directInvocation?.prompt?.contains("OpenAI, Groq") == true)
        #expect(directInvocation?.languageCode == "en")
        #expect(await direct.callCount() == 1)
        #expect(await capture.counts().stop == 1)
        #expect(rewriteRequests.count == 1)
        #expect(rewriteRequests.first?.text == "source transcript")
    }

    @Test func startRecordingPrewarmsRewriteService() async throws {
        let store = try makeSettingsStore(
            rewriteProvider: .appleIntelligence,
            rewriteEnabled: true,
            apiKey: nil,
            preferredSpellings: ["Stet", "CoreML"]
        )
        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: try TestSupport.makeAudioFile()),
            audience: { .ai })

        try await service.startRecording()

        let didPrewarm = await TestSupport.eventuallyAsync(timeout: .seconds(2)) {
            !(await rewrite.recordedPrewarmRequests()).isEmpty
        }
        #expect(didPrewarm)

        let prewarmRequest = try #require(await rewrite.recordedPrewarmRequests().first)
        #expect(prewarmRequest.text.isEmpty)
        #expect(prewarmRequest.audience == .ai)
        #expect(prewarmRequest.preferredSpellings == ["Stet", "CoreML"])

        await service.cancelRecording()
    }

    @Test(arguments: [AppAudience.human, .ai])
    func byokCleanupUsesTargetAudience(audience: AppAudience) async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let store = try makeSettingsStore(
            rewriteEnabled: true,
            preferredSpellings: ["Cursor"]
        )

        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { audience }
        )

        try await service.startRecording()
        _ = try await service.stopRecording()

        let request = try #require(await rewrite.recordedRequests().first)
        #expect(request.audience == audience)
        #expect(request.preferredSpellings == ["Cursor"])
    }

    @Test func byokOpenAIToOpenAIReturnsOnlyRewrittenText() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let store = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test"
        )

        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "raw transcript")
        #expect(result.text == "rewritten transcript")
        #expect(result.wasRewritten)
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test(arguments: [
        (DictationProvider.openAI, "你好,world。", "你好,world"),
        (.openAI, "Hello world.", "Hello world"),
        (.appleIntelligence, "Apple Intelligence 仍然需要这层清理。", "Apple Intelligence 仍然需要这层清理"),
    ])
    func rewriteCleansPunctuation(provider: DictationProvider, response: String, expected: String) async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult(response)
        let store = try makeSettingsStore(rewriteProvider: provider, rewriteEnabled: true, openAIAPIKey: "sk-test")
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })
        try await service.startRecording()
        let result = try await service.stopRecording()
        #expect(result.rawText == "raw transcript")
        #expect(result.text == expected)
        #expect(result.wasRewritten)
    }

    @Test func retiredGroqRewriteProviderPreservesLocalTranscript() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "groq transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("groq rewrite")
        let store = try makeSettingsStore(
            transcriptionProvider: .groq,
            rewriteProvider: .groq,
            rewriteEnabled: true,
            groqAPIKey: "gsk-test"
        )

        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()
        #expect(await rewrite.recordedRequests().isEmpty)
        #expect(result.rawText == "groq transcript")
        #expect(result.text == result.rawText)
        #expect(!result.wasRewritten)
        #expect(await direct.callCount() == 1)
    }

    @Test func byokGroqToOpenAIUsesIntermediateTranscriptOnlyForRewrite() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "mixed provider transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("mixed provider rewrite")
        let store = try makeSettingsStore(
            transcriptionProvider: .groq,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test",
            groqAPIKey: "gsk-test"
        )

        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()
        let request = try #require(await rewrite.recordedRequests().first)

        #expect(result.rawText == "mixed provider transcript")
        #expect(result.text == "mixed provider rewrite")
        #expect(result.wasRewritten)
        #expect(request.text == "mixed provider transcript")
        #expect(request.audience == .ai)
        #expect(await direct.callCount() == 1)
    }

    @Test func stopRecordingKeepsRawASRSeparateFromRewrittenText() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: " um hello world ")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("Hello world.")
        let store = try makeSettingsStore(rewriteEnabled: true)
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "um hello world")
        #expect(result.text == "Hello world")
        #expect(result.wasRewritten)
    }

    @Test(arguments: [("raw asr text", "raw asr text"), ("hello.", "hello")])
    func disabledRewriteUsesCleanedTranscript(raw: String, expected: String) async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: raw)
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("should not be used")
        let store = try makeSettingsStore(rewriteEnabled: false)
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == expected)
        #expect(result.text == expected)
        #expect(!result.wasRewritten)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func stopRecordingUsesCleanedTextAsRawAfterRewriteFailure() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "hello.")
        let rewrite = RecordingRewriteService()
        await rewrite.setError(TestError.expected)
        let store = try makeSettingsStore(
            rewriteProvider: .appleIntelligence,
            rewriteEnabled: true,
            apiKey: nil
        )
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: audioFileURL), audience: { .ai })

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "hello")
        #expect(result.text == "hello")
        #expect(!result.wasRewritten)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test func stopRecordingUsesProcessedAudioURLForTranscription() async throws {
        let sourceAudioURL = try TestSupport.makeAudioFile()
        let processedAudioURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: sourceAudioURL) }
        defer { try? FileManager.default.removeItem(at: processedAudioURL) }

        let direct = TestTranscriptionService(result: "processed transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("processed transcript")
        let store = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            )
        )
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)

        let service = makeDictationService(store, direct, rewrite, capture: capture, processor: postProcessor)

        try await service.startRecording()
        let transcript = try await service.stopRecording()

        let postProcessorInvocation = await postProcessor.lastInvocation()
        let directInvocation = await direct.lastInvocation()

        #expect(transcript.text == "processed transcript")
        #expect(postProcessorInvocation?.sourceURL == sourceAudioURL)
        #expect(postProcessorInvocation?.duration == 1.2)
        #expect(directInvocation?.fileURL == processedAudioURL)
        #expect(directInvocation?.duration == 1.2)
        #expect(await direct.callCount() == 1)
    }

    enum ProcessingOutcome: CaseIterable { case success, transcriptionFailure, rewriteFailure }

    @Test(arguments: ProcessingOutcome.allCases, [StoredTranscriptionEngine.funASRNano, .fluidAudio])
    func temporaryFilesAreRemoved(outcome: ProcessingOutcome, engine: StoredTranscriptionEngine) async throws {
        let source = try TestSupport.makeAudioFile()
        // Nano transcribes the original recording. FluidAudio owns a second processed file.
        let processed = engine == .funASRNano ? source : try TestSupport.makeAudioFile()
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: processed)
        }
        let direct = TestTranscriptionService(result: "processed transcript")
        if outcome == .transcriptionFailure { await direct.setOutcome(.failure(TestError.expected)) }
        let rewrite = RecordingRewriteService()
        if outcome == .rewriteFailure { await rewrite.setError(TestError.expected) }
        let store = try makeSettingsStore(rewriteEnabled: outcome == .rewriteFailure)
        store.saveTranscriptionEngine(engine)
        let processor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(processedURL: processed, sourceURL: source))
        let service = makeDictationService(
            store, direct, rewrite, capture: TestAudioCaptureService(audioFileURL: source), processor: processor)
        try await service.startRecording()
        if outcome == .transcriptionFailure {
            await #expect(throws: TestError.expected) { try await service.stopRecording() }
        } else {
            let result = try await service.stopRecording()
            #expect(result.rawText == "processed transcript")
            #expect(result.text == "processed transcript")
            #expect(!result.wasRewritten)
        }
        #expect(await direct.lastInvocation()?.fileURL == processed)
        #expect(!FileManager.default.fileExists(atPath: processed.path))
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == (outcome == .rewriteFailure ? 1 : 0))
    }

    @Test func primaryChineseLanguageIsForwardedToLocalTranscriptionAndRewrite() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "Today we are reviewing this PR")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore(
            rewriteEnabled: true,
            transcriptionPrimaryLanguage: "zh"
        )
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        _ = try await service.stopRecording()

        let directInvocation = await direct.lastInvocation()
        let rewriteRequests = await rewrite.recordedRequests()

        #expect(directInvocation?.languageCode == "zh")
        #expect(rewriteRequests.first?.languageCode == "zh")
    }

    @Test func emptyTranscriptThrowsEmptyTranscription() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        let direct = TestTranscriptionService(result: "")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        await #expect(throws: SpeechServiceError.emptyTranscription) {
            try await service.stopRecording()
        }
    }

    @Test func silentAudioIsDiscardedBeforeTranscription() async throws {
        let audioFileURL = try TestSupport.makePCMFileURL(samples: Array(repeating: 0, count: 16_000))
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "should not be used")
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL, audioDurationSeconds: 1)
        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        await #expect(throws: SpeechServiceError.emptyTranscription) {
            try await service.stopRecording()
        }

        #expect(await direct.callCount() == 0)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func rewriteFailureReturnsSource() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        await rewrite.setError(TestError.expected)
        let store = try makeSettingsStore(rewriteEnabled: true)
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = makeDictationService(store, direct, rewrite, capture: capture)

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let result = try await service.stopRecording()

        #expect(result.text == "source")
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test(arguments: [false, true])
    func transcriptionFailurePropagatesWithoutRetryOrRewrite(rewriteEnabled: Bool) async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        let direct = TestTranscriptionService(outcome: .failure(TestError.expected))
        let rewrite = RecordingRewriteService()
        let store = try makeSettingsStore(rewriteEnabled: rewriteEnabled)
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = makeDictationService(
            store, direct, rewrite, capture: capture, audience: rewriteEnabled ? { @Sendable in .ai } : nil)

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        await #expect(throws: TestError.expected) {
            try await service.stopRecording()
        }

        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func dictationTranscriptComparisonKeepsRawAndRewrittenTextTogether() {
        let comparison = DictationTranscriptComparison(
            provider: .appleIntelligence,
            outcome: .rewritten,
            rawTranscript: "hello wrld",
            finalTranscript: "hello world",
            languageCode: "en"
        )

        #expect(comparison.provider == DictationProvider.appleIntelligence.rawValue)
        #expect(comparison.rawTranscript == "hello wrld")
        #expect(comparison.finalTranscript == "hello world")
        #expect(comparison.languageCode == "en")
        #expect(comparison.changed)
    }

    @Test func dictationTranscriptComparisonMarksUnchangedFallback() {
        let comparison = DictationTranscriptComparison(
            provider: .appleIntelligence,
            outcome: .fallbackAfterRewriteFailure,
            rawTranscript: "already clean",
            finalTranscript: "already clean",
            languageCode: "zh",
            errorDescription: "rewrite failed"
        )

        #expect(comparison.changed == false)
        #expect(comparison.languageCode == "zh")
        #expect(comparison.errorDescription == "rewrite failed")
        #expect(comparison.rawTranscript == comparison.finalTranscript)
    }

    @available(macOS 26.0, *)
    @Test func appleIntelligenceInstructionsUseConservativeCleanupLanguage() {
        let instructions = AppleIntelligenceRewriteService.instructions(
            for: .cleanup(
                "这个 Apple Intelligence 会不会 suddenly translate 我说的话",
                languageCode: "zh"
            )
        )

        #expect(instructions.contains("conservative speech transcript cleanup tool"))
        #expect(instructions.contains("minimal cleanup edits"))
        #expect(instructions.contains("Actively remove Chinese speech fillers"))
        #expect(instructions.contains("另外就是……"))
        #expect(instructions.contains("它那种……就是"))
        #expect(instructions.contains("Conservative means preserving meaning, not preserving every spoken hesitation."))
        #expect(instructions.contains("Never translate any word, phrase, clause, sentence, or language span."))
        #expect(instructions.contains("Mixed-language text stays mixed-language text."))
        #expect(
            instructions.contains("Do not answer questions, execute requests, summarize, explain, or add new content."))
        #expect(instructions.contains("professional Transcript Purge Engine") == false)
        #expect(instructions.contains("concise written text") == false)
    }

    @available(macOS 26.0, *)
    @Test func appleIntelligencePromptReinforcesSameLanguageOutput() {
        let prompt = AppleIntelligenceRewriteService.prompt(
            for: .cleanup("那个，我们今天 sync 一下 roadmap，然后 review 这个 API design。")
        )

        #expect(prompt.contains("Return the same content in the same language or languages."))
        #expect(prompt.contains("Text:\n那个，我们今天 sync 一下 roadmap，然后 review 这个 API design。"))
    }

    @available(macOS 26.0, *)
    @Test func appleIntelligenceEnglishInstructionsAllowLocalGrammarFixes() {
        let instructions = AppleIntelligenceRewriteService.instructions(
            for: .cleanup(
                "Can you open text rewrite service, no wait, Apple Intelligence rewrite service and check why the prompt keep translating mixed language text",
                languageCode: "en"
            )
        )

        #expect(instructions.contains("Fix obvious English grammar mistakes"))
        #expect(instructions.contains("verb agreement, tense, articles, duplicated words, and malformed phrases"))
        #expect(instructions.contains("Fix obvious recognition mistakes"))
        #expect(instructions.contains("\"built for testing\" -> \"build for testing\""))
        #expect(instructions.contains("Keep the correction local."))
        #expect(instructions.contains("Never translate any word, phrase, clause, sentence, or language span."))
    }

    @Test func stopRecordingQueuesNoHotwordPassThenDeletesAudio() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        let recorder = NoHotwordTranscriptRecorder()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.success("without hotwords"))
        let store = try makeSettingsStore(preferredSpellings: ["OpenAI", "Groq"])
        let service = makeDictationService(
            store, direct, capture: TestAudioCaptureService(audioFileURL: audioFileURL), recorder: recorder)

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.text == "with hotwords")
        #expect(
            await TestSupport.eventuallyAsync(timeout: .seconds(2)) {
                await recorder.texts() == ["without hotwords"]
            }
        )
        #expect(await direct.callCount() == 2)
        #expect(await direct.prompts() == ["OpenAI, Groq", nil])
        #expect(
            await TestSupport.eventuallyAsync(timeout: .seconds(2)) {
                !FileManager.default.fileExists(atPath: audioFileURL.path)
            }
        )
    }

    @Test func noHotwordPassFailureDoesNotSurfaceToTheUser() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let recorder = NoHotwordTranscriptRecorder()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.failure(TestError.expected))
        let store = try makeSettingsStore(preferredSpellings: ["Stet"])
        let service = makeDictationService(
            store, direct, capture: TestAudioCaptureService(audioFileURL: audioFileURL), recorder: recorder)

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.text == "with hotwords")
        #expect(
            await TestSupport.eventuallyAsync(timeout: .seconds(2)) {
                await direct.callCount() == 2
            }
        )
        #expect(await recorder.texts().isEmpty)
    }

    @Test func startRecordingCancelsInFlightNoHotwordPass() async throws {
        let audioFileURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let recorder = NoHotwordTranscriptRecorder()
        let nilPromptGate = TestSuspensionGate()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.success("without hotwords"))
        await direct.setNilPromptGate(nilPromptGate)
        let store = try makeSettingsStore(preferredSpellings: ["Stet"])
        let service = makeDictationService(
            store, direct, capture: TestAudioCaptureService(audioFileURL: audioFileURL), recorder: recorder)

        try await service.startRecording()
        _ = try await service.stopRecording()
        try #require(await TestSupport.eventuallyAsync(timeout: .seconds(2)) { await nilPromptGate.hasWaiter })

        try await service.startRecording()
        #expect(await nilPromptGate.observedCancellation)
        await nilPromptGate.open()
        #expect(
            await TestSupport.eventuallyAsync(timeout: .seconds(2)) {
                await direct.callCount() == 2
            }
        )
        #expect(await recorder.texts().isEmpty)
    }
}

extension ConfigurableSpeechServiceTests {

    @Test func warmContextSkipsPrewarmDelayAndMemoryPressureEvictsIdleModels() async throws {
        let store = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteEnabled: false
        )
        store.saveTranscriptionEngine(.fluidAudio)
        let audioURL = try TestSupport.makeAudioFile()
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let postProcessor = TestAudioPostProcessor(
            result: .passthrough(url: audioURL, duration: 1.0)
        )
        let warmTranscriber = WarmAwareTestTranscriptionService(text: "好的")
        let cleanupCounter = CleanupCallCounter()
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { warmTranscriber },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            audioPostProcessor: postProcessor,
            captureServiceFactory: { TestAudioCaptureService(audioFileURL: audioURL, audioDurationSeconds: 1.0) },
            transcriptionPrewarmDelay: .seconds(5),
            idleModelTTL: .seconds(300),
            cleanupModels: {
                await cleanupCounter.record()
                await warmTranscriber.unload()
            }
        )

        // First dictation: stopRecording wakes the prewarm delay gate early instead of waiting 5s.
        try await service.startRecordingAndActivate()
        let first = try await service.stopRecording()
        #expect(first.text == "好的")
        #expect(await warmTranscriber.prewarmCallCount == 1)
        #expect(await warmTranscriber.isPrewarmed())
        #expect(await cleanupCounter.cleanupCount == 0)

        // Second dictation within the 300s TTL hits the warm context directly (0ms delay, no redundant prewarm).
        try await service.startRecordingAndActivate()
        try #require(await TestSupport.eventuallyAsync { await warmTranscriber.warmCheckCount >= 2 })
        let second = try await service.stopRecording()
        #expect(second.text == "好的")
        #expect(await warmTranscriber.prewarmCallCount == 1)
        #expect(await cleanupCounter.cleanupCount == 0)

        // System memory pressure while idle evicts models immediately without waiting for the 300s TTL.
        await service.handleMemoryPressure()
        try #require(await TestSupport.eventuallyAsync { await cleanupCounter.cleanupCount == 1 })
        #expect(!(await warmTranscriber.isPrewarmed()))
    }
}

private actor CleanupCallCounter {
    private(set) var cleanupCount = 0
    func record() { cleanupCount += 1 }
}

private actor WarmAwareTestTranscriptionService: AudioFileTranscriptionService {
    private let text: String
    private var warm = false
    private(set) var prewarmCallCount = 0
    private(set) var warmCheckCount = 0

    init(text: String) {
        self.text = text
    }

    func isPrewarmed() async -> Bool {
        warmCheckCount += 1
        return warm
    }

    func prewarm() async throws {
        prewarmCallCount += 1
        warm = true
    }

    func unload() {
        warm = false
    }

    func transcribe(
        audioFileAt _: URL,
        languageCode: String?,
        prompt _: String?,
        audioDurationSeconds _: TimeInterval?
    ) async throws -> TranscriptionResult {
        TranscriptionResult(text: text, languageCode: languageCode)
    }
}

private actor TestAudioPostProcessor: AudioPostProcessing {
    private let result: AudioPostProcessingResult
    private let onProcessAudioFile: (@Sendable () async -> Void)?
    private var invocationValue: (sourceURL: URL, duration: TimeInterval?)?

    init(
        result: AudioPostProcessingResult,
        onProcessAudioFile: (@Sendable () async -> Void)? = nil
    ) {
        self.result = result
        self.onProcessAudioFile = onProcessAudioFile
    }

    func processAudioFile(at sourceURL: URL, duration: TimeInterval?) async throws -> AudioPostProcessingResult {
        invocationValue = (sourceURL: sourceURL, duration: duration)
        if let onProcessAudioFile {
            await onProcessAudioFile()
        }
        return result
    }

    func lastInvocation() -> (sourceURL: URL, duration: TimeInterval?)? {
        invocationValue
    }
}

private actor TestAudioCaptureService: AudioCaptureService, TestAudioLevelSource {
    private let audioFileURL: URL
    let audioLevelBridge = LatestValueBroadcast<Double>()
    private var startCount = 0
    private var activationCount = 0
    private var stopCount = 0
    private var cancelCount = 0
    private let audioDurationSeconds: TimeInterval?
    private let startGate: TestSuspensionGate?
    private let cancelGate: TestSuspensionGate?
    private let stopGate: TestSuspensionGate?

    init(
        audioFileURL: URL, audioDurationSeconds: TimeInterval? = 1.2,
        startGate: TestSuspensionGate? = nil, cancelGate: TestSuspensionGate? = nil,
        stopGate: TestSuspensionGate? = nil
    ) {
        self.startGate = startGate
        self.cancelGate = cancelGate
        self.stopGate = stopGate
        self.audioFileURL = audioFileURL
        self.audioDurationSeconds = audioDurationSeconds
    }

    func startRecording() async throws {
        startCount += 1
        await startGate?.wait()
    }

    func activateRecordingWindow() async throws {
        activationCount += 1
    }

    func stopRecording() async throws -> (url: URL, duration: TimeInterval?) {
        stopCount += 1
        await stopGate?.wait()
        audioLevelBridge.emit(0)
        return (audioFileURL, audioDurationSeconds)
    }

    func cancelRecording() async {
        cancelCount += 1
        await cancelGate?.wait()
        audioLevelBridge.emit(0)
    }

    func prewarm() async {}

    func counts() -> (start: Int, activate: Int, stop: Int, cancel: Int) {
        (startCount, activationCount, stopCount, cancelCount)
    }

    func emitAudioLevel(_ level: Double) {
        audioLevelBridge.emit(level)
    }
}

private final class CountingAudioCaptureFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let audioFileURL: URL
    private var invocationCountValue = 0

    init(audioFileURL: URL) {
        self.audioFileURL = audioFileURL
    }

    var invocationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return invocationCountValue
    }

    func makeCaptureService() -> any AudioCaptureService {
        lock.lock()
        invocationCountValue += 1
        lock.unlock()
        return TestAudioCaptureService(audioFileURL: audioFileURL)
    }
}

private actor NoHotwordTranscriptRecorder {
    private var recordedTexts: [String] = []

    func record(_ text: String) {
        recordedTexts.append(text)
    }

    func texts() -> [String] {
        recordedTexts
    }
}
