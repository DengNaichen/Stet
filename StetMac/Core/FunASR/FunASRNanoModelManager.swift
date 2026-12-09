#if os(macOS)
    import Foundation
    import StetASR
    import StetCore

    enum FunASRNanoModelError: LocalizedError, Equatable, Sendable {
        case modelDirectoryUnavailable
        case missingAssets([URL])

        nonisolated var errorDescription: String? {
            switch self {
            case .modelDirectoryUnavailable:
                return "Stet could not resolve the Fun-ASR models directory."
            case .missingAssets(let urls):
                return "Fun-ASR model components are missing: \(urls.map(\.lastPathComponent).joined(separator: ", "))."
            }
        }
    }

    nonisolated enum FunASRNanoModelAsset: CaseIterable, Equatable, Sendable {
        case languageModel
        case voiceActivityDetector

        nonisolated var fileName: String {
            switch self {
            case .languageModel: return "qwen3-0.6b-q4km.gguf"
            case .voiceActivityDetector: return "fsmn-vad.gguf"
            }
        }

        nonisolated var downloadURL: URL {
            let urlString =
                switch self {
                case .languageModel:
                    "https://huggingface.co/FunAudioLLM/Fun-ASR-Nano-GGUF/resolve/main/qwen3-0.6b-q4km.gguf"
                case .voiceActivityDetector:
                    "https://huggingface.co/FunAudioLLM/fsmn-vad-GGUF/resolve/main/fsmn-vad.gguf"
                }
            return URL(string: urlString)!
        }
    }

    nonisolated enum FunASRNanoInstallationProgress: Equatable, Sendable {
        case companion(FunASRNanoModelAsset, ModelFileProgress)
        case encoder(ANEInstallationProgress)

        var title: String {
            switch self {
            case .companion(.languageModel, _): String(localized: "Downloading speech decoder…")
            case .companion(.voiceActivityDetector, _): String(localized: "Downloading voice activity model…")
            case .encoder(.fetchingManifest): String(localized: "Checking acceleration model files…")
            case .encoder(.copying): String(localized: "Downloading acceleration model…")
            case .encoder(.compiling): String(localized: "Compiling acceleration model…")
            case .encoder(.preparing(let completed, let total)):
                String(localized: "Warming up acceleration (\(completed) of \(total))…")
            case .encoder(.waitingForIdle): String(localized: "Waiting for transcription to finish…")
            case .encoder(.ready): String(localized: "Ready")
            case .encoder(.disabled): String(localized: "Acceleration disabled")
            }
        }

        private var bytes: ModelFileProgress? {
            switch self {
            case .companion(_, let bytes), .encoder(.fetchingManifest(let bytes)), .encoder(.copying(let bytes)):
                bytes
            default: nil
            }
        }

        var fraction: Double? {
            if case .encoder(.preparing(let completed, let total)) = self, total > 0 {
                return Double(completed) / Double(total)
            }
            return bytes?.fraction
        }

        var byteLabel: String? {
            guard let bytes else { return nil }
            let completed = Double(bytes.completed) / 1_000_000
            if let total = bytes.total, let fraction = bytes.fraction {
                return String(
                    format: String(localized: "%d%% (%.1f MB / %.1f MB)"), Int((fraction * 100).rounded()),
                    completed, Double(total) / 1_000_000)
            }
            guard bytes.completed > 0 else { return nil }
            return String(format: String(localized: "%.1f MB downloaded"), completed)
        }
    }

    struct FunASRNanoModelManager: Sendable {
        typealias ProgressHandler = @Sendable (FunASRNanoInstallationProgress) -> Void
        typealias PrepareEncoder =
            @Sendable (URL, @escaping FunASRNanoANEInstaller.ProgressHandler) async throws -> Void

        private let modelsDirectoryProvider: @Sendable () throws -> URL
        private let prepareEncoder: PrepareEncoder
        private let downloader: ModelFileDownloader

        nonisolated init(
            modelsDirectoryProvider: (@Sendable () throws -> URL)? = nil,
            downloader: ModelFileDownloader = .shared,
            prepareEncoder: PrepareEncoder? = nil
        ) {
            self.prepareEncoder =
                prepareEncoder ?? { directory, progress in
                    let installer =
                        modelsDirectoryProvider == nil
                        ? FunASRNanoANEInstaller.shared
                        : FunASRNanoANEInstaller(
                            directoryProvider: { directory }, release: FunASRNanoANECatalog.bundled(),
                            downloader: downloader)
                    if ANEModelReadiness.installed(in: directory) != nil {
                        try await installer.prepareInstalled(progress: progress)
                    } else {
                        try await installer.download(progress: progress)
                    }
                }
            self.modelsDirectoryProvider =
                modelsDirectoryProvider ?? {
                    guard
                        let applicationSupportURL = FileManager.default.urls(
                            for: .applicationSupportDirectory,
                            in: .userDomainMask
                        ).first
                    else {
                        throw FunASRNanoModelError.modelDirectoryUnavailable
                    }
                    return
                        applicationSupportURL
                        .appendingPathComponent("Stet", isDirectory: true)
                        .appendingPathComponent("Models", isDirectory: true)
                        .appendingPathComponent("Fun-ASR-Nano", isDirectory: true)
                }
            self.downloader = downloader
        }

        nonisolated func modelFiles() throws -> FunASRNanoModelFiles {
            let directory = try modelsDirectoryProvider()
            return FunASRNanoModelFiles(
                encoder: ANEModelReadiness.installed(in: directory)?.compiledURL(in: directory)
                    ?? directory.appendingPathComponent(FunASRNanoANEManifest.compiledName, isDirectory: true),
                languageModel: directory.appendingPathComponent(FunASRNanoModelAsset.languageModel.fileName),
                voiceActivityDetector: directory.appendingPathComponent(
                    FunASRNanoModelAsset.voiceActivityDetector.fileName)
            )
        }

        nonisolated func isModelDownloaded() -> Bool {
            (try? resolvedModelFiles()) != nil
        }

        nonisolated func missingCompanionFiles(in directory: URL) -> [URL] {
            FunASRNanoModelAsset.allCases.compactMap { asset in
                let url = directory.appendingPathComponent(asset.fileName)
                return downloader.isAvailable(ModelFileRequest(official: asset.downloadURL), at: url) ? nil : url
            }
        }

        nonisolated func resolvedModelFiles() throws -> FunASRNanoModelFiles {
            let directory = try modelsDirectoryProvider()
            let missing = missingCompanionFiles(in: directory)
            guard missing.isEmpty else { throw FunASRNanoModelError.missingAssets(missing) }
            guard ANEModelReadiness.read(in: directory) != nil else { throw ANEModelInstallError.encoderNotReady }
            return try modelFiles()
        }

        nonisolated func modelsDirectoryURL() throws -> URL {
            let directory = try modelsDirectoryProvider()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        nonisolated func installDefaultModel(progress: @escaping ProgressHandler = { _ in }) async throws {
            try Task.checkCancellation()
            let directory = try modelsDirectoryProvider()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            guard ANEModelReadiness.supported else { throw ANEModelInstallError.unsupported }
            for asset in FunASRNanoModelAsset.allCases {
                let destination = directory.appendingPathComponent(asset.fileName)
                _ = try await downloader.file(ModelFileRequest(official: asset.downloadURL), at: destination) {
                    progress(.companion(asset, $0))
                }
            }
            try Task.checkCancellation()
            if ANEModelReadiness.read(in: directory) == nil {
                try await prepareEncoder(directory) { progress(.encoder($0)) }
            }
        }
    }
#endif
