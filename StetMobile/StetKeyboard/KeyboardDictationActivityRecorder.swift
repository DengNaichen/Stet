import Foundation

@MainActor
final class QueuedKeyboardDictationActivityRecorder: DictationActivityRecording {
    private let queue: KeyboardDictationRecordQueue

    init(queue: KeyboardDictationRecordQueue = .shared) {
        self.queue = queue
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

        queue.enqueue(
            PendingKeyboardDictationRecord(
                id: UUID().uuidString,
                rawText: trimmedRaw,
                llmText: recordedLLM,
                finalText: trimmedFinal,
                startedAt: startedAt,
                completedAt: completedAt,
                durationSeconds: max(0, durationSeconds)
            )
        )
    }
}
