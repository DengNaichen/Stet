#if os(macOS)
    @preconcurrency import AVFoundation
    import FluidAudio
    import Foundation
    import StetAI
    import os

    enum FluidAudioTranscriptionError: LocalizedError, Equatable {
        case modelNotDownloaded
        case audioPreparationFailed
        case transcriptionFailed(String)

        nonisolated var errorDescription: String? {
            switch self {
            case .modelNotDownloaded:
                return "Parakeet model is not downloaded. Open Settings → Local Transcription and download it."
            case .audioPreparationFailed:
                return "Stet could not prepare audio for Parakeet transcription."
            case .transcriptionFailed(let message):
                return "Parakeet transcription failed: \(message)"
            }
        }
    }

    /// Transcribes captured audio with the NVIDIA Parakeet ASR model via
    /// FluidAudio. When `LocalParakeetContextManager.shared` already has the right
    /// version loaded the manager is reused; otherwise a transient `AsrManager`
    /// is created, used, and torn down so memory returns to baseline.
    final class FluidAudioTranscriptionService: AudioFileTranscriptionService, @unchecked Sendable {
        private let modelVersion: AsrModelVersion
        private let modelManager: FluidAudioModelManager
        private let modelLoader: @Sendable (AsrModelVersion) async throws -> AsrModels
        private let contextManagerProvider: @MainActor @Sendable () -> LocalParakeetContextManager
        private let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
            category: "FluidAudio"
        )

        init(
            modelManager: FluidAudioModelManager = FluidAudioModelManager(),
            modelLoader: (@Sendable (AsrModelVersion) async throws -> AsrModels)? = nil,
            contextManagerProvider: (@MainActor @Sendable () -> LocalParakeetContextManager)? = nil
        ) throws {
            guard modelManager.isModelDownloaded() else {
                throw FluidAudioTranscriptionError.modelNotDownloaded
            }
            self.modelVersion = FluidAudioModelManager.version
            self.modelManager = modelManager
            self.modelLoader =
                modelLoader ?? { version in
                    try await FluidAudioModelManager.loadModel(version: version)
                }
            self.contextManagerProvider =
                contextManagerProvider ?? { LocalParakeetContextManager.shared }
        }

        func isPrewarmed() async -> Bool {
            let manager = await contextManagerProvider()
            let version = modelVersion
            return await MainActor.run {
                manager.managerIfLoaded(matching: version) != nil
            }
        }

        /// Loads the ASR model into the shared context manager if nothing is
        /// loaded, so the existing parallel-prewarm path in
        /// `ConfigurableSpeechService` works for Parakeet.
        func prewarm() async throws {
            let manager = await contextManagerProvider()
            let loader = modelLoader
            let version = modelVersion
            try await manager.loadModel(version: version) { v in
                try await loader(v)
            }
        }

        func transcribe(
            audioFileAt fileURL: URL,
            languageCode: String?,
            prompt: String?,
            audioDurationSeconds: TimeInterval?
        ) async throws -> TranscriptionResult {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw OpenAIError.fileNotFound(fileURL)
            }

            let startedAt = ProcessInfo.processInfo.systemUptime
            let samplePreparationStartedAt = startedAt
            let samples: [Float]
            do {
                samples = try MacNormalizedAudioSamples.read(from: fileURL, allowConversion: true)
            } catch {
                logger.error("Failed to prepare audio for Parakeet: \(error.localizedDescription, privacy: .public)")
                throw FluidAudioTranscriptionError.audioPreparationFailed
            }
            let samplePreparationMs = SpeechTiming.elapsedMilliseconds(since: samplePreparationStartedAt)

            // Pad with 1s of silence so the decoder can emit final punctuation
            // (matches VoiceInk's FluidAudioTranscriptionService behaviour).
            let trailingSilenceSamples = 16_000
            let maxSingleChunkSamples = 240_000
            var paddedSamples = samples
            if paddedSamples.count + trailingSilenceSamples <= maxSingleChunkSamples {
                paddedSamples.append(contentsOf: [Float](repeating: 0, count: trailingSilenceSamples))
            }

            let context = await contextManagerProvider()
            let reusedManager = await context.managerIfLoaded(matching: modelVersion)

            let (resultText, inferenceMs, totalMs) = try await withLocalASRContext(
                prewarmed: reusedManager,
                makeTransient: {
                    let models = try await modelLoader(modelVersion)
                    let manager = AsrManager(config: .default)
                    try await manager.loadModels(models)
                    return manager
                },
                release: { await $0.cleanup() }
            ) { manager in
                let inferenceStartedAt = ProcessInfo.processInfo.systemUptime
                do {
                    var decoderState = try TdtDecoderState()
                    let result = try await manager.transcribe(paddedSamples, decoderState: &decoderState)
                    return (
                        result.text, SpeechTiming.elapsedMilliseconds(since: inferenceStartedAt),
                        SpeechTiming.elapsedMilliseconds(since: startedAt)
                    )
                } catch {
                    logger.error(
                        "Parakeet failed audioDurationSeconds=\(SpeechTiming.formatDurationSeconds(audioDurationSeconds)) samplePreparationMs=\(SpeechTiming.formatMilliseconds(samplePreparationMs)) inferenceMs=\(SpeechTiming.formatMilliseconds(SpeechTiming.elapsedMilliseconds(since: inferenceStartedAt))) languageCode=\(languageCode ?? "auto") error=\(error.localizedDescription)"
                    )
                    throw FluidAudioTranscriptionError.transcriptionFailed(error.localizedDescription)
                }
            }
            let transcript = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transcript.isEmpty else {
                throw SpeechServiceError.emptyTranscription
            }

            logger.info(
                "Parakeet completed audioDurationSeconds=\(SpeechTiming.formatDurationSeconds(audioDurationSeconds)) sampleCount=\(samples.count) samplePreparationMs=\(SpeechTiming.formatMilliseconds(samplePreparationMs)) inferenceMs=\(SpeechTiming.formatMilliseconds(inferenceMs)) totalMs=\(SpeechTiming.formatMilliseconds(totalMs)) textChars=\(transcript.count) languageCode=\(languageCode ?? "auto") reusedLoadedContext=\(reusedManager != nil)"
            )

            return .init(text: transcript, languageCode: languageCode)
        }
    }
#endif
