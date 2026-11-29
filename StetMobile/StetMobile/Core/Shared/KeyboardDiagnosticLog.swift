import Foundation
import OSLog

/// Lightweight, size-capped diagnostic log persisted under `Library/Caches` inside the shared
/// App Group container so keyboard extension runtime issues can be inspected via `devicectl`.
/// Never log transcripts, dictionary entries, or credentials here.
nonisolated enum KeyboardDiagnosticLog {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile.StetKeyboard",
        category: "KeyboardDiag"
    )
    private static let lock = NSLock()
    private static let maxBytes = 64 * 1024

    static var fileURL: URL? {
        StetMobileAppGroup.containerURL?
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Caches", isDirectory: true)
            .appendingPathComponent("keyboard_diag.log")
    }

    static func record(_ event: String) {
        logger.notice("\(event, privacy: .public)")
        guard let fileURL else { return }
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) \(event)\n"
        guard let data = line.data(using: .utf8) else { return }

        lock.withLock {
            let directory = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            if let existing = try? Data(contentsOf: fileURL) {
                var combined = existing
                combined.append(data)
                if combined.count > maxBytes {
                    combined = combined.suffix(maxBytes / 2)
                }
                try? combined.write(to: fileURL, options: .atomic)
            } else {
                try? data.write(to: fileURL, options: .atomic)
            }
        }
    }
}
