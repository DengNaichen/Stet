#if os(macOS)
    import AVFoundation
    import Testing

    @testable import StetVisuals

    @Suite("Mac Dictation Audio Feature Analyzer")
    struct MacDictationAudioFeatureAnalyzerTests {
        @Test(arguments: [64, 512, 2048, 4096])
        func unwindowedRMSUsesActualFrames(count: Int) throws {
            let analyzer = try #require(MacDictationAudioFeatureAnalyzer())
            let expected = pow(Float(10), -45 / 20)
            let buffer = try makeBuffer(frames: count)
            let samples = try #require(buffer.floatChannelData?[0])
            for index in 0..<count {
                samples[index] = expected * sqrt(2) * sin(2 * .pi * Float(index) / 64)
            }

            let signals = analyzer.analyze(buffer: buffer)
            let rms = try #require(signals.inputRMS)
            #expect(abs(rms - expected) < 0.000_001)
            #expect((0.4...0.55).contains(signals.body))
            #expect(abs((signals.scaled(by: 0.35).inputRMS ?? 0) - rms * 0.35) < 0.000_001)
        }

        @Test func includesSamplesBeyondTheOldWindowAndIgnoresUnusedCapacity() throws {
            let analyzer = try #require(MacDictationAudioFeatureAnalyzer())
            let buffer = try makeBuffer(frames: 8192)
            let samples = try #require(buffer.floatChannelData?[0])
            for index in 0..<8192 {
                samples[index] = index < 2048 ? 0 : 0.1
            }
            buffer.frameLength = 4096
            let signals = analyzer.analyze(buffer: buffer)
            let rms = try #require(signals.inputRMS)
            #expect(abs(rms - 0.1 / sqrt(2)) < 0.000_01)
            #expect(signals.body > 0.9)
        }

        @Test(arguments: [false, true])
        func averagesChannelsBeforeMeasuringEnergy(interleaved: Bool) throws {
            let analyzer = try #require(MacDictationAudioFeatureAnalyzer())
            let buffer = try makeBuffer(frames: 32, channels: 2, interleaved: interleaved)
            let data = try #require(buffer.floatChannelData)
            for index in 0..<32 {
                data[0][index * buffer.stride] = 0.25
                data[1][index * buffer.stride] = -0.25
            }
            #expect(analyzer.analyze(buffer: buffer) == .zero)
            for index in 0..<32 {
                data[1][index * buffer.stride] = 0
            }
            let signals = analyzer.analyze(buffer: buffer)
            #expect(signals.inputRMS == 0.125)
            #expect(signals.body == 1)
        }

        @Test func handlesSilenceEmptyAndNonFiniteSamples() throws {
            let analyzer = try #require(MacDictationAudioFeatureAnalyzer())
            let buffer = try makeBuffer(frames: 1)
            let samples = try #require(buffer.floatChannelData?[0])
            for sample: Float in [0, .nan, .infinity] {
                samples[0] = sample
                #expect(analyzer.analyze(buffer: buffer) == .zero)
            }
            samples[0] = 0.0005
            let quiet = analyzer.analyze(buffer: buffer)
            #expect(quiet.body == 0)
            #expect(quiet.inputRMS == 0.0005)
            buffer.frameLength = 0
            #expect(analyzer.analyze(buffer: buffer) == .zero)
        }

        #if DEBUG
            @Test func workbenchFlowDistinguishesLowAndHighBands() throws {
                let spectrum = WorkbenchSpectrum()
                let buffer = try makeBuffer(frames: 2048)
                let samples = try #require(buffer.floatChannelData?[0])
                for frequency: Float in [160, 1600] {
                    for index in 0..<2048 {
                        samples[index] = sin(2 * .pi * frequency * Float(index) / 48_000)
                    }
                    let flow = spectrum.flow(buffer: buffer, level: 1)
                    #expect(frequency == 160 ? flow.x < -0.1 : flow.x > 0.1)
                }
            }
        #endif

        private func makeBuffer(
            frames: Int, channels: AVAudioChannelCount = 1, interleaved: Bool = false
        ) throws -> AVAudioPCMBuffer {
            let format = try #require(
                AVAudioFormat(
                    commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: channels, interleaved: interleaved
                ))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            return buffer
        }
    }
#endif
