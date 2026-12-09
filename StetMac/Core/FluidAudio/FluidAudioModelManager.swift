import FluidAudio
import Foundation
import StetCore

/// Manages the NVIDIA Parakeet V3 multilingual model via the FluidAudio SPM
/// package. Scope is intentionally narrow: a single hardcoded version (`v3`),
/// a download trigger, and a downloaded/not-downloaded status for the settings
/// UI. Mirrors the relevant slice of VoiceInk's `FluidAudioModelManager`.
struct FluidAudioModelManager: Sendable {
    nonisolated static let version: AsrModelVersion = .v3
    nonisolated static let displayName = "Parakeet V3 (Multilingual)"

    nonisolated init() {}

    nonisolated func isModelDownloaded() -> Bool {
        let cacheDirectory = AsrModels.defaultCacheDirectory(for: Self.version)
        return AsrModels.modelsExist(at: cacheDirectory, version: Self.version)
    }

    func downloadModel() async throws {
        _ = try await Self.withRegistryFallback {
            try await AsrModels.downloadAndLoad(version: Self.version)
        }
    }

    nonisolated static func loadModel(version: AsrModelVersion) async throws -> AsrModels {
        try await withRegistryFallback {
            try await AsrModels.loadFromCache(configuration: nil, version: version)
        }
    }

    nonisolated static func withRegistryFallback<T: Sendable>(
        prefersChina: Bool = ModelDownloadMirror.prefersChinaMirrors(),
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        // FluidAudio's loaders may redownload a corrupt cache, and the registry
        // is process-wide. Hold the lock across every Stet loader that uses it.
        try await ModelDownloadLock.withLock(key: "fluidaudio-registry", cache: ModelFileTransport.defaultCache) {
            let original = ModelRegistry.baseURL
            let mirror = "https://\(ModelDownloadMirror.huggingFaceChinaOrigin)"
            let official = "https://\(ModelDownloadMirror.huggingFaceOrigin)"
            let primary = prefersChina ? mirror : original
            defer { ModelRegistry.baseURL = original }
            ModelRegistry.baseURL = primary
            do {
                let result = try await operation()
                try Task.checkCancellation()
                return result
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                ModelRegistry.baseURL = primary == mirror ? official : mirror
                let result = try await operation()
                try Task.checkCancellation()
                return result
            }
        }
    }

    nonisolated func cacheDirectoryURL() -> URL {
        AsrModels.defaultCacheDirectory(for: Self.version)
    }
}
