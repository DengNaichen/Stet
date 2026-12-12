import AVFoundation
import Testing

@testable import Stet

@Suite("Default Audio Post Processor", .serialized)
@MainActor
struct DefaultAudioPostProcessorTests {
    // Synchronous by design: this is the bounded MainActor obstruction used by the regression test.
    @MainActor private func waitForBackgroundWork(_ finished: DispatchSemaphore) -> Bool {
        finished.wait(timeout: .now() + 10) == .success
    }

    @Test func speechProcessingCanFinishWhileMainActorIsOccupied() async throws {
        // Exercise analysis, gain rewriting, and silence trimming with a real PCM file.
        let speech = TestSupport.makeSpeechLikeSamples(amplitude: 1_050)
        let fileURL = try TestSupport.makePCMFileURL(
            samples: speech + Array(repeating: 0, count: 32_000) + speech)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let processor = Self.makePostProcessor(interactionSoundsEnabled: false)
        let finished = DispatchSemaphore(value: 0)
        let processing = Task.detached {
            defer { finished.signal() }
            return try await processor.processAudioFile(at: fileURL, duration: 4)
        }
        // MainActor cannot execute work during this wait. A hidden hop to it must fail,
        // while file I/O, VAD and DSP running in the background can finish normally.
        let completedWithoutMainActor = waitForBackgroundWork(finished)
        let result = try await processing.value
        defer {
            for url in result.cleanupURLs { try? FileManager.default.removeItem(at: url) }
        }
        #expect(completedWithoutMainActor)
        #expect(!result.shouldDiscardAsNoSpeech)
        #expect(result.url != fileURL)
        let output = try Self.audioSummary(at: result.url)
        #expect(output.duration < 3)
        #expect(output.duration > 1.8)
        #expect(output.sampleRate == TranscriptionUploadAudioFormat.macSampleRate)
        #expect(output.channelCount == TranscriptionUploadAudioFormat.macChannelCount)
    }

    enum NonSpeech: CaseIterable { case silence, noise, clicks, mixed }

    @Test(arguments: NonSpeech.allCases)
    func discardsNonSpeech(input: NonSpeech) async throws {
        let samples: [Int16] =
            switch input {
            case .silence: Array(repeating: 0, count: 16_000)
            case .noise: TestSupport.makeStationaryNoiseSamples()
            case .clicks: Self.makeKeyboardClickSamples()
            case .mixed: Self.mixSamples(TestSupport.makeStationaryNoiseSamples(), Self.makeKeyboardClickSamples())
            }
        let fileURL = try TestSupport.makePCMFileURL(samples: samples)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let result = try await Self.makePostProcessor(interactionSoundsEnabled: false).processAudioFile(
            at: fileURL,
            duration: 1
        )

        #expect(result.shouldDiscardAsNoSpeech)
        #expect(result.url == fileURL)
    }

    @Test(arguments: [false, true])
    func quietSpeechIsRewrittenAndPreserved(withNoise: Bool) async throws {
        let speech = TestSupport.makeSpeechLikeSamples(amplitude: withNoise ? 1_200 : 1_050)
        let samples = withNoise ? Self.mixSamples(TestSupport.makeStationaryNoiseSamples(), speech) : speech
        let fileURL = try TestSupport.makePCMFileURL(samples: samples)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let result = try await Self.makePostProcessor(interactionSoundsEnabled: false).processAudioFile(
            at: fileURL,
            duration: 1
        )
        let outputURL = result.url
        let cleanupURLs = result.cleanupURLs
        defer {
            for url in cleanupURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        #expect(!result.shouldDiscardAsNoSpeech)
        #expect(outputURL != fileURL)
        #expect(Set(cleanupURLs) == Set([fileURL, outputURL]))

        let inputSummary = try Self.audioSummary(at: fileURL)
        let outputSummary = try Self.audioSummary(at: outputURL)
        #expect(inputSummary.sampleRate == outputSummary.sampleRate)
        #expect(inputSummary.channelCount == outputSummary.channelCount)
        #expect(abs(inputSummary.duration - outputSummary.duration) < 0.0001)
        #expect(outputSummary.rms > inputSummary.rms)
    }

    @Test func loudSpeechCaptureIsPassedThroughWithoutFurtherAmplification() async throws {
        let loudSpeech = TestSupport.makeSpeechLikeSamples(amplitude: 12_500)
        let fileURL = try TestSupport.makePCMFileURL(samples: loudSpeech)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let result = try await Self.makePostProcessor(interactionSoundsEnabled: false).processAudioFile(
            at: fileURL,
            duration: 1
        )

        #expect(!result.shouldDiscardAsNoSpeech)
        #expect(result.url == fileURL)
    }

    @Test func captureWithLongPauseIsTrimmed() async throws {
        let spoken = TestSupport.makeSpeechLikeSamples(amplitude: 12_500)
        let longPause = Array(repeating: Int16(0), count: 32_000)
        let samples = spoken + longPause + spoken

        let fileURL = try TestSupport.makePCMFileURL(samples: samples)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let result = try await Self.makePostProcessor(interactionSoundsEnabled: false).processAudioFile(
            at: fileURL,
            duration: 4
        )
        let outputURL = result.url
        let cleanupURLs = result.cleanupURLs
        let reportedDuration = result.duration
        defer {
            for url in cleanupURLs {
                try? FileManager.default.removeItem(at: url)
            }
        }

        #expect(!result.shouldDiscardAsNoSpeech)
        #expect(outputURL != fileURL)
        #if os(macOS)
            #expect(outputURL.pathExtension.lowercased() == "wav")
        #endif

        let inputSummary = try Self.audioSummary(at: fileURL)
        let outputSummary = try Self.audioSummary(at: outputURL)
        #expect(outputSummary.duration < (inputSummary.duration - 1.0))
        #expect(outputSummary.duration > 1.8)
        if let reportedDuration {
            #expect(abs(reportedDuration - outputSummary.duration) < 0.01)
        }
    }

    private static func makeKeyboardClickSamples() -> [Int16] {
        let sampleRate = 16_000.0
        let sampleCount = 16_000
        let clickCenters = [2_200, 4_900, 7_300, 10_200, 13_100]
        let clickWidth = 120

        return (0..<sampleCount).map { index -> Int16 in
            var sample = 0.0

            for center in clickCenters {
                let distance = abs(index - center)
                guard distance <= clickWidth else { continue }

                let normalizedDistance = Double(distance) / Double(clickWidth)
                let envelope = pow(max(0, 1 - normalizedDistance), 2.2)
                let time = Double(index) / sampleRate
                let click =
                    sin(2 * .pi * 2_800.0 * time) + 0.75 * sin(2 * .pi * 4_600.0 * time) + 0.35
                    * sin(2 * .pi * 6_100.0 * time)
                sample += 650.0 * envelope * click
            }

            return Int16(max(Double(Int16.min), min(sample, Double(Int16.max))))
        }
    }

    private static func mixSamples(_ lhs: [Int16], _ rhs: [Int16]) -> [Int16] {
        let sampleCount = max(lhs.count, rhs.count)
        return (0..<sampleCount).map { index in
            let left = index < lhs.count ? Int(lhs[index]) : 0
            let right = index < rhs.count ? Int(rhs[index]) : 0
            return Int16(
                max(
                    Int(Int16.min),
                    min(left + right, Int(Int16.max))
                )
            )
        }
    }

    private struct AudioSummary {
        let sampleRate: Double
        let channelCount: AVAudioChannelCount
        let duration: TimeInterval
        let rms: Double
    }

    private static func audioSummary(at fileURL: URL) throws -> AudioSummary {
        let audioFile = try AVAudioFile(forReading: fileURL)
        let samples = try Self.readSamples(from: fileURL)

        let sampleSum = samples.reduce(0.0) { partialResult, sample in
            let value = Double(sample)
            return partialResult + value * value
        }
        let rms = samples.isEmpty ? 0 : sqrt(sampleSum / Double(samples.count))

        return AudioSummary(
            sampleRate: audioFile.fileFormat.sampleRate,
            channelCount: audioFile.fileFormat.channelCount,
            duration: TimeInterval(audioFile.length) / audioFile.fileFormat.sampleRate,
            rms: rms
        )
    }

    private static func readSamples(from fileURL: URL) throws -> [Float] {
        let audioFile = try AVAudioFile(forReading: fileURL)
        let frameCount = AVAudioFrameCount(audioFile.length)
        guard frameCount > 0 else { return [] }

        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audioFile.processingFormat, frameCapacity: frameCount))
        try audioFile.read(into: buffer)
        guard let channelData = buffer.floatChannelData else { return [] }

        let length = Int(buffer.frameLength)
        return (0..<length).map { channelData[0][$0] }
    }

    private static func makePostProcessor(
        interactionSoundsEnabled: Bool = true,
        interactionSoundPreset: InteractionSoundPreset = .soft
    ) -> DefaultAudioPostProcessor {
        let defaults = TestSupport.makeUserDefaults()
        defaults.set(interactionSoundsEnabled, forKey: MacPreferences.interactionSoundsEnabled)
        defaults.set(interactionSoundPreset.rawValue, forKey: MacPreferences.interactionSoundPreset)
        let settingsStore = DictationSettingsStore(
            defaults: defaults,
            secretStore: TestSecretStore()
        )
        return DefaultAudioPostProcessor(settingsStore: settingsStore)
    }

}
