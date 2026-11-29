import AVFoundation
import Foundation
import StetAI
import StetCore
import StetRewrite
import Testing

@testable import Stet

private func makeAudioFileURL() -> URL {
    let fileURL = TestSupport.temporaryFileURL("speech", ext: "wav")
    try? Data("audio-bytes".utf8).write(to: fileURL)
    return fileURL
}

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
) throws -> (DictationSettingsStore, TestSecretStore, UserDefaults) {
    let defaults = TestSupport.makeUserDefaults()
    let secretStore = TestSecretStore()
    let selectedTranscriptionProvider = transcriptionProvider ?? provider
    let selectedRewriteProvider = rewriteProvider ?? selectedTranscriptionProvider
    defaults.set(selectedTranscriptionProvider.rawValue, forKey: MacPreferences.transcriptionProvider)
    defaults.set(selectedRewriteProvider.rawValue, forKey: MacPreferences.rewriteProvider)
    defaults.set(rewriteEnabled, forKey: MacPreferences.rewriteEnabled)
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
    if !preferredSpellings.isEmpty {
        store.savePersonalDictionaryEnabled(true)
        store.savePersonalDictionary(preferredSpellings)
    }

    return (store, secretStore, defaults)
}

private func makeDictationService(
    settingsStore: DictationSettingsStore,
    directTranscriptionService: TestTranscriptionService,
    rewriteService: RecordingRewriteService,
    audienceProvider: @escaping @Sendable () -> AppAudience = { .ai }
) -> ConfigurableSpeechService {
    let factory = DictationPipelineFactory(
        makeLocalTranscriptionService: {
            directTranscriptionService
        },
        makeRewriteService: { _, _ in
            rewriteService
        }
    )

    return ConfigurableSpeechService(
        settingsStore: settingsStore,
        pipelineFactory: factory,
        audienceProvider: audienceProvider,
        captureService: TestAudioCaptureService(audioFileURL: makeAudioFileURL())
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
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: true)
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
            captureService: TestAudioCaptureService(audioFileURL: makeAudioFileURL())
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
        let (store, _, _) = try makeSettingsStore()
        let (transcriptionStarted, startedContinuation) = AsyncStream<Void>.makeStream()
        let gate = TestSuspensionGate(onWait: { startedContinuation.yield() })
        let direct = TestTranscriptionService(result: "old")
        await direct.setGate(gate)
        let source = makeAudioFileURL()
        let capture = TestAudioCaptureService(audioFileURL: source)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            audioPostProcessor: TestAudioPostProcessor(result: .passthrough(url: source, duration: nil)),
            captureService: capture
        )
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
        let (store, _, _) = try makeSettingsStore()
        let startGate = TestSuspensionGate()
        let cancelGate = TestSuspensionGate()
        let capture = TestAudioCaptureService(
            audioFileURL: makeAudioFileURL(), startGate: startGate, cancelGate: cancelGate
        )
        let direct = TestTranscriptionService(result: "new")
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            captureService: capture
        )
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
        let (store, _, _) = try makeSettingsStore()
        let stopGate = TestSuspensionGate()
        let source = makeAudioFileURL()
        let capture = TestAudioCaptureService(audioFileURL: source, stopGate: stopGate)
        let direct = TestTranscriptionService(result: "new")
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }),
            captureService: capture)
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
        let (store, _, _) = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let source = makeAudioFileURL()
        let processed = makeAudioFileURL()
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
        #expect(await direct.callCount() == 0)
    }

    @Test func cancelDuringCaptureStoppedCallbackDeletesSourceAudio() async throws {
        let (store, _, _) = try makeSettingsStore()
        let source = makeAudioFileURL()
        let gate = TestSuspensionGate()
        let direct = TestTranscriptionService(result: "unused")
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            captureService: TestAudioCaptureService(audioFileURL: source)
        )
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
            captureService: TestAudioCaptureService(audioFileURL: makeAudioFileURL())
        )

        try await service.startRecording()
        await service.cancelRecording()
    }

    @Test func missingLocalModelFailsBeforeCaptureStarts() async throws {
        let (store, _, _) = try makeSettingsStore(
            rewriteProvider: .openAI,
            openAIAPIKey: "sk-test"
        )
        let capture = TestAudioCaptureService(audioFileURL: makeAudioFileURL())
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
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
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

    @Test func startRecordingCanBeCalledOnlyOnceUntilStopOrCancel() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audienceProvider: { .ai },
            captureService: capture
        )

        try await service.startRecording()
        await #expect(throws: SpeechServiceError.alreadyRecording) {
            try await service.startRecording()
        }

        await #expect(await capture.counts().start == 1)
        await service.cancelRecording()
    }

    @Test func cancelRecordingClearsPipelineAndPreventsStop() async throws {
        let audioFileURL = makeAudioFileURL()
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        await service.cancelRecording()

        #expect(await capture.counts().cancel == 1)
        await #expect(throws: SpeechServiceError.notRecording) {
            try await service.stopRecording()
        }
    }

    @Test func activateRecordingWindowForwardsToCaptureService() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        try await service.activateRecordingWindow()

        #expect(await capture.counts().activate == 1)

        await service.cancelRecording()
    }

    @Test func audioLevelStreamSurvivesMultipleRecordingSessions() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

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

    @Test func stopRecordingCallsCaptureStoppedHookBeforeAudioPostProcessing() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = TestSupport.temporaryFileURL("processed-speech", ext: "wav")
        defer {
            try? FileManager.default.removeItem(at: sourceAudioURL)
            try? FileManager.default.removeItem(at: processedAudioURL)
        }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)
        let eventLog = EventLog()
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            ),
            onProcessAudioFile: {
                await eventLog.append("postProcess")
            }
        )

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audioPostProcessor: postProcessor,
            captureService: capture
        )

        try await service.startRecording()
        _ = try await service.stopRecording(onCaptureStopped: {
            await eventLog.append("captureStopped")
        })
        await eventLog.append("stopCompleted")

        #expect(await eventLog.snapshot() == ["captureStopped", "postProcess", "stopCompleted"])
    }

    @Test func captureStoppedHookRunsBeforePostProcessing() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = TestSupport.temporaryFileURL("processed-speech", ext: "wav")
        defer {
            try? FileManager.default.removeItem(at: sourceAudioURL)
            try? FileManager.default.removeItem(at: processedAudioURL)
        }
        let eventLog = EventLog()
        let (store, _, _) = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { TestTranscriptionService(result: "complete interval") },
                makeRewriteService: { _, _ in RecordingRewriteService() }
            ),
            audioPostProcessor: TestAudioPostProcessor(
                result: makeProcessedAudioResult(
                    processedURL: processedAudioURL,
                    sourceURL: sourceAudioURL
                ),
                onProcessAudioFile: { await eventLog.append("postProcess") }
            ),
            captureService: TestAudioCaptureService(audioFileURL: sourceAudioURL)
        )

        try await service.startRecording()
        _ = try await service.stopRecording(onCaptureStopped: {
            await eventLog.append("captureStoppedHook")
        })

        #expect(
            await eventLog.snapshot()
                == ["captureStoppedHook", "postProcess"]
        )
    }

    @Test func funASRNanoKeepsFullCaptureAndSkipsPrecisePostProcessing() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = makeAudioFileURL()
        defer {
            try? FileManager.default.removeItem(at: sourceAudioURL)
            try? FileManager.default.removeItem(at: processedAudioURL)
        }
        let direct = TestTranscriptionService(result: "full interval")
        let (store, _, _) = try makeSettingsStore()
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
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let (store, _, _) = try makeSettingsStore(
            rewriteEnabled: true,
            preferredSpellings: ["OpenAI", "Groq"]
        )
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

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
        let (store, _, _) = try makeSettingsStore(
            rewriteProvider: .appleIntelligence,
            rewriteEnabled: true,
            apiKey: nil,
            preferredSpellings: ["Stet", "CoreML"]
        )
        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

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

    @Test func byokHumanAudienceUsesHumanLocalCleanupPrompt() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let (store, _, _) = try makeSettingsStore(
            rewriteEnabled: true,
            preferredSpellings: ["Cursor"]
        )

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audienceProvider: { .human },
            captureService: TestAudioCaptureService(audioFileURL: audioFileURL)
        )

        try await service.startRecording()
        _ = try await service.stopRecording()

        let request = try #require(await rewrite.recordedRequests().first)
        #expect(request.audience == .human)
        #expect(request.preferredSpellings == ["Cursor"])
    }

    @Test func byokUsesAIAudiencePromptWhenTargetAppIsUnknown() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "source transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let (store, _, _) = try makeSettingsStore(
            rewriteEnabled: true,
            preferredSpellings: ["Cursor"]
        )

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audienceProvider: { .ai },
            captureService: TestAudioCaptureService(audioFileURL: audioFileURL)
        )

        try await service.startRecording()
        _ = try await service.stopRecording()

        let request = try #require(await rewrite.recordedRequests().first)
        #expect(request.audience == .ai)
        #expect(request.preferredSpellings == ["Cursor"])
    }

    @Test func byokOpenAIToOpenAIReturnsOnlyRewrittenText() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("rewritten transcript")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "raw transcript")
        #expect(result.text == "rewritten transcript")
        #expect(result.wasRewritten)
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test func cloudRewriteSkipsPunctuationWidthNormalization() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("你好,world。")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "raw transcript")
        #expect(result.text == "你好,world")
        #expect(result.wasRewritten)
    }

    @Test func cloudRewriteStillStripsTrailingPeriod() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("Hello world.")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.text == "Hello world")
        #expect(result.wasRewritten)
    }

    @Test func appleIntelligenceRewriteKeepsManualPunctuationCleanup() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("Apple Intelligence 仍然需要这层清理。")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteProvider: .appleIntelligence,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "raw transcript")
        #expect(result.text == "Apple Intelligence 仍然需要这层清理")
        #expect(result.wasRewritten)
    }

    @Test func retiredGroqRewriteProviderPreservesLocalTranscript() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "groq transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("groq rewrite")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .groq,
            rewriteProvider: .groq,
            rewriteEnabled: true,
            groqAPIKey: "gsk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()
        #expect(await rewrite.recordedRequests().isEmpty)
        #expect(result.rawText == "groq transcript")
        #expect(result.text == result.rawText)
        #expect(!result.wasRewritten)
        #expect(await direct.callCount() == 1)
    }

    @Test func byokGroqToOpenAIUsesIntermediateTranscriptOnlyForRewrite() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "mixed provider transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("mixed provider rewrite")
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .groq,
            rewriteProvider: .openAI,
            rewriteEnabled: true,
            openAIAPIKey: "sk-test",
            groqAPIKey: "gsk-test"
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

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
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: " um hello world ")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("Hello world.")
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: true)
        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "um hello world")
        #expect(result.text == "Hello world")
        #expect(result.wasRewritten)
    }

    @Test func stopRecordingDoesNotMarkRewriteWhenRewriteIsDisabled() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "raw asr text")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("should not be used")
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: false)
        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "raw asr text")
        #expect(result.text == "raw asr text")
        #expect(!result.wasRewritten)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func stopRecordingUsesCleanedTextAsRawWhenRewriteIsDisabled() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "hello.")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("should not be used")
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: false)
        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "hello")
        #expect(result.text == "hello")
        #expect(!result.wasRewritten)
    }

    @Test func stopRecordingUsesCleanedTextAsRawAfterRewriteFailure() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "hello.")
        let rewrite = RecordingRewriteService()
        await rewrite.setError(TestError.expected)
        let (store, _, _) = try makeSettingsStore(
            rewriteProvider: .appleIntelligence,
            rewriteEnabled: true,
            apiKey: nil
        )
        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()
        let result = try await service.stopRecording()

        #expect(result.rawText == "hello")
        #expect(result.text == "hello")
        #expect(!result.wasRewritten)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test func stopRecordingUsesProcessedAudioURLForTranscription() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: sourceAudioURL) }
        defer { try? FileManager.default.removeItem(at: processedAudioURL) }

        let direct = TestTranscriptionService(result: "processed transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setResult("processed transcript")
        let (store, _, _) = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            )
        )
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audioPostProcessor: postProcessor,
            captureService: capture
        )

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

    @Test func processedTemporaryFilesAreRemovedAfterSuccessfulTranscription() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: sourceAudioURL) }

        let direct = TestTranscriptionService(result: "processed transcript")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            )
        )
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audioPostProcessor: postProcessor,
            captureService: capture
        )

        try await service.startRecording()
        _ = try await service.stopRecording()

        #expect(!FileManager.default.fileExists(atPath: processedAudioURL.path))
    }

    @Test func processedTemporaryFilesAreRemovedAfterTranscriptionFailure() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: sourceAudioURL) }

        let direct = TestTranscriptionService(outcome: .failure(TestError.expected))
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            )
        )
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audioPostProcessor: postProcessor,
            captureService: capture
        )

        try await service.startRecording()

        await #expect(throws: TestError.expected) {
            try await service.stopRecording()
        }

        #expect(!FileManager.default.fileExists(atPath: processedAudioURL.path))
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func processedTemporaryFilesAreRemovedAfterRewriteFailure() async throws {
        let sourceAudioURL = makeAudioFileURL()
        let processedAudioURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: sourceAudioURL) }

        let direct = TestTranscriptionService(result: "processed transcript")
        let rewrite = RecordingRewriteService()
        await rewrite.setError(TestError.expected)
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: true)
        let postProcessor = TestAudioPostProcessor(
            result: makeProcessedAudioResult(
                processedURL: processedAudioURL,
                sourceURL: sourceAudioURL
            )
        )
        let capture = TestAudioCaptureService(audioFileURL: sourceAudioURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            audioPostProcessor: postProcessor,
            captureService: capture
        )

        try await service.startRecording()

        let result = try await service.stopRecording()

        #expect(result.rawText == "processed transcript")
        #expect(result.text == "processed transcript")
        #expect(!result.wasRewritten)
        #expect(!FileManager.default.fileExists(atPath: processedAudioURL.path))
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test func primaryChineseLanguageIsForwardedToLocalTranscriptionAndRewrite() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "Today we are reviewing this PR")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore(
            rewriteEnabled: true,
            transcriptionPrimaryLanguage: "zh"
        )
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        _ = try await service.stopRecording()

        let directInvocation = await direct.lastInvocation()
        let rewriteRequests = await rewrite.recordedRequests()

        #expect(directInvocation?.languageCode == "zh")
        #expect(rewriteRequests.first?.languageCode == "zh")
    }

    @Test func emptyTranscriptThrowsEmptyTranscription() async throws {
        let audioFileURL = makeAudioFileURL()
        let direct = TestTranscriptionService(result: "")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        await #expect(throws: SpeechServiceError.emptyTranscription) {
            try await service.stopRecording()
        }
    }

    @Test func silentAudioIsDiscardedBeforeTranscription() async throws {
        let audioFileURL = try Self.makeSilentAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(result: "should not be used")
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        store.saveTranscriptionEngine(.fluidAudio)
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL, audioDurationSeconds: 1)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        await #expect(throws: SpeechServiceError.emptyTranscription) {
            try await service.stopRecording()
        }

        #expect(await direct.callCount() == 0)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func rewriteFailureThrows() async throws {
        let audioFileURL = makeAudioFileURL()
        let direct = TestTranscriptionService(result: "source")
        let rewrite = RecordingRewriteService()
        await rewrite.setError(TestError.expected)
        let (store, _, _) = try makeSettingsStore(rewriteEnabled: true)
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)

        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let result = try await service.stopRecording()

        #expect(result.text == "source")
        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().count == 1)
    }

    @Test func transcriptionFailurePropagatesAndCannotRetryLocally() async throws {
        let audioFileURL = makeAudioFileURL()
        let direct = TestTranscriptionService(outcome: .failure(TestError.expected))
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore()
        let capture = TestAudioCaptureService(audioFileURL: audioFileURL)
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in rewrite }
            ),
            captureService: capture
        )

        try await service.startRecording()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        await #expect(throws: TestError.expected) {
            try await service.stopRecording()
        }

        #expect(await direct.callCount() == 1)
        #expect(await rewrite.recordedRequests().isEmpty)
    }

    @Test func transcriptionFailurePreventsRewriteStepFromStarting() async throws {
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }

        let direct = TestTranscriptionService(outcome: .failure(TestError.expected))
        let rewrite = RecordingRewriteService()
        let (store, _, _) = try makeSettingsStore(
            rewriteEnabled: true
        )

        let service = makeDictationService(
            settingsStore: store,
            directTranscriptionService: direct,
            rewriteService: rewrite
        )

        try await service.startRecording()

        await #expect(throws: TestError.expected) {
            try await service.stopRecording()
        }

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

    @Test func appleIntelligenceTranslationGuardDetectsMixedEnglishTranslatedIntoChinese() {
        #expect(
            ConfigurableSpeechService.hasTranslationDrift(
                originalTranscript: "这个 Apple Intelligence 会不会 suddenly translate 我说的话",
                rewrittenTranscript: "这个 Apple Intelligence 会不会突然翻译我说的话"
            )
        )
    }

    @Test func appleIntelligenceTranslationGuardAllowsMixedLanguageCleanupWithoutTranslation() {
        #expect(
            !ConfigurableSpeechService.hasTranslationDrift(
                originalTranscript: "这个 Apple Intelligence 会不会 suddenly translate 我说的话",
                rewrittenTranscript: "这个 Apple Intelligence 会不会 suddenly translate 我说的话"
            )
        )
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
        let audioFileURL = makeAudioFileURL()
        let recorder = NoHotwordTranscriptRecorder()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.success("without hotwords"))
        let (store, _, _) = try makeSettingsStore(preferredSpellings: ["OpenAI", "Groq"])
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() },
                recordsNoHotwordTranscript: true
            ),
            captureService: TestAudioCaptureService(audioFileURL: audioFileURL),
            recordNoHotwordTranscript: { text in
                await recorder.record(text)
            }
        )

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
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let recorder = NoHotwordTranscriptRecorder()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.failure(TestError.expected))
        let (store, _, _) = try makeSettingsStore(preferredSpellings: ["Stet"])
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() },
                recordsNoHotwordTranscript: true
            ),
            captureService: TestAudioCaptureService(audioFileURL: audioFileURL),
            recordNoHotwordTranscript: { text in
                await recorder.record(text)
            }
        )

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
        let audioFileURL = makeAudioFileURL()
        defer { try? FileManager.default.removeItem(at: audioFileURL) }
        let recorder = NoHotwordTranscriptRecorder()
        let nilPromptGate = TestSuspensionGate()
        let direct = TestTranscriptionService(result: "with hotwords")
        await direct.setNilPromptOutcome(.success("without hotwords"))
        await direct.setNilPromptGate(nilPromptGate)
        let (store, _, _) = try makeSettingsStore(preferredSpellings: ["Stet"])
        let service = ConfigurableSpeechService(
            settingsStore: store,
            pipelineFactory: DictationPipelineFactory(
                makeLocalTranscriptionService: { direct },
                makeRewriteService: { _, _ in RecordingRewriteService() },
                recordsNoHotwordTranscript: true
            ),
            captureService: TestAudioCaptureService(audioFileURL: audioFileURL),
            recordNoHotwordTranscript: { text in
                await recorder.record(text)
            }
        )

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
    private static func makeSilentAudioFileURL() throws -> URL {
        let fileURL = TestSupport.temporaryFileURL(ext: "wav")
        let outputFormat = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: TranscriptionUploadAudioFormat.macSampleRate,
                channels: TranscriptionUploadAudioFormat.macChannelCount,
                interleaved: false
            )
        )
        let audioFile = try AVAudioFile(
            forWriting: fileURL,
            settings: outputFormat.settings,
            commonFormat: outputFormat.commonFormat,
            interleaved: outputFormat.isInterleaved
        )
        let frameCount = 16_000
        let buffer = try #require(
            AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            )
        )
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let channelData = try #require(buffer.int16ChannelData)

        for index in 0..<frameCount {
            channelData[0][index] = 0
        }

        try audioFile.write(from: buffer)
        return fileURL
    }

    @Test func warmContextSkipsPrewarmDelayAndMemoryPressureEvictsIdleModels() async throws {
        let (store, _, _) = try makeSettingsStore(
            transcriptionProvider: .openAI,
            rewriteEnabled: false
        )
        store.saveTranscriptionEngine(.fluidAudio)
        let audioURL = makeAudioFileURL()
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

private actor TestAudioCaptureService: AudioCaptureService, AudioLevelSource {
    private let audioFileURL: URL
    private let audioLevelBridge = AudioLevelBridge()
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
        return (audioFileURL, audioDurationSeconds)
    }

    func cancelRecording() async {
        cancelCount += 1
        await cancelGate?.wait()
    }

    func prewarm() async {}

    func counts() -> (start: Int, activate: Int, stop: Int, cancel: Int) {
        (startCount, activationCount, stopCount, cancelCount)
    }

    func makeAudioLevelStream() async -> AsyncStream<Double> {
        audioLevelBridge.makeStream()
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

private actor TestTranscriptionService: AudioFileTranscriptionService {
    enum Outcome: Sendable {
        case success(String)
        case failure(any Error & Sendable)
    }

    private(set) var outcome: Outcome
    private var gate: TestSuspensionGate?
    private var nilPromptGate: TestSuspensionGate?
    private var nilPromptOutcome: Outcome?

    func setGate(_ gate: TestSuspensionGate) { self.gate = gate }
    func setNilPromptGate(_ gate: TestSuspensionGate) { nilPromptGate = gate }
    func setNilPromptOutcome(_ outcome: Outcome) { nilPromptOutcome = outcome }
    private var callCountValue = 0
    private var lastInvocationValue: (fileURL: URL, languageCode: String?, prompt: String?, duration: TimeInterval?)?
    private var promptsValue: [String?] = []

    init(result: String) {
        self.outcome = .success(result)
    }

    init(outcome: Outcome) {
        self.outcome = outcome
    }

    func setOutcome(_ outcome: Outcome) {
        self.outcome = outcome
    }

    func transcribe(
        audioFileAt fileURL: URL,
        languageCode: String?,
        prompt: String?,
        audioDurationSeconds: TimeInterval?
    ) async throws -> TranscriptionResult {
        callCountValue += 1
        lastInvocationValue = (
            fileURL: fileURL, languageCode: languageCode, prompt: prompt, duration: audioDurationSeconds
        )
        promptsValue.append(prompt)
        #expect(!fileURL.path.isEmpty)
        if prompt == nil {
            await nilPromptGate?.wait()
            try Task.checkCancellation()
            if let nilPromptOutcome {
                switch nilPromptOutcome {
                case .success(let value):
                    return TranscriptionResult(text: value, languageCode: languageCode)
                case .failure(let error):
                    throw error
                }
            }
        }
        await gate?.wait()

        switch outcome {
        case .success(let value):
            return TranscriptionResult(text: value, languageCode: languageCode)
        case .failure(let error):
            throw error
        }
    }

    func callCount() -> Int {
        callCountValue
    }

    func prompts() -> [String?] {
        promptsValue
    }

    func lastInvocation() -> (fileURL: URL, languageCode: String?, prompt: String?, duration: TimeInterval?)? {
        lastInvocationValue
    }
}
