import AVFoundation
import Foundation
import StetCore

@MainActor
protocol DictationActivityRecording: AnyObject {
    func recordCompletedSession(
        rawText: String,
        llmText: String?,
        finalText: String,
        startedAt: Date,
        completedAt: Date,
        durationSeconds: Double
    )
}

@MainActor
final class NoOpDictationActivityRecorder: DictationActivityRecording {
    func recordCompletedSession(
        rawText _: String,
        llmText _: String?,
        finalText _: String,
        startedAt _: Date,
        completedAt _: Date,
        durationSeconds _: Double
    ) {}
}

enum DictationCoordinatorPhase: Equatable, Sendable {
    case inactive
    case loading
    case idle
    case starting(sessionId: String)
    case recording(sessionId: String)
    case transcribing(sessionId: String)
    case rewriting(sessionId: String)
    case failed(message: String)
}

enum DictationCoordinatorEvent: Sendable {
    case loading
    case ready(engineName: String)
    case starting(sessionId: String)
    case recording(sessionId: String)
    case transcribing(sessionId: String)
    case rewriting(sessionId: String)
    case partialTranscript(sessionId: String, text: String)
    case completed(sessionId: String, text: String, metrics: ASRMetrics?)
    case failed(sessionId: String?, message: String)
}

@MainActor
protocol DictationSessionCoordinating: AnyObject {
    var events: AsyncStream<DictationCoordinatorEvent> { get }
    var phase: DictationCoordinatorPhase { get }

    func start()
    func recoverAudioSession()
    func startRecording(sessionId: String)
    func stopRecording(sessionId: String?)
    func cancelRecording(sessionId: String)
    func shutdown() async
}

@MainActor
final class DictationSessionCoordinator: DictationSessionCoordinating {
    typealias ResourcePreparation = @MainActor () async throws -> Void

    let events: AsyncStream<DictationCoordinatorEvent>
    private(set) var phase: DictationCoordinatorPhase = .inactive

    private let continuation: AsyncStream<DictationCoordinatorEvent>.Continuation
    private let engine: any ASREngine
    private let prepareResources: ResourcePreparation
    private let permissionProvider: any MicrophonePermissionProviding
    private let postProcessor: any TranscriptPostProcessing
    private let notificationCenter: NotificationCenter
    private let observesAudioSessionNotifications: Bool
    private let timingStore: DictationTimingStore
    private let activityRecorder: any DictationActivityRecording

    private struct SessionTimingDraft {
        let sessionId: String
        var startedAtDate: Date
        var startRequestedAt: TimeInterval
        var recordingStartedAt: TimeInterval?
        var startMs: Int = 0
        var stopRequestedAt: TimeInterval?
        var localFinalizeMs: Int = 0
        var rewriteMs: Int?
    }

    private var activeSessionId: String?
    private var pendingStopAfterStart = false
    private var timingDraft: SessionTimingDraft?
    private var isStarted = false
    private var lifecycleGeneration = UUID()
    private var bootstrapGeneration: UUID?
    private var recoveryGeneration: UUID?
    private var startGeneration: UUID?
    private var rewriteGeneration: UUID?
    private var requiresAudioEngineReset = false

    private var bootstrapTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var rewriteTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var failuresTask: Task<Void, Never>?
    private var audioSessionObservers: [NSObjectProtocol] = []

    init(
        engine: any ASREngine,
        prepareResources: @escaping ResourcePreparation = {},
        permissionProvider: any MicrophonePermissionProviding,
        postProcessor: any TranscriptPostProcessing,
        notificationCenter: NotificationCenter = .default,
        observesAudioSessionNotifications: Bool = true,
        timingStore: DictationTimingStore? = nil,
        activityRecorder: (any DictationActivityRecording)? = nil
    ) {
        self.engine = engine
        self.prepareResources = prepareResources
        self.permissionProvider = permissionProvider
        self.postProcessor = postProcessor
        self.notificationCenter = notificationCenter
        self.observesAudioSessionNotifications = observesAudioSessionNotifications
        self.timingStore = timingStore ?? .shared
        self.activityRecorder = activityRecorder ?? NoOpDictationActivityRecorder()
        (events, continuation) = AsyncStream.makeStream()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        lifecycleGeneration = UUID()
        listenForResults()
        listenForEngineFailures()
        if observesAudioSessionNotifications {
            registerAudioSessionObservers()
        }
        bootstrap()
    }

    func recoverAudioSession() {
        guard isStarted else { return }
        if case .failed = phase {
            bootstrap()
            return
        }
        guard phase == .idle else { return }

        guard bootstrapTask == nil,
            recoveryTask == nil,
            startTask == nil
        else { return }
        let generation = UUID()
        let lifecycle = lifecycleGeneration
        recoveryGeneration = generation
        phase = .loading
        continuation.yield(.loading)
        recoveryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.recoveryGeneration == generation {
                    self.recoveryGeneration = nil
                    self.recoveryTask = nil
                }
            }

            do {
                try await self.prepareEngine()
                guard self.isCurrent(lifecycle: lifecycle),
                    self.recoveryGeneration == generation,
                    !Task.isCancelled
                else { return }
                self.phase = .idle
                self.continuation.yield(.ready(engineName: self.engine.name))
            } catch {
                guard self.isCurrent(lifecycle: lifecycle),
                    self.recoveryGeneration == generation,
                    !Task.isCancelled
                else { return }
                self.fail(sessionId: nil, message: error.localizedDescription)
            }
        }
    }

    func startRecording(sessionId: String) {
        guard phase == .idle,
            startTask == nil,
            recoveryTask == nil
        else { return }

        activeSessionId = sessionId
        pendingStopAfterStart = false
        timingDraft = SessionTimingDraft(
            sessionId: sessionId,
            startedAtDate: Date(),
            startRequestedAt: ProcessInfo.processInfo.systemUptime
        )
        phase = .starting(sessionId: sessionId)
        continuation.yield(.starting(sessionId: sessionId))

        let generation = UUID()
        let lifecycle = lifecycleGeneration
        startGeneration = generation
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.startGeneration == generation {
                    self.startGeneration = nil
                    self.startTask = nil
                    if self.shouldFinishCancelledStart(sessionId: sessionId) {
                        self.phase = .idle
                        self.continuation.yield(.ready(engineName: self.engine.name))
                    }
                }
            }

            do {
                try await self.engine.start(sessionId: sessionId)
                if var draft = self.timingDraft, draft.sessionId == sessionId {
                    draft.startMs = Self.elapsedMilliseconds(since: draft.startRequestedAt)
                    self.timingDraft = draft
                }
            } catch {
                guard self.isCurrent(lifecycle: lifecycle),
                    self.startGeneration == generation,
                    self.activeSessionId == sessionId,
                    !Task.isCancelled
                else { return }
                self.fail(sessionId: sessionId, message: error.localizedDescription)
                return
            }

            guard self.isCurrent(lifecycle: lifecycle) else { return }
            guard self.startGeneration == generation,
                self.activeSessionId == sessionId,
                !Task.isCancelled
            else {
                self.engine.cancel()
                return
            }

            self.finishStartingSession(sessionId: sessionId)
        }
    }

    func stopRecording(sessionId: String?) {
        guard let activeSessionId else { return }
        if let sessionId, sessionId != activeSessionId { return }

        switch phase {
        case .starting:
            markStopTimestampIfNeeded(for: activeSessionId)
            pendingStopAfterStart = true
            phase = .transcribing(sessionId: activeSessionId)
            continuation.yield(.transcribing(sessionId: activeSessionId))

        case .recording:
            markStopTimestampIfNeeded(for: activeSessionId)
            phase = .transcribing(sessionId: activeSessionId)
            continuation.yield(.transcribing(sessionId: activeSessionId))
            engine.stop()

        default:
            break
        }
    }

    func cancelRecording(sessionId: String) {
        guard activeSessionId == sessionId else { return }

        let isSettlingStart = startTask != nil
        activeSessionId = nil
        pendingStopAfterStart = false
        timingDraft = nil
        startTask?.cancel()
        rewriteTask?.cancel()
        rewriteGeneration = nil
        rewriteTask = nil
        engine.cancel()
        guard !isSettlingStart else { return }
        phase = .idle
        continuation.yield(.ready(engineName: engine.name))
    }

    func shutdown() async {
        guard isStarted else { return }
        isStarted = false
        lifecycleGeneration = UUID()

        let tasks = [
            bootstrapTask,
            recoveryTask,
            startTask,
            rewriteTask,
            resultsTask,
            failuresTask,
        ].compactMap { $0 }

        for task in tasks {
            task.cancel()
        }

        for observer in audioSessionObservers {
            notificationCenter.removeObserver(observer)
        }
        audioSessionObservers.removeAll()
        activeSessionId = nil
        pendingStopAfterStart = false
        bootstrapGeneration = nil
        recoveryGeneration = nil
        startGeneration = nil
        rewriteGeneration = nil
        phase = .inactive

        for task in tasks {
            await task.value
        }

        bootstrapTask = nil
        recoveryTask = nil
        startTask = nil
        rewriteTask = nil
        resultsTask = nil
        failuresTask = nil
        engine.teardown()
        continuation.finish()
    }

    private func bootstrap() {
        guard isStarted,
            bootstrapTask == nil,
            recoveryTask == nil,
            startTask == nil
        else { return }
        phase = .loading
        continuation.yield(.loading)

        let generation = UUID()
        let lifecycle = lifecycleGeneration
        bootstrapGeneration = generation
        bootstrapTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.bootstrapGeneration == generation {
                    self.bootstrapGeneration = nil
                    self.bootstrapTask = nil
                }
            }

            do {
                try await self.permissionProvider.requestPermission()
                try await self.prepareResources()
                try await self.prepareEngine()

                guard self.isCurrent(lifecycle: lifecycle),
                    self.bootstrapGeneration == generation,
                    !Task.isCancelled
                else { return }
                self.phase = .idle
                self.continuation.yield(.ready(engineName: self.engine.name))
            } catch {
                guard self.isCurrent(lifecycle: lifecycle),
                    self.bootstrapGeneration == generation,
                    !Task.isCancelled
                else { return }
                self.fail(sessionId: nil, message: error.localizedDescription)
            }
        }
    }

    private func listenForResults() {
        let resultStream = engine.resultStream
        resultsTask = Task { @MainActor [weak self] in
            for await result in resultStream {
                guard !Task.isCancelled else { break }
                self?.handle(result)
            }
        }
    }

    private func listenForEngineFailures() {
        guard let failureReportingEngine = engine as? any MobileASREngineFailureReporting else {
            return
        }
        let failures = failureReportingEngine.failureStream
        failuresTask = Task { @MainActor [weak self] in
            for await failure in failures {
                guard !Task.isCancelled else { break }
                self?.handle(failure)
            }
        }
    }

    private func handle(_ result: ASRResult) {
        guard isStarted, activeSessionId == result.sessionId else { return }
        let sessionId = result.sessionId

        if result.isFinal {
            if var draft = timingDraft, draft.sessionId == sessionId, let stopAt = draft.stopRequestedAt {
                draft.localFinalizeMs = Self.elapsedMilliseconds(since: stopAt)
                timingDraft = draft
            }
            finalize(
                sessionId: sessionId,
                text: result.text,
                languageCode: result.languageCode,
                metrics: result.metrics
            )
        } else {
            continuation.yield(.partialTranscript(sessionId: sessionId, text: result.text))
        }
    }

    private func handle(_ failure: MobileASREngineFailure) {
        guard isStarted else { return }
        if let sessionId = failure.sessionId, sessionId != activeSessionId {
            return
        }
        fail(sessionId: failure.sessionId, message: failure.message)
    }

    private func finalize(
        sessionId: String,
        text: String,
        languageCode: String?,
        metrics: ASRMetrics?
    ) {
        guard activeSessionId == sessionId else { return }

        guard !text.isEmpty, postProcessor.isAvailable else {
            let finalText = TranscriptFinalizer.finalize(
                text, languageCode: languageCode, punctuationWidth: .normalize)
            complete(sessionId: sessionId, rawText: text, llmText: nil, text: finalText, metrics: metrics)
            return
        }

        phase = .rewriting(sessionId: sessionId)
        continuation.yield(.rewriting(sessionId: sessionId))
        rewriteTask?.cancel()
        let generation = UUID()
        let lifecycle = lifecycleGeneration
        rewriteGeneration = generation
        rewriteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.rewriteGeneration == generation {
                    self.rewriteGeneration = nil
                    self.rewriteTask = nil
                }
            }

            let rewriteStartedAt = ProcessInfo.processInfo.systemUptime
            let outcome = await self.postProcessor.processWithOutcome(text, languageCode: languageCode)
            if var draft = self.timingDraft, draft.sessionId == sessionId {
                draft.rewriteMs = Self.elapsedMilliseconds(since: rewriteStartedAt)
                self.timingDraft = draft
            }
            guard self.isCurrent(lifecycle: lifecycle),
                self.rewriteGeneration == generation,
                !Task.isCancelled,
                self.activeSessionId == sessionId
            else { return }
            // iOS rewrite is always a cloud provider, which formats punctuation itself.
            let finalText = TranscriptFinalizer.finalize(
                outcome.text, languageCode: languageCode, punctuationWidth: .preserve)
            self.complete(
                sessionId: sessionId,
                rawText: text,
                llmText: outcome.didRewrite ? finalText : nil,
                text: finalText,
                metrics: metrics
            )
        }
    }

    private func complete(
        sessionId: String,
        rawText: String,
        llmText: String?,
        text: String,
        metrics: ASRMetrics?
    ) {
        guard activeSessionId == sessionId else { return }

        let completedAt = Date()
        let activeDraft = timingDraft?.sessionId == sessionId ? timingDraft : nil
        let startedAt = activeDraft?.startedAtDate ?? completedAt
        let durationSeconds = resolvedDurationSeconds(
            metrics: metrics,
            draft: activeDraft,
            startedAt: startedAt,
            completedAt: completedAt
        )

        recordCompletedTiming(sessionId: sessionId, metrics: metrics)
        if !text.isEmpty {
            postProcessor.recordDictionaryHits(in: text)
        }
        activeSessionId = nil
        pendingStopAfterStart = false
        timingDraft = nil
        phase = .idle
        continuation.yield(.completed(sessionId: sessionId, text: text, metrics: metrics))

        activityRecorder.recordCompletedSession(
            rawText: rawText,
            llmText: llmText,
            finalText: text,
            startedAt: startedAt,
            completedAt: completedAt,
            durationSeconds: durationSeconds
        )
    }

    private func finishStartingSession(sessionId: String) {
        guard activeSessionId == sessionId else {
            engine.cancel()
            return
        }

        if pendingStopAfterStart {
            pendingStopAfterStart = false
            phase = .transcribing(sessionId: sessionId)
            continuation.yield(.transcribing(sessionId: sessionId))
            engine.stop()
            return
        }

        if var draft = timingDraft, draft.sessionId == sessionId {
            draft.startedAtDate = Date()
            draft.recordingStartedAt = ProcessInfo.processInfo.systemUptime
            timingDraft = draft
        }
        phase = .recording(sessionId: sessionId)
        continuation.yield(.recording(sessionId: sessionId))
        postProcessor.prewarm()
    }

    private func fail(sessionId: String?, message: String) {
        guard isStarted else { return }
        if activeSessionId != nil {
            engine.cancel()
        }
        startTask?.cancel()
        rewriteTask?.cancel()
        rewriteTask = nil
        rewriteGeneration = nil
        activeSessionId = nil
        pendingStopAfterStart = false
        timingDraft = nil
        phase = .failed(message: message)
        continuation.yield(.failed(sessionId: sessionId, message: message))
    }

    private func resolvedDurationSeconds(
        metrics: ASRMetrics?,
        draft: SessionTimingDraft?,
        startedAt: Date,
        completedAt: Date
    ) -> Double {
        if let audioDuration = metrics?.audioDuration, audioDuration > 0 {
            return audioDuration
        }
        if let draft {
            let startUptime = draft.recordingStartedAt ?? draft.startRequestedAt
            let endUptime = draft.stopRequestedAt ?? ProcessInfo.processInfo.systemUptime
            return max(0, endUptime - startUptime)
        }
        return max(0, completedAt.timeIntervalSince(startedAt))
    }

    private func markStopTimestampIfNeeded(for sessionId: String) {
        guard var draft = timingDraft, draft.sessionId == sessionId, draft.stopRequestedAt == nil else {
            return
        }
        draft.stopRequestedAt = ProcessInfo.processInfo.systemUptime
        timingDraft = draft
    }

    private func recordCompletedTiming(sessionId: String, metrics: ASRMetrics?) {
        guard let draft = timingDraft, draft.sessionId == sessionId else { return }
        let totalWaitMs: Int
        if let stopAt = draft.stopRequestedAt {
            totalWaitMs = Self.elapsedMilliseconds(since: stopAt)
        } else {
            totalWaitMs = draft.localFinalizeMs + (draft.rewriteMs ?? 0)
        }
        let audioDurationMs = metrics.map { max(0, Int(($0.audioDuration * 1_000).rounded())) }
        let routingTelemetry = (engine as? any MobileASREngineRoutingReporting)?.routingTelemetry(for: sessionId)
        timingStore.record(
            DictationTimingRecord(
                id: sessionId,
                recordedAt: Date(),
                audioDurationMs: audioDurationMs,
                startMs: draft.startMs,
                localFinalizeMs: draft.localFinalizeMs,
                rewriteMs: draft.rewriteMs,
                totalWaitMs: totalWaitMs,
                routedLanguageCode: routingTelemetry?.routedLanguageCode,
                detectedLanguageCode: routingTelemetry?.detectedLanguageCode,
                routingReason: routingTelemetry?.routingReason.rawValue,
                lidMs: routingTelemetry?.lidMs,
                analyzerPrepareMs: routingTelemetry?.analyzerPrepareMs,
                analyzerFinalizeMs: routingTelemetry?.analyzerFinalizeMs
            )
        )
    }

    private static func elapsedMilliseconds(since startedAt: TimeInterval) -> Int {
        max(0, Int(((ProcessInfo.processInfo.systemUptime - startedAt) * 1_000).rounded()))
    }

    private func isCurrent(lifecycle: UUID) -> Bool {
        isStarted && lifecycleGeneration == lifecycle
    }

    private func shouldFinishCancelledStart(sessionId: String) -> Bool {
        guard activeSessionId == nil else { return false }
        switch phase {
        case .starting(let phaseSessionId), .transcribing(let phaseSessionId):
            return phaseSessionId == sessionId
        default:
            return false
        }
    }

    private func prepareEngine() async throws {
        while true {
            if requiresAudioEngineReset {
                requiresAudioEngineReset = false
                do {
                    try await engine.resetAudio()
                } catch {
                    requiresAudioEngineReset = true
                    throw error
                }
            } else {
                try await engine.prepare()
            }

            guard requiresAudioEngineReset else { return }
        }
    }

    private func registerAudioSessionObservers() {
        let interruptionObserver = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard
                let info = notification.userInfo,
                let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                let type = AVAudioSession.InterruptionType(rawValue: typeRaw),
                type == .ended,
                let self
            else { return }
            Task { @MainActor [self] in
                self.handleAudioSessionInvalidation(
                    message: "The audio session was interrupted. Please try again."
                )
            }
        }

        let resetObserver = notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.handleAudioSessionInvalidation(
                    message: "Audio services were reset. Please try again.",
                    requiresEngineReset: true
                )
            }
        }

        audioSessionObservers = [interruptionObserver, resetObserver]
    }

    private func handleAudioSessionInvalidation(
        message: String,
        requiresEngineReset: Bool = false
    ) {
        if requiresEngineReset {
            requiresAudioEngineReset = true
        }
        if let activeSessionId {
            fail(sessionId: activeSessionId, message: message)
        } else {
            recoverAudioSession()
        }
    }
}
