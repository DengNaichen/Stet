import Foundation

enum RetiredDictationModelCleanup {
    static func removeWhisperModel(
        from applicationSupportDirectory: URL? = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first,
        fileManager: FileManager = .default
    ) {
        guard let applicationSupportDirectory else { return }
        let modelDirectory =
            applicationSupportDirectory
            .appendingPathComponent("Stet", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent("Whisper", isDirectory: true)
        guard fileManager.fileExists(atPath: modelDirectory.path) else { return }
        try? fileManager.removeItem(at: modelDirectory)
    }
}
