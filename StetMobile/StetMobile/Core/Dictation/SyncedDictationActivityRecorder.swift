import Foundation
import StetCore

@MainActor
final class SyncedDictationActivityRecorder: DictationActivityRecording {
    typealias HistoryRecorder =
        @MainActor (
            _ rawText: String,
            _ llmText: String?,
            _ finalText: String,
            _ targetBundleID: String?,
            _ targetAppName: String?,
            _ timestamp: Date
        ) -> Void

    private let recordHistory: HistoryRecorder
    private let statsModel: DictationStatsModel
    private let bundleIdentifier: String?
    private let appName: String
    private let asyncStatsRecording: Bool

    init(
        historyService: DictationHistoryService? = nil,
        statsModel: DictationStatsModel = .shared,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        appName: String = "Stet iOS",
        asyncStatsRecording: Bool = true
    ) {
        let resolvedHistoryService = historyService ?? .shared
        self.recordHistory = { rawText, llmText, finalText, bundleID, targetAppName, timestamp in
            _ = resolvedHistoryService.recordCompleted(
                rawText: rawText,
                llmText: llmText,
                finalText: finalText,
                targetBundleID: bundleID,
                targetAppName: targetAppName,
                timestamp: timestamp,
                status: .completed
            )
        }
        self.statsModel = statsModel
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.asyncStatsRecording = asyncStatsRecording
    }

    init(
        recordHistory: @escaping HistoryRecorder,
        statsModel: DictationStatsModel,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        appName: String = "Stet iOS",
        asyncStatsRecording: Bool = false
    ) {
        self.recordHistory = recordHistory
        self.statsModel = statsModel
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.asyncStatsRecording = asyncStatsRecording
    }

    func recordCompletedSession(
        rawText: String,
        llmText: String?,
        finalText: String,
        startedAt: Date,
        completedAt: Date,
        durationSeconds: Double
    ) {
        let trimmedRaw = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFinal = finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty, !trimmedFinal.isEmpty else { return }

        let trimmedLLM = llmText?.trimmingCharacters(in: .whitespacesAndNewlines)
        let recordedLLM = trimmedLLM?.isEmpty == false ? trimmedLLM : nil

        recordHistory(trimmedRaw, recordedLLM, trimmedFinal, bundleIdentifier, appName, completedAt)

        let wordCount = DictationWordCounter.displayUnits(in: trimmedFinal)
        let normalizedDuration = max(0, durationSeconds)
        let statsModel = self.statsModel
        let bundleIdentifier = self.bundleIdentifier
        let appName = self.appName
        if asyncStatsRecording {
            Task.detached(priority: .utility) {
                statsModel.record(
                    startedAt: startedAt,
                    durationSeconds: normalizedDuration,
                    wordCount: wordCount,
                    targetBundleID: bundleIdentifier,
                    targetAppName: appName,
                    sourcePlatform: "iOS"
                )
            }
        } else {
            statsModel.record(
                startedAt: startedAt,
                durationSeconds: normalizedDuration,
                wordCount: wordCount,
                targetBundleID: bundleIdentifier,
                targetAppName: appName,
                sourcePlatform: "iOS"
            )
        }
    }

    func drainPendingKeyboardRecords(from queue: KeyboardDictationRecordQueue = .shared) {
        let pending = queue.drainAll()
        for record in pending {
            recordCompletedSession(
                rawText: record.rawText,
                llmText: record.llmText,
                finalText: record.finalText,
                startedAt: record.startedAt,
                completedAt: record.completedAt,
                durationSeconds: record.durationSeconds
            )
        }
    }
}
