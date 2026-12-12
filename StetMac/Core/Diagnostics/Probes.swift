import Foundation
import StetCore
import OSLog

nonisolated private let subsystem = "com.openwhispr.Stet"

nonisolated struct DictationTranscriptComparison: Codable, Sendable {
    enum Outcome: String, Codable, Sendable {
        case rewritten
        case fallbackAfterRewriteFailure = "fallback_after_rewrite_failure"
    }

    let provider: String
    let outcome: Outcome
    let changed: Bool
    let rawTranscript: String
    let finalTranscript: String
    let languageCode: String?
    let errorDescription: String?

    init(
        provider: DictationProvider,
        outcome: Outcome,
        rawTranscript: String,
        finalTranscript: String,
        languageCode: String? = nil,
        errorDescription: String? = nil
    ) {
        self.provider = provider.rawValue
        self.outcome = outcome
        self.changed = rawTranscript != finalTranscript
        self.rawTranscript = rawTranscript
        self.finalTranscript = finalTranscript
        self.languageCode = languageCode
        self.errorDescription = errorDescription
    }

}

actor DictationTranscriptTrace {
    static let shared = DictationTranscriptTrace()
    private let logger = Logger(subsystem: subsystem, category: "transcript-trace")

    func record(
        provider: DictationProvider,
        outcome: DictationTranscriptComparison.Outcome,
        rawTranscript: String,
        finalTranscript: String,
        languageCode: String? = nil,
        errorDescription: String? = nil
    ) {
        let comparison = DictationTranscriptComparison(
            provider: provider,
            outcome: outcome,
            rawTranscript: rawTranscript,
            finalTranscript: finalTranscript,
            languageCode: languageCode,
            errorDescription: errorDescription
        )
        logger.info("\(self.formattedLine(for: comparison), privacy: .public)")
    }

    private func formattedLine(for comparison: DictationTranscriptComparison) -> String {
        let emoji: String =
            switch comparison.outcome {
            case .rewritten:
                comparison.changed ? "🟢 ✨" : "⚪️ 🟰"
            case .fallbackAfterRewriteFailure:
                "🔴 🚨"
            }

        var parts = [
            "\(emoji) TranscriptTrace",
            "provider=\(comparison.provider)",
            "outcome=\(comparison.outcome.rawValue)",
            "changed=\(comparison.changed)",
            "lang=\(comparison.languageCode ?? "unknown")",
            "raw=\(String(reflecting: comparison.rawTranscript))",
            "final=\(String(reflecting: comparison.finalTranscript))",
        ]

        if let errorDescription = comparison.errorDescription, !errorDescription.isEmpty {
            parts.append("error=\(String(reflecting: errorDescription))")
        }

        return parts.joined(separator: " ")
    }
}

actor DictationLatencyProbe {
    enum Stage: String, Hashable {
        case recordingFinished = "recording_finished"
        case transcriptionStarted = "transcription_started"
        case transcriptionCompleted = "transcription_completed"
        case rewriteCompleted = "rewrite_completed"
        case transcriptionFailed = "transcription_failed"
        case systemWriteCompleted = "system_write_completed"
        case systemWriteSkipped = "system_write_skipped"
        case systemWriteFailed = "system_write_failed"
    }

    private struct Session {
        let id: String
        let recordingFinishedAt: TimeInterval
        var lastStageAt: TimeInterval
        var reachedStages: Set<Stage> = []
    }

    static let shared = DictationLatencyProbe()
    private let logger = Logger(subsystem: subsystem, category: "dictation")

    private var activeSession: Session?

    func beginSession(audioDurationSeconds: TimeInterval?) {
        let now = ProcessInfo.processInfo.systemUptime
        let id = String(UUID().uuidString.prefix(8))
        activeSession = Session(
            id: id,
            recordingFinishedAt: now,
            lastStageAt: now,
            reachedStages: [.recordingFinished]
        )

        let audioDurationDescription: String
        if let audioDurationSeconds, audioDurationSeconds.isFinite, audioDurationSeconds >= 0 {
            audioDurationDescription = String(format: "%.3f", audioDurationSeconds)
        } else {
            audioDurationDescription = "unknown"
        }

        logger.info(
            "LatencyTrace id=\(id) stage=\(Stage.recordingFinished.rawValue) sinceRecordingFinishedMs=0 sincePreviousStageMs=0 audioDurationSeconds=\(audioDurationDescription)"
        )
    }

    func record(_ stage: Stage, note: String? = nil) {
        guard var session = activeSession else { return }
        guard !session.reachedStages.contains(stage) else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let sinceRecordingFinishedMs = (now - session.recordingFinishedAt) * 1_000
        let sincePreviousStageMs = (now - session.lastStageAt) * 1_000

        session.lastStageAt = now
        session.reachedStages.insert(stage)
        activeSession = session

        let roundedSinceRecordingFinished = String(format: "%.1f", sinceRecordingFinishedMs)
        let roundedSincePreviousStage = String(format: "%.1f", sincePreviousStageMs)
        let noteSuffix = note.map { " note=\($0)" } ?? ""

        logger.info(
            "LatencyTrace id=\(session.id) stage=\(stage.rawValue) sinceRecordingFinishedMs=\(roundedSinceRecordingFinished) sincePreviousStageMs=\(roundedSincePreviousStage)\(noteSuffix)"
        )

        if Self.terminalStages.contains(stage) {
            activeSession = nil
        }
    }

    private static let terminalStages: Set<Stage> = [
        .transcriptionFailed,
        .systemWriteCompleted,
        .systemWriteSkipped,
        .systemWriteFailed,
    ]
}

/// Keep each probe's state, timestamps and trace emission in the same critical section.
nonisolated private final class ProbeTimer: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> TimeInterval
    private var start: TimeInterval = 0
    private var previous: TimeInterval = 0

    init(now: @escaping @Sendable () -> TimeInterval) { self.now = now }

    func begin(if ready: @autoclosure () -> Bool = true, _ emit: (TimeInterval) -> Void) {
        lock.withLock {
            guard ready() else { return }
            start = now()
            previous = start
            emit(start)
        }
    }

    func record(if ready: @autoclosure () -> Bool, _ emit: (String, String) -> Void) {
        lock.withLock {
            guard ready() else { return }
            let time = now()
            emit(String(format: "%.1f", (time - start) * 1_000), String(format: "%.1f", (time - previous) * 1_000))
            previous = time
        }
    }
}

nonisolated final class DictationStartupProbe: @unchecked Sendable {
    private let timer: ProbeTimer
    private let onTrace: (@Sendable (String) -> Void)?

    init(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onTrace: (@Sendable (String) -> Void)? = nil
    ) {
        self.timer = ProbeTimer(now: now)
        self.onTrace = onTrace
    }

    enum Trigger: String {
        case hotkey
        case interface
    }

    enum Stage: String, Hashable {
        case triggerReceived = "trigger_received"
        case permissionsVerified = "permissions_verified"
        case panelShown = "panel_shown"
        case pipelineReady = "pipeline_ready"
        case microphonePermissionResolved = "microphone_permission_resolved"
        case audioCaptureStarted = "audio_capture_started"
        case firstBufferWritten = "first_buffer_written"
        case listeningStateEntered = "listening_state_entered"
        case failed = "failed"
        case cancelled = "cancelled"
    }

    private struct Session {
        let id: String
        let trigger: Trigger
        var reachedStages: Set<Stage> = []
    }

    static let shared = DictationStartupProbe()
    private let logger = Logger(subsystem: subsystem, category: "dictation")

    private var activeSession: Session?
    private let fileQueue = DispatchQueue(label: "Stet.startup-trace")
    private let traceFileURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("stet-startup-trace")
        .appendingPathExtension("log")

    func begin(trigger: Trigger) {
        timer.begin { _ in
            let id = String(UUID().uuidString.prefix(8))
            activeSession = Session(
                id: id,
                trigger: trigger,
                reachedStages: [.triggerReceived]
            )

            emitTraceLine(
                "StartupTrace id=\(id) trigger=\(trigger.rawValue) stage=\(Stage.triggerReceived.rawValue) sinceStartMs=0 sincePreviousStageMs=0"
            )
        }
    }

    func record(_ stage: Stage, note: String? = nil) {
        timer.record(if: activeSession?.reachedStages.contains(stage) == false) {
            roundedSinceStart, roundedSincePreviousStage in
            guard var session = activeSession else { return }
            session.reachedStages.insert(stage)
            activeSession = session
            let noteSuffix = note.map { " note=\($0)" } ?? ""

            emitTraceLine(
                "StartupTrace id=\(session.id) trigger=\(session.trigger.rawValue) stage=\(stage.rawValue) sinceStartMs=\(roundedSinceStart) sincePreviousStageMs=\(roundedSincePreviousStage)\(noteSuffix)"
            )

            if Self.shouldEndSession(afterRecording: stage, reachedStages: session.reachedStages) {
                activeSession = nil
            }
        }
    }

    private func emitTraceLine(_ line: String) {
        onTrace?(line)
        logger.info("\(line, privacy: .public)")
        let date = Date()
        fileQueue.async { self.appendTraceLine(line, at: date) }
    }

    private func appendTraceLine(_ line: String, at date: Date) {
        let timestamp = ISO8601DateFormatter().string(from: date)
        let payload = "\(timestamp) \(line)\n"

        if !FileManager.default.fileExists(atPath: traceFileURL.path) {
            FileManager.default.createFile(atPath: traceFileURL.path, contents: nil)
        }

        guard let data = payload.data(using: .utf8) else { return }

        do {
            let handle = try FileHandle(forWritingTo: traceFileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            logger.error("Failed to append startup trace file: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func shouldEndSession(afterRecording stage: Stage, reachedStages: Set<Stage>) -> Bool {
        if stage == .failed || stage == .cancelled {
            return true
        }

        let completedSuccessStages: Set<Stage> = [
            .firstBufferWritten,
            .listeningStateEntered,
        ]

        return completedSuccessStages.isSubset(of: reachedStages)
    }
}

nonisolated final class DictationRuntimeProbe: @unchecked Sendable {
    private let timer: ProbeTimer
    private let onTrace: (@Sendable (String) -> Void)?

    init(
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        onTrace: (@Sendable (String) -> Void)? = nil
    ) {
        self.timer = ProbeTimer(now: now)
        self.onTrace = onTrace
    }

    enum Stage: String, Hashable {
        case runBegan = "run_began"
        case runEnded = "run_ended"
        case appStateChange = "app_state_change"
        case actionDispatched = "action_dispatched"
        case stateTransition = "state_transition"
        case resultHandled = "result_handled"
        case panelShown = "panel_shown"
        case panelHidden = "panel_hidden"
        case pendingCopyDismissed = "pending_copy_dismissed"
        case pendingCopyCommitted = "pending_copy_committed"
        case captureStartRequested = "capture_start_requested"
        case captureStopRequested = "capture_stop_requested"
        case captureStarted = "capture_started"
        case captureStopped = "capture_stopped"
        case captureCancelled = "capture_cancelled"
        case captureStartError = "capture_start_error"
        case audioStopRequested = "audio_stop_requested"
        case meteringStarted = "metering_started"
        case meteringStopped = "metering_stopped"
    }

    private struct Run {
        let id: String
        let source: String
        let panelWasVisibleAtStart: Bool
    }

    private static let maxAdditionalLength = 180
    private var activeRun: Run?
    private var runCounter = 0

    static let shared = DictationRuntimeProbe()
    private let logger = Logger(subsystem: subsystem, category: "perftrace")

    func beginRun(trigger: String, source: String, panelVisible: Bool) {
        timer.begin(if: activeRun == nil) { now in
            runCounter += 1
            let id = String(format: "run_%04d_%d", runCounter, Int(now))
            activeRun = Run(id: id, source: source, panelWasVisibleAtStart: panelVisible)
            emit(
                .runBegan, elapsed: "0.0", previous: "0.0",
                details: "trigger=\(trigger) source=\(source) panelVisible=\(panelVisible)")
        }
    }

    func endRun(reason: String, details: String? = nil) {
        log(.runEnded, details: joinDetails(["reason=\(reason)", details]))
    }

    func markAppStateChange(from: String, to: String) {
        log(.appStateChange, details: "from=\(from) to=\(to)")
    }

    func markAction(_ action: String, details: String? = nil) {
        log(.actionDispatched, details: "action=\(action)\(details.map { " \($0)" } ?? "")")
    }

    func markPanelShown() {
        log(.panelShown)
    }

    func markPanelHidden() {
        log(.panelHidden)
    }

    func markPendingCopyDismissed() {
        log(.pendingCopyDismissed)
    }

    func markPendingCopyCommitted() {
        log(.pendingCopyCommitted)
    }

    func markStateTransition(from: DictationState, to: DictationState) {
        let fromLabel = "\(from)"
        let toLabel = "\(to)"
        log(.stateTransition, details: "from=\(fromLabel) to=\(toLabel)")
    }

    func markResultHandled(clipboardPending: Bool, textLength: Int) {
        log(
            .resultHandled,
            details: "clipboardPending=\(clipboardPending) textLength=\(textLength)"
        )
    }

    func markCaptureStartRequested() {
        log(.captureStartRequested)
    }

    func markCaptureStopRequested() {
        log(.captureStopRequested)
    }

    func markCaptureStarted() {
        log(.captureStarted)
    }

    func markCaptureStopped() {
        log(.captureStopped)
    }

    func markCaptureCancelled() {
        log(.captureCancelled)
    }

    func markCaptureStartError(_ message: String) {
        log(.captureStartError, details: message)
    }

    func markAudioStopRequested() {
        log(.audioStopRequested)
    }

    func markMeteringStarted() {
        log(.meteringStarted)
    }

    func markMeteringStopped() {
        log(.meteringStopped)
    }

    private func log(_ stage: Stage, details: String? = nil) {
        timer.record(if: activeRun != nil) { elapsed, previous in
            emit(stage, elapsed: elapsed, previous: previous, details: details)
            if stage == .runEnded { activeRun = nil }
        }
    }

    private func emit(_ stage: Stage, elapsed: String, previous: String, details: String?) {
        guard let run = activeRun else { return }
        let detailsSuffix = details.map { " \(self.clamp($0))" } ?? ""

        let line = """
            RuntimeTrace id=\(run.id) stage=\(stage.rawValue) \
            sinceRunMs=\(elapsed) \
            sincePrevMs=\(previous) \
            source=\(run.source) panelAtStart=\(run.panelWasVisibleAtStart)\(detailsSuffix)
            """
        onTrace?(line)
        logger.info("\(line, privacy: .public)")
    }

    private func clamp(_ value: String) -> String {
        value.count <= Self.maxAdditionalLength ? value : String(value.prefix(Self.maxAdditionalLength)) + "…"
    }

    private func joinDetails(_ values: [String?]) -> String {
        values.compactMap { $0 }.joined(separator: " ")
    }
}
