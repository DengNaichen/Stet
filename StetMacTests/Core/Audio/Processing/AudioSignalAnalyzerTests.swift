#if os(macOS)
    import Foundation
    import Testing

    @testable import Stet

    @Suite("Audio Signal Analyzer")
    nonisolated struct AudioSignalAnalyzerTests {
        @Test func analyzeSilenceDetectsNoSpeech() async throws {
            let samples = Array(repeating: Float(0), count: 16_000)

            let analysis = try await AudioSignalAnalyzer.analyze(
                samples: samples,
                sampleRate: 16_000
            )

            #expect(analysis.shouldDiscardAsNoSpeech)
            #expect(analysis.speechFrameRatio == 0)
        }

        @Test func analyzeStationaryNoiseDetectsNoSpeech() async throws {
            let samples = TestSupport.makeStationaryNoiseSamples(count: 16_000)

            let analysis = try await AudioSignalAnalyzer.analyze(
                samples: samples,
                sampleRate: 16_000
            )

            #expect(analysis.shouldDiscardAsNoSpeech)
        }

        @Test func analyzeSpeechDetectsSpeechPresence() async throws {
            let samples = TestSupport.makeSpeechLikeSamples(count: 16_000, amplitude: 0.45)

            let analysis = try await AudioSignalAnalyzer.analyze(
                samples: samples,
                sampleRate: 16_000
            )

            #expect(!analysis.shouldDiscardAsNoSpeech)
            #expect(analysis.speechFrameRatio > 0)
        }

        @Test func analyzeCalculatesNoiseFloor() async throws {
            let samples = TestSupport.makeStationaryNoiseSamples(count: 16_000)

            let analysis = try await AudioSignalAnalyzer.analyze(
                samples: samples,
                sampleRate: 16_000
            )

            #expect(analysis.noiseFloorDBFS < 0)
            #expect(analysis.noiseFloorDBFS > -80)
        }

        @Test func analyzeCalculatesSpeechLevel() async throws {
            let samples = TestSupport.makeSpeechLikeSamples(count: 16_000, amplitude: 0.45)

            let analysis = try await AudioSignalAnalyzer.analyze(
                samples: samples,
                sampleRate: 16_000
            )

            #expect(analysis.speechLevelP75DBFS < 0)
            #expect(analysis.speechLevelP75DBFS > -60)
        }

    }
#endif
