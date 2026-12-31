import Foundation
import Testing

@testable import Stet

@Suite("Meeting Audio Preprocessor")
struct MeetingAudioPreprocessorTests {
    private let preprocessor = MeetingAudioPreprocessor()

    @Test func detectsDelayedPlaybackAndCleansTheDiarizationMix() {
        let lag = 960
        let system = Self.noise(count: 16_000 * 5, amplitude: 0.5, seed: 1)
        let microphone = Self.delayedEcho(system, lag: lag)
        let prepared = preprocessor.prepare(microphone: microphone, system: system)

        #expect(prepared.echoDetection.isDetected)
        #expect(prepared.echoDetection.lagSamples == lag)
        #expect(prepared.echoDetection.meanCorrelation > 0.99)
        #expect(prepared.echoDetection.peakCorrelation > 0.99)

        let settled = 16_000..<system.count
        let difference = settled.map { prepared.diarizationSamples[$0] - system[$0] * 0.5 }
        #expect(Self.power(difference) < Self.power(microphone[settled]) * 0.01)
    }

    @Test func independentMicrophoneAndSilentSystemDoNotTriggerEchoDetection() {
        let system = Self.noise(count: 16_000 * 5, amplitude: 0.5, seed: 1)
        let microphone = Self.noise(count: system.count, amplitude: 0.5, seed: 2)
        let detection = preprocessor.detectAcousticEcho(microphone: microphone, system: system)
        #expect(!detection.isDetected)
        #expect(detection.peakCorrelation < 0.18)

        let prepared = preprocessor.prepare(
            microphone: microphone, system: Array(repeating: 0, count: microphone.count))
        #expect(prepared.echoDetection == .none)
        #expect(prepared.diarizationSamples == microphone.map { $0 * 0.5 })
    }

    @Test func oneActiveWindowIsInsufficientToDetectEcho() {
        let lag = 640
        let system =
            Self.noise(count: 16_000 * 2, amplitude: 0.5, seed: 3)
            + Array(repeating: 0, count: 16_000 * 3)
        let microphone = Self.delayedEcho(system, lag: lag)

        #expect(preprocessor.detectAcousticEcho(microphone: microphone, system: system) == .none)
    }

    @Test(arguments: [32_000, 32_173])
    func adaptiveFilterSuppressesDelayedEchoEnergy(sampleCount: Int) {
        let lag = 640
        let system = Self.noise(count: sampleCount, amplitude: 0.4, seed: 1)
        let microphone = Self.delayedEcho(system, lag: lag)
        let cleaned = preprocessor.suppressAcousticEcho(microphone: microphone, system: system, lagSamples: lag)

        #expect(cleaned.count == microphone.count)
        let settled = 8_000..<microphone.count
        #expect(Self.power(cleaned[settled]) < Self.power(microphone[settled]) * 0.01)
        #expect(Self.power(cleaned.suffix(320)) < Self.power(microphone.suffix(320)) * 0.01)
    }

    @Test(arguments: [48_000, 48_073])
    func doubleTalkPreservesIndependentNearEndSpeech(sampleCount: Int) {
        let lag = 640
        let system = Self.noise(count: sampleCount, amplitude: 0.15, seed: 1)
        let talk = 16_000..<32_000
        let nearEnd = talk.map { Float(sin(Double($0) * 0.19)) * 0.4 }
        var microphone = Self.delayedEcho(system, lag: lag)
        for (index, sample) in zip(talk, nearEnd) {
            microphone[index] += sample
        }

        let cleaned = preprocessor.suppressAcousticEcho(microphone: microphone, system: system, lagSamples: lag)

        let interior = 20_000..<30_000
        let desired = nearEnd[(interior.lowerBound - talk.lowerBound)..<(interior.upperBound - talk.lowerBound)]
        let error = zip(cleaned[interior], desired).map { $0 - $1 }
        #expect(Self.power(error) < Self.power(desired) * 0.015)
    }

    @Test func raisesWeakSpeechWhileLeavingLeadingNoiseAtItsOriginalLevel() {
        let samples = Self.weakSpeech()
        let gained = preprocessor.applyPositiveSpeechAwareGain(samples, targetDBFS: -22, maxGainDB: 12)

        #expect(gained.appliedGainDB == 12)
        #expect(gained.samples.prefix(4_000) == samples.prefix(4_000))
        #expect(Self.power(gained.samples.suffix(4_000)) > 10 * Self.power(samples.suffix(4_000)))
    }

    @Test func loudSpeechIsReturnedUnchanged() {
        var samples = Self.weakSpeech().map { $0 * 30 }
        samples[samples.count - 100] = 0.99
        let gained = preprocessor.applyPositiveSpeechAwareGain(samples, targetDBFS: -22, maxGainDB: 12)

        #expect(gained.appliedGainDB == 0)
        #expect(gained.samples == samples)
    }

    @Test func silenceAndBackgroundNoiseAreReturnedUnchanged() {
        let silence = [Float](repeating: 0, count: 16_000)
        let noise = Self.noise(count: silence.count, amplitude: 0.004, seed: 4)
        for samples in [silence, noise] {
            let gained = preprocessor.applyPositiveSpeechAwareGain(samples, targetDBFS: -22, maxGainDB: 12)
            #expect(gained.appliedGainDB == 0)
            #expect(gained.samples == samples)
        }
    }

    @Test func amplificationSoftLimitsPeaksWithoutHardClipping() {
        var samples = Self.weakSpeech()
        samples[12_000] = 0.28
        samples[16_000] = -0.42
        let gained = preprocessor.applyPositiveSpeechAwareGain(samples, targetDBFS: -22, maxGainDB: 12)

        #expect(gained.appliedGainDB == 12)
        #expect(gained.samples[12_000] > 0.85)
        #expect(gained.samples[16_000] < -gained.samples[12_000])
        #expect(gained.samples.allSatisfy { abs($0) <= 0.98 })
    }

    @Test func mixedTrackFallbackKeepsUngainedDiarizationAudio() {
        let samples = Self.weakSpeech()
        let prepared = preprocessor.prepare(mixedSamples: samples)

        #expect(prepared.echoDetection == .none)
        #expect(prepared.diarizationSamples == samples)
        #expect(prepared.transcriptionSamples.count == samples.count)
        #expect(prepared.appliedTranscriptionGainDB == 12)
        #expect(Self.power(prepared.transcriptionSamples) > Self.power(samples))
    }

    @Test func unequalSourceLengthsPreserveTheLongerTracksTail() {
        let prepared = preprocessor.prepare(microphone: [0.25, 0.5], system: [0.25])

        #expect(prepared.diarizationSamples == [0.25, 0.25])
        #expect(prepared.transcriptionSamples == prepared.diarizationSamples)
    }

    private static func weakSpeech() -> [Float] {
        noise(count: 8_000, amplitude: 0.0005, seed: 3)
            + (8_000..<24_000).map { Float(sin(Double($0) * 0.19)) * 0.018 }
    }

    private static func delayedEcho(_ samples: [Float], lag: Int) -> [Float] {
        Array(repeating: 0, count: lag) + samples.dropLast(lag).map { $0 * 0.55 }
    }

    private static func noise(count: Int, amplitude: Float, seed: UInt32) -> [Float] {
        var state = seed
        return (0..<count).map { _ in
            state = 1_664_525 &* state &+ 1_013_904_223
            return amplitude * (2 * Float(state) / Float(UInt32.max) - 1)
        }
    }

    private static func power(_ samples: some Collection<Float>) -> Float {
        samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)
    }
}
