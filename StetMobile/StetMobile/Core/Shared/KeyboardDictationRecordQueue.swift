import Darwin
import Foundation

@_silgen_name("flock")
private func stetQueueAdvisoryFlock(_ fileDescriptor: Int32, _ operation: Int32) -> Int32

struct PendingKeyboardDictationRecord: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let rawText: String
    let llmText: String?
    let finalText: String
    let startedAt: Date
    let completedAt: Date
    let durationSeconds: Double
}

/// Cross-process App Group JSON queue used by `StetKeyboard` to hand off completed dictation
/// records to the containing app for SwiftData / CloudKit history & stats persistence.
final class KeyboardDictationRecordQueue: @unchecked Sendable {
    static let shared = KeyboardDictationRecordQueue()

    private let processLock = NSLock()
    private let queueFileURL: URL?
    private let lockFileURL: URL?

    init(baseDirectoryURL: URL? = StetMobileAppGroup.containerURL) {
        self.queueFileURL = baseDirectoryURL?.appendingPathComponent("pending_keyboard_dictations.json")
        self.lockFileURL = baseDirectoryURL?.appendingPathComponent("pending_keyboard_dictations.lock")
    }

    func enqueue(_ record: PendingKeyboardDictationRecord) {
        withFileLock {
            var records = loadUnlocked()
            records.append(record)
            saveUnlocked(records)
        }
    }

    func drainAll() -> [PendingKeyboardDictationRecord] {
        withFileLock {
            let records = loadUnlocked()
            guard !records.isEmpty else { return [] }
            saveUnlocked([])
            return records
        }
    }

    private func withFileLock<T>(_ operation: () -> T) -> T {
        processLock.lock()
        defer { processLock.unlock() }

        guard let lockFileURL else { return operation() }
        let directory = lockFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let fd = Darwin.open(lockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return operation() }
        defer { _ = Darwin.close(fd) }

        guard stetQueueAdvisoryFlock(fd, LOCK_EX) == 0 else { return operation() }
        defer { _ = stetQueueAdvisoryFlock(fd, LOCK_UN) }

        return operation()
    }

    private func loadUnlocked() -> [PendingKeyboardDictationRecord] {
        guard let queueFileURL,
            let data = try? Data(contentsOf: queueFileURL),
            let records = try? JSONDecoder().decode([PendingKeyboardDictationRecord].self, from: data)
        else {
            return []
        }
        return records
    }

    private func saveUnlocked(_ records: [PendingKeyboardDictationRecord]) {
        guard let queueFileURL else { return }
        if records.isEmpty {
            try? FileManager.default.removeItem(at: queueFileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(records) else { return }
        try? data.write(to: queueFileURL, options: .atomic)
    }
}
