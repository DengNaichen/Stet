import AVFoundation
import Foundation
import StetCore
import SwiftData
import Testing
@testable import StetMobile

@MainActor
struct DictationSessionCoordinatorTests {
    @Test
    func bootstrapPreparesDependenciesAndBecomesReady() async throws {
        let fixture = makeFixture()
        var events = fixture.coordinator.events.makeAsyncIterator()

        fixture.coordinator.start()

        expectLoading(try await nextEvent(&events))
        expectReady(try await nextEvent(&events), engineName: fixture.engine.name)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.engine.prepareCallCount == 1)
        #expect(fixture.permission.requestCallCount == 1)
        #expect(fixture.modelManager.downloadCallCount == 1)

        await fixture.coordinator.shutdown()
    }

    @Test
    func bootstrapCanUseEngineManagedPreparation() async throws {
        let engine = FakeASREngine()
        let permission = FakeMicrophonePermissionProvider()
        let coordinator = DictationSessionCoordinator(
            engine: engine,
            permissionProvider: permission,
            postProcessor: FakeTranscriptPostProcessor(),
            notificationCenter: NotificationCenter(),
            activityRecorder: NoOpDictationActivityRecorder()
        )
        var events = coordinator.events.makeAsyncIterator()

        coordinator.start()

        expectLoading(try await nextEvent(&events))
        expectReady(try await nextEvent(&events), engineName: engine.name)
        #expect(permission.requestCallCount == 1)
        #expect(engine.prepareCallCount == 1)
        await coordinator.shutdown()
    }

    @Test
    func startStopAndFinalResultCompleteTheSession() async throws {
        let fixture = makeFixture()
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)

        fixture.coordinator.startRecording(sessionId: "session-a")
        expectStarting(try await nextEvent(&events), sessionId: "session-a")
        expectRecording(try await nextEvent(&events), sessionId: "session-a")

        fixture.coordinator.stopRecording(sessionId: "session-a")
        expectTranscribing(try await nextEvent(&events), sessionId: "session-a")
        #expect(fixture.engine.stopCallCount == 1)

        fixture.engine.emitFinal(sessionId: "session-a", text: "hello world")
        expectCompleted(
            try await nextEvent(&events),
            sessionId: "session-a",
            text: "hello world"
        )
        #expect(fixture.coordinator.phase == .idle)

        await fixture.coordinator.shutdown()
    }

    @Test
    func runtimeEngineFailureFailsTheActiveSessionWithoutFallback() async throws {
        let fixture = makeFixture()
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)

        fixture.coordinator.startRecording(sessionId: "session-a")
        expectStarting(try await nextEvent(&events), sessionId: "session-a")
        expectRecording(try await nextEvent(&events), sessionId: "session-a")

        let message = "Apple Speech stopped unexpectedly."
        fixture.engine.emitFailure(sessionId: "session-a", message: message)

        expectFailed(
            try await nextEvent(&events),
            sessionId: "session-a",
            message: message
        )
        #expect(fixture.coordinator.phase == .failed(message: message))
        #expect(fixture.engine.startedSessionIds == ["session-a"])
        await fixture.coordinator.shutdown()
    }

    @Test
    func stopWhileEngineStartIsSuspendedStopsAfterStartCompletes() async throws {
        let engine = FakeASREngine(startMode: .suspended)
        let fixture = makeFixture(engine: engine)
        var events = fixture.coordinator.events.makeAsyncIterator()
        var engineStarts = engine.startCalls.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)

        fixture.coordinator.startRecording(sessionId: "session-a")
        expectStarting(try await nextEvent(&events), sessionId: "session-a")
        #expect(await engineStarts.next() == "session-a")

        fixture.coordinator.stopRecording(sessionId: "session-a")
        expectTranscribing(try await nextEvent(&events), sessionId: "session-a")

        engine.resumeStart()
        expectTranscribing(try await nextEvent(&events), sessionId: "session-a")
        #expect(engine.stopCallCount == 1)

        engine.emitFinal(sessionId: "session-a", text: "finished")
        expectCompleted(
            try await nextEvent(&events),
            sessionId: "session-a",
            text: "finished"
        )

        await fixture.coordinator.shutdown()
    }

    @Test
    func cancelAfterStopDuringSuspendedStartReturnsIdleAndAllowsAnotherSession() async throws {
        let engine = FakeASREngine(startMode: .suspended)
        let fixture = makeFixture(engine: engine)
        var events = fixture.coordinator.events.makeAsyncIterator()
        var engineStarts = engine.startCalls.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)

        fixture.coordinator.startRecording(sessionId: "session-a")
        expectStarting(try await nextEvent(&events), sessionId: "session-a")
        #expect(await engineStarts.next() == "session-a")
        fixture.coordinator.stopRecording(sessionId: "session-a")
        expectTranscribing(try await nextEvent(&events), sessionId: "session-a")

        fixture.coordinator.cancelRecording(sessionId: "session-a")
        engine.resumeStart()

        expectReady(try await nextEvent(&events), engineName: engine.name)
        #expect(fixture.coordinator.phase == .idle)

        fixture.coordinator.startRecording(sessionId: "session-b")
        expectStarting(try await nextEvent(&events), sessionId: "session-b")
        #expect(await engineStarts.next() == "session-b")
        #expect(engine.startedSessionIds == ["session-a", "session-b"])

        fixture.coordinator.cancelRecording(sessionId: "session-b")
        engine.resumeStart()
        expectReady(try await nextEvent(&events), engineName: engine.name)

        await fixture.coordinator.shutdown()
    }

    @Test
    func mediaServicesResetUsesEngineAudioResetWhileIdle() async throws {
        let fixture = makeFixture()
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)
        #expect(fixture.engine.prepareCallCount == 1)
        #expect(fixture.engine.resetAudioCallCount == 0)

        fixture.notificationCenter.post(
            name: AVAudioSession.mediaServicesWereResetNotification,
            object: nil
        )

        expectLoading(try await nextEvent(&events))
        expectReady(try await nextEvent(&events), engineName: fixture.engine.name)
        #expect(fixture.coordinator.phase == .idle)
        #expect(fixture.engine.prepareCallCount == 1)
        #expect(fixture.engine.resetAudioCallCount == 1)

        await fixture.coordinator.shutdown()
    }

    @Test
    func staleResultCannotCompleteANewerSession() async throws {
        let fixture = makeFixture()
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)

        try await beginTranscribing(
            fixture,
            sessionId: "session-a",
            events: &events
        )
        fixture.engine.emitFinal(sessionId: "session-a", text: "first")
        expectCompleted(
            try await nextEvent(&events),
            sessionId: "session-a",
            text: "first"
        )

        try await beginTranscribing(
            fixture,
            sessionId: "session-b",
            events: &events
        )
        fixture.engine.emitFinal(sessionId: "session-a", text: "stale")
        fixture.engine.emitFinal(sessionId: "session-b", text: "fresh")

        expectCompleted(
            try await nextEvent(&events),
            sessionId: "session-b",
            text: "fresh"
        )

        await fixture.coordinator.shutdown()
    }

    @Test
    func completedDictationRecordsHistoryAndIOSStatsWithoutRewrite() async throws {
        let container = try StetCloudDataContainer.makeInMemoryContainer()
        var recordedHistory: [(raw: String, llm: String?, final: String, bundleID: String?, appName: String?)] = []
        let activityRecorder = SyncedDictationActivityRecorder(
            recordHistory: { rawText, llmText, finalText, bundleID, appName, timestamp in
                recordedHistory.append((rawText, llmText, finalText, bundleID, appName))
                let context = ModelContext(container)
                context.insert(
                    HistoryEntry(
                        timestamp: timestamp,
                        rawText: rawText,
                        llmText: llmText,
                        finalText: finalText,
                        targetBundleID: bundleID,
                        targetAppName: appName,
                        status: .completed
                    )
                )
                try? context.save()
            },
            statsModel: DictationStatsModel(modelContainer: container),
            bundleIdentifier: "NaichengDeng.StetMobile",
            appName: "Stet iOS",
            asyncStatsRecording: false
        )
        let fixture = makeFixture(
            engine: FakeASREngine(),
            modelManager: FakeResourcePreparer(),
            activityRecorder: activityRecorder
        )
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)
        try await beginTranscribing(fixture, sessionId: "session-ios-1", events: &events)

        let metrics = ASRMetrics(audioDuration: 3.5, cpuDuration: 0.2, wallDuration: 0.3, rtf: 0.08)
        fixture.engine.emitFinal(sessionId: "session-ios-1", text: "hello 世界", metrics: metrics)
        expectCompleted(try await nextEvent(&events), sessionId: "session-ios-1", text: "hello 世界")

        #expect(recordedHistory.count == 1)
        #expect(recordedHistory[0].raw == "hello 世界")
        #expect(recordedHistory[0].llm == nil)
        #expect(recordedHistory[0].final == "hello 世界")
        #expect(recordedHistory[0].bundleID == "NaichengDeng.StetMobile")
        #expect(recordedHistory[0].appName == "Stet iOS")

        let context = ModelContext(container)
        let sessions = try context.fetch(FetchDescriptor<DictationSessionRecord>())
        #expect(sessions.count == 1)
        #expect(sessions[0].sourcePlatform == "iOS")
        #expect(sessions[0].targetAppName == "Stet iOS")
        #expect(sessions[0].targetBundleID == "NaichengDeng.StetMobile")
        #expect(sessions[0].wordCount == 3)
        #expect(sessions[0].durationSeconds == 3.5)

        let historyEntries = try context.fetch(FetchDescriptor<HistoryEntry>())
        #expect(historyEntries.count == 1)
        #expect(historyEntries[0].status == .completed)

        await fixture.coordinator.shutdown()
    }

    @Test
    func completedDictationWithRewriteRecordsRawLLMAndFinalText() async throws {
        let recorder = SpyDictationActivityRecorder()
        let postProcessor = FakeTranscriptPostProcessor { _ in "Hello, world!" }
        let fixture = makeFixture(
            engine: FakeASREngine(),
            modelManager: FakeResourcePreparer(),
            postProcessor: postProcessor,
            activityRecorder: recorder
        )
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)
        try await beginTranscribing(fixture, sessionId: "session-ios-2", events: &events)

        fixture.engine.emitFinal(sessionId: "session-ios-2", text: "uh hello world")
        guard case .rewriting(sessionId: "session-ios-2") = try await nextEvent(&events) else {
            Issue.record("Expected rewriting event")
            return
        }
        expectCompleted(try await nextEvent(&events), sessionId: "session-ios-2", text: "Hello, world!")

        #expect(recorder.records.count == 1)
        #expect(recorder.records[0].rawText == "uh hello world")
        #expect(recorder.records[0].llmText == "Hello, world!")
        #expect(recorder.records[0].finalText == "Hello, world!")
        #expect(recorder.records[0].durationSeconds >= 0)

        await fixture.coordinator.shutdown()
    }
    @Test
    func finalTextWithoutRewriteNormalizesPunctuationStripsPeriodAndRecordsDictionaryHits() async throws {
        let recorder = SpyDictationActivityRecorder()
        let postProcessor = FakeTranscriptPostProcessor()
        let fixture = makeFixture(postProcessor: postProcessor, activityRecorder: recorder)
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)
        try await beginTranscribing(fixture, sessionId: "session-ios-3", events: &events)

        fixture.engine.emitFinal(sessionId: "session-ios-3", text: " 你好,世界. ", languageCode: "zh-CN")
        expectCompleted(try await nextEvent(&events), sessionId: "session-ios-3", text: "你好，世界")

        #expect(recorder.records.first?.rawText == " 你好,世界. ")
        #expect(recorder.records.first?.llmText == nil)
        #expect(recorder.records.first?.finalText == "你好，世界")
        #expect(postProcessor.dictionaryHitTexts == ["你好，世界"])

        await fixture.coordinator.shutdown()
    }

    @Test
    func rewrittenFinalTextPassesLanguageKeepsPunctuationWidthAndStripsPeriod() async throws {
        let recorder = SpyDictationActivityRecorder()
        let postProcessor = FakeTranscriptPostProcessor { _ in "Ship it, 好的." }
        let fixture = makeFixture(postProcessor: postProcessor, activityRecorder: recorder)
        var events = fixture.coordinator.events.makeAsyncIterator()
        try await startAndBecomeReady(fixture, events: &events)
        try await beginTranscribing(fixture, sessionId: "session-ios-4", events: &events)

        fixture.engine.emitFinal(sessionId: "session-ios-4", text: "ship it 好的", languageCode: "en-US")
        guard case .rewriting(sessionId: "session-ios-4") = try await nextEvent(&events) else {
            Issue.record("Expected rewriting event")
            return
        }
        expectCompleted(try await nextEvent(&events), sessionId: "session-ios-4", text: "Ship it, 好的")

        #expect(postProcessor.rewriteLanguageCodes == ["en-US"])
        #expect(recorder.records.first?.llmText == "Ship it, 好的")
        #expect(postProcessor.dictionaryHitTexts == ["Ship it, 好的"])

        await fixture.coordinator.shutdown()
    }
}

@MainActor
private func makeFixture(
    engine: FakeASREngine = FakeASREngine(),
    modelManager: FakeResourcePreparer? = nil,
    postProcessor: FakeTranscriptPostProcessor? = nil,
    activityRecorder: (any DictationActivityRecording)? = nil
) -> CoordinatorFixture {
    let modelManager = modelManager ?? FakeResourcePreparer()
    let permission = FakeMicrophonePermissionProvider()
    let notificationCenter = NotificationCenter()
    let coordinator = DictationSessionCoordinator(
        engine: engine,
        prepareResources: {
            try await modelManager.downloadIfNeeded(for: "test-model")
        },
        permissionProvider: permission,
        postProcessor: postProcessor ?? FakeTranscriptPostProcessor(),
        notificationCenter: notificationCenter,
        activityRecorder: activityRecorder ?? NoOpDictationActivityRecorder()
    )
    return CoordinatorFixture(
        coordinator: coordinator,
        engine: engine,
        modelManager: modelManager,
        permission: permission,
        notificationCenter: notificationCenter
    )
}

@MainActor
private struct CoordinatorFixture {
    let coordinator: DictationSessionCoordinator
    let engine: FakeASREngine
    let modelManager: FakeResourcePreparer
    let permission: FakeMicrophonePermissionProvider
    let notificationCenter: NotificationCenter
}

@MainActor
private func startAndBecomeReady(
    _ fixture: CoordinatorFixture,
    events: inout AsyncStream<DictationCoordinatorEvent>.Iterator
) async throws {
    fixture.coordinator.start()
    expectLoading(try await nextEvent(&events))
    expectReady(try await nextEvent(&events), engineName: fixture.engine.name)
}

@MainActor
private func beginTranscribing(
    _ fixture: CoordinatorFixture,
    sessionId: String,
    events: inout AsyncStream<DictationCoordinatorEvent>.Iterator
) async throws {
    fixture.coordinator.startRecording(sessionId: sessionId)
    expectStarting(try await nextEvent(&events), sessionId: sessionId)
    expectRecording(try await nextEvent(&events), sessionId: sessionId)
    fixture.coordinator.stopRecording(sessionId: sessionId)
    expectTranscribing(try await nextEvent(&events), sessionId: sessionId)
}

private enum CoordinatorTestError: Error {
    case eventStreamEnded
}

private func nextEvent(
    _ events: inout AsyncStream<DictationCoordinatorEvent>.Iterator
) async throws -> DictationCoordinatorEvent {
    guard let event = await events.next() else {
        throw CoordinatorTestError.eventStreamEnded
    }
    return event
}

private func expectLoading(_ event: DictationCoordinatorEvent) {
    guard case .loading = event else {
        Issue.record("Expected loading event, got \(String(describing: event))")
        return
    }
}

private func expectReady(_ event: DictationCoordinatorEvent, engineName: String) {
    guard case .ready(let actualEngineName) = event else {
        Issue.record("Expected ready event, got \(String(describing: event))")
        return
    }
    #expect(actualEngineName == engineName)
}

private func expectStarting(_ event: DictationCoordinatorEvent, sessionId: String) {
    guard case .starting(let actualSessionId) = event else {
        Issue.record("Expected starting event, got \(String(describing: event))")
        return
    }
    #expect(actualSessionId == sessionId)
}

private func expectRecording(_ event: DictationCoordinatorEvent, sessionId: String) {
    guard case .recording(let actualSessionId) = event else {
        Issue.record("Expected recording event, got \(String(describing: event))")
        return
    }
    #expect(actualSessionId == sessionId)
}

private func expectTranscribing(_ event: DictationCoordinatorEvent, sessionId: String) {
    guard case .transcribing(let actualSessionId) = event else {
        Issue.record("Expected transcribing event, got \(String(describing: event))")
        return
    }
    #expect(actualSessionId == sessionId)
}

private func expectCompleted(
    _ event: DictationCoordinatorEvent,
    sessionId: String,
    text: String
) {
    guard case .completed(let actualSessionId, let actualText, _) = event else {
        Issue.record("Expected completed event, got \(String(describing: event))")
        return
    }
    #expect(actualSessionId == sessionId)
    #expect(actualText == text)
}

private func expectFailed(
    _ event: DictationCoordinatorEvent,
    sessionId: String,
    message: String
) {
    guard case .failed(let actualSessionId, let actualMessage) = event else {
        Issue.record("Expected failed event, got \(String(describing: event))")
        return
    }
    #expect(actualSessionId == sessionId)
    #expect(actualMessage == message)
}

private final class FakeASREngine: ASREngine, MobileASREngineFailureReporting {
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

@MainActor
private final class FakeResourcePreparer {
    private(set) var downloadCallCount = 0

    func downloadIfNeeded(for _: String) async throws {
        downloadCallCount += 1
    }
}

private final class FakeMicrophonePermissionProvider: MicrophonePermissionProviding, @unchecked Sendable {
    private(set) var requestCallCount = 0

    func requestPermission() async throws {
        requestCallCount += 1
    }
}

@MainActor
private final class FakeTranscriptPostProcessor: TranscriptPostProcessing {
    private let rewrite: ((String) async -> String)?
    private(set) var rewriteLanguageCodes: [String?] = []
    private(set) var dictionaryHitTexts: [String] = []

    var isAvailable: Bool { rewrite != nil }

    init(rewrite: ((String) async -> String)? = nil) {
        self.rewrite = rewrite
    }

    func processWithOutcome(_ transcript: String, languageCode: String?) async -> TranscriptPostProcessOutcome {
        rewriteLanguageCodes.append(languageCode)
        guard let rewrite else {
            return TranscriptPostProcessOutcome(text: transcript, didRewrite: false)
        }
        return TranscriptPostProcessOutcome(text: await rewrite(transcript), didRewrite: true)
    }

    func recordDictionaryHits(in finalText: String) {
        dictionaryHitTexts.append(finalText)
    }
}

@MainActor
private final class SpyDictationActivityRecorder: DictationActivityRecording {
    struct Record: Equatable {
        let rawText: String
        let llmText: String?
        let finalText: String
        let startedAt: Date
        let completedAt: Date
        let durationSeconds: Double
    }

    private(set) var records: [Record] = []

    func recordCompletedSession(
        rawText: String,
        llmText: String?,
        finalText: String,
        startedAt: Date,
        completedAt: Date,
        durationSeconds: Double
    ) {
        records.append(
            Record(
                rawText: rawText,
                llmText: llmText,
                finalText: finalText,
                startedAt: startedAt,
                completedAt: completedAt,
                durationSeconds: durationSeconds
            )
        )
    }
}
