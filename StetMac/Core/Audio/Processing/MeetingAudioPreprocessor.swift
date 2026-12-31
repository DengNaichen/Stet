import Accelerate
import Foundation

nonisolated struct AcousticEchoDetection: Equatable, Sendable {
    let isDetected: Bool
    let lagSamples: Int
    let meanCorrelation: Double
    let peakCorrelation: Double

    static let none = Self(isDetected: false, lagSamples: 0, meanCorrelation: 0, peakCorrelation: 0)
}

nonisolated struct PreparedMeetingAudio: Sendable {
    let diarizationSamples: [Float]
    let transcriptionSamples: [Float]
    let echoDetection: AcousticEchoDetection
    let appliedTranscriptionGainDB: Double
}

nonisolated struct MeetingAudioPreprocessor: Sendable {
    nonisolated struct Configuration: Sendable {
        var sampleRate = 16_000
        var transcriptionTargetDBFS = -22.0
        var maximumTranscriptionGainDB = 12.0
    }

    var configuration = Configuration()

    private var frameLength: Int { max(1, configuration.sampleRate / 50) }
    private var hopLength: Int { max(1, configuration.sampleRate / 100) }

    func prepare(microphone: [Float], system: [Float]) -> PreparedMeetingAudio {
        let systemActivity = speechActivity(in: frameLevels(system))
        let echo =
            systemActivity.activeRatio >= 0.005
            ? detectAcousticEcho(microphone: microphone, system: system)
            : .none
        let cleanMicrophone =
            echo.isDetected
            ? suppressAcousticEcho(microphone: microphone, system: system, lagSamples: echo.lagSamples)
            : microphone

        let sharedCount = min(cleanMicrophone.count, system.count)
        var mixed = [Float](repeating: 0, count: max(cleanMicrophone.count, system.count))
        for index in 0..<sharedCount {
            mixed[index] = (cleanMicrophone[index] + system[index]) * 0.5
        }
        let longerTrack = cleanMicrophone.count > system.count ? cleanMicrophone : system
        for index in sharedCount..<mixed.count {
            mixed[index] = longerTrack[index] * 0.5
        }
        return prepare(mixedSamples: mixed, echo: echo)
    }

    func prepare(mixedSamples: [Float]) -> PreparedMeetingAudio {
        prepare(mixedSamples: mixedSamples, echo: .none)
    }

    private func prepare(mixedSamples: [Float], echo: AcousticEchoDetection) -> PreparedMeetingAudio {
        // Keep Sortformer's overlap decisions independent of the gain applied for ASR.
        let transcription = applyPositiveSpeechAwareGain(
            mixedSamples,
            targetDBFS: configuration.transcriptionTargetDBFS,
            maxGainDB: configuration.maximumTranscriptionGainDB
        )
        return PreparedMeetingAudio(
            diarizationSamples: mixedSamples,
            transcriptionSamples: transcription.samples,
            echoDetection: echo,
            appliedTranscriptionGainDB: transcription.appliedGainDB
        )
    }

    func detectAcousticEcho(microphone: [Float], system: [Float]) -> AcousticEchoDetection {
        let downsampleFactor = 8
        let downsampledRate = configuration.sampleRate / downsampleFactor
        let windowLength = downsampledRate * 2
        let minimumLag = downsampledRate / 100
        let maximumLag = downsampledRate * 150 / 1_000
        let sharedCount = min(microphone.count, system.count)
        let count = sharedCount / downsampleFactor
        guard minimumLag > 0, count > windowLength * 2 + maximumLag else { return .none }

        let systemDS = downsample(system, count: count, factor: downsampleFactor)
        let candidates = stride(from: 0, to: count - windowLength - maximumLag, by: windowLength)
            .compactMap { start -> (start: Int, power: Float)? in
                let power = Self.meanSquare(systemDS, start: start, count: windowLength)
                return Self.dbFS(power) > -30 ? (start, power) : nil
            }
            .sorted { $0.power > $1.power }
            .prefix(12)
        guard candidates.count >= 2 else { return .none }

        let microphoneDS = downsample(microphone, count: count, factor: downsampleFactor)
        let correlations = candidates.map { candidate in
            Self.bestCorrelation(
                systemDS, microphoneDS, start: candidate.start, count: windowLength, lags: minimumLag...maximumLag
            )
        }
        let mean = correlations.reduce(0) { $0 + $1.value } / Double(correlations.count)
        let peak = correlations.map(\.value).max() ?? 0
        let strongLags = correlations.filter { $0.value >= 0.18 }.map(\.lag)
        guard strongLags.count >= max(2, correlations.count / 2) || mean >= 0.15 else {
            return AcousticEchoDetection(isDetected: false, lagSamples: 0, meanCorrelation: mean, peakCorrelation: peak)
        }

        let lags = (strongLags.isEmpty ? correlations.map(\.lag) : strongLags).sorted()
        let medianLag = lags[lags.count / 2]
        let lagTolerance = downsampledRate * 15 / 1_000
        let consistentCount = lags.count { abs($0 - medianLag) <= lagTolerance }
        return AcousticEchoDetection(
            isDetected: consistentCount * 2 >= lags.count && peak >= 0.22,
            lagSamples: medianLag * downsampleFactor,
            meanCorrelation: mean,
            peakCorrelation: peak
        )
    }

    private func downsample(_ samples: [Float], count: Int, factor: Int) -> [Float] {
        let scale = 1 / Float(factor)
        return (0..<count).map { index in
            let start = index * factor
            return samples[start..<(start + factor)].reduce(0, +) * scale
        }
    }

    private static func bestCorrelation(
        _ system: [Float], _ microphone: [Float], start: Int, count: Int, lags: ClosedRange<Int>
    ) -> (value: Double, lag: Int) {
        system.withUnsafeBufferPointer { systemBuffer in
            microphone.withUnsafeBufferPointer { microphoneBuffer in
                var best = (value: 0.0, lag: lags.lowerBound)
                guard let systemBase = systemBuffer.baseAddress, let microphoneBase = microphoneBuffer.baseAddress
                else {
                    return best
                }
                let reference = systemBase + start
                let length = vDSP_Length(count)
                var systemPower: Float = 0
                vDSP_dotpr(reference, 1, reference, 1, &systemPower, length)
                for lag in lags {
                    let delayed = microphoneBase + start + lag
                    var dot: Float = 0
                    var microphonePower: Float = 0
                    vDSP_dotpr(reference, 1, delayed, 1, &dot, length)
                    vDSP_dotpr(delayed, 1, delayed, 1, &microphonePower, length)
                    let denominator = sqrt(Double(systemPower) * Double(microphonePower))
                    guard denominator > 1e-9 else { continue }
                    let correlation = abs(Double(dot)) / denominator
                    if correlation > best.value {
                        best = (correlation, lag)
                    }
                }
                return best
            }
        }
    }

    func suppressAcousticEcho(microphone: [Float], system: [Float], lagSamples: Int) -> [Float] {
        let count = min(microphone.count, system.count)
        let filterLength = 512
        let preLead = 128
        let baseShift = max(preLead, lagSamples) - preLead
        guard count > baseShift else { return microphone }

        var reference = [Float](repeating: 0, count: count + filterLength)
        for index in baseShift..<count {
            reference[index + filterLength] = system[index - baseShift]
        }

        let frameLength = self.frameLength
        let hopLength = self.hopLength
        var output = microphone
        var echoFrame = [Float](repeating: 0, count: frameLength)
        var bufferedEchoCount = 0
        var echoPowers: [Float] = []
        echoPowers.reserveCapacity((count - 1) / hopLength + 1)
        var weights = [Float](repeating: 0, count: filterLength)
        let epsilon: Float = 1e-4
        var referencePower = epsilon

        reference.withUnsafeBufferPointer { refBuffer in
            weights.withUnsafeMutableBufferPointer { weightBuffer in
                guard let ref = refBuffer.baseAddress, let weights = weightBuffer.baseAddress else { return }
                let tapCount = vDSP_Length(filterLength)
                for start in stride(from: 0, to: count, by: frameLength) {
                    let length = min(frameLength, count - start)
                    let microphoneRMS = sqrt(Self.meanSquare(microphone, start: start, count: length))
                    let referenceRMS = sqrt(Self.meanSquare(reference, start: start + filterLength, count: length))
                    let adaptation: Float = microphoneRMS > 2.2 * referenceRMS ? 0.02 : 0.25
                    for index in start..<(start + length) {
                        let newest = ref[index + filterLength]
                        let oldest = ref[index]
                        referencePower = max(epsilon, referencePower + newest * newest - oldest * oldest)
                        let taps = ref + index + 1
                        var estimate: Float = 0
                        vDSP_dotpr(weights, 1, taps, 1, &estimate, tapCount)
                        let residual = microphone[index] - estimate
                        output[index] = residual
                        echoFrame[bufferedEchoCount] = estimate
                        bufferedEchoCount += 1
                        if bufferedEchoCount == frameLength {
                            echoPowers.append(Self.meanSquare(echoFrame, start: 0, count: frameLength))
                            // Keep the shared samples for the next overlapping gate frame.
                            bufferedEchoCount -= hopLength
                            for retained in 0..<bufferedEchoCount {
                                echoFrame[retained] = echoFrame[retained + hopLength]
                            }
                        }
                        if referenceRMS > 0.005 {
                            var step = adaptation * residual / (referencePower + epsilon)
                            vDSP_vsma(taps, 1, &step, weights, 1, weights, 1, tapCount)
                        }
                    }
                }
            }
        }

        for start in stride(from: 0, to: bufferedEchoCount, by: hopLength) {
            echoPowers.append(Self.meanSquare(echoFrame, start: start, count: bufferedEchoCount - start))
        }
        gateResidualEcho(
            &output, echoPowers: echoPowers, reference: reference, referenceOffset: filterLength, sampleCount: count
        )
        return output
    }

    private func gateResidualEcho(
        _ output: inout [Float], echoPowers: [Float], reference: [Float], referenceOffset: Int, sampleCount: Int
    ) {
        var gain: Float = 1
        for (frame, echoPower) in echoPowers.enumerated() {
            let start = frame * hopLength
            let count = min(frameLength, sampleCount - start)
            let residualPower = Self.meanSquare(output, start: start, count: count)
            let referencePower = Self.meanSquare(reference, start: start + referenceOffset, count: count)
            let echoRatio = echoPower / (residualPower + echoPower + 1e-9)
            let target: Float =
                referencePower > 1e-4 && echoRatio > 0.55 && residualPower < referencePower * 0.45
                ? 0.25 : 1
            let smoothing: Float = target < gain ? 0.5 : 0.2
            gain += (target - gain) * smoothing
            for index in start..<min(start + hopLength, sampleCount) {
                output[index] *= gain
            }
        }
    }

    func applyPositiveSpeechAwareGain(
        _ samples: [Float], targetDBFS: Double, maxGainDB: Double
    ) -> (samples: [Float], appliedGainDB: Double) {
        let levels = frameLevels(samples)
        let activity = speechActivity(in: levels)
        guard activity.activeRatio >= 0.005, activity.activeRMSDB > -60 else { return (samples, 0) }
        let gainDB = min(maxGainDB, max(0, targetDBFS - activity.activeRMSDB))
        guard gainDB >= 0.5 else { return (samples, 0) }

        let lowMarginDB = 4.0
        let fullMarginDB = 8.0
        let attackStep = 1.0 / 3
        let releaseStep = 1.0 / 20
        var output = samples
        var smoothedDB = 0.0
        for (frame, level) in levels.enumerated() {
            let margin = level - activity.noiseFloorDB
            let confidence = min(1, max(0, (margin - lowMarginDB) / (fullMarginDB - lowMarginDB)))
            let target = gainDB * confidence
            let step = target > smoothedDB ? attackStep : releaseStep
            smoothedDB += (target - smoothedDB) * step
            let linearGain = Float(pow(10, smoothedDB / 20))
            let start = frame * hopLength
            for index in start..<min(start + hopLength, samples.count) {
                output[index] = Self.softLimit(samples[index] * linearGain)
            }
        }
        return (output, gainDB)
    }

    private func frameLevels(_ samples: [Float]) -> [Double] {
        stride(from: 0, to: samples.count, by: hopLength).map { start in
            Self.dbFS(Self.meanSquare(samples, start: start, count: min(frameLength, samples.count - start)))
        }
    }

    private func speechActivity(
        in levels: [Double]
    ) -> (activeRatio: Double, activeRMSDB: Double, noiseFloorDB: Double) {
        let nonSilent = levels.filter { $0 > -90 }.sorted()
        guard !nonSilent.isEmpty else { return (0, -160, -160) }
        let percentileIndex = Int(Double(nonSilent.count) * 0.15)
        let noiseFloor = min(-30, max(-65, nonSilent[percentileIndex]))
        let threshold = max(-45, noiseFloor + 6)
        let active = levels.filter { $0 >= threshold }
        guard !active.isEmpty else { return (0, -160, noiseFloor) }
        let power = active.reduce(0) { $0 + pow(10, $1 / 10) } / Double(active.count)
        return (Double(active.count) / Double(levels.count), 10 * log10(power), noiseFloor)
    }

    private static func meanSquare(_ samples: [Float], start: Int, count: Int) -> Float {
        samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            var power: Float = 0
            vDSP_measqv(base + start, 1, &power, vDSP_Length(count))
            return power
        }
    }

    private static func dbFS(_ meanSquare: Float) -> Double {
        meanSquare > 1e-16 ? 10 * log10(Double(meanSquare)) : -160
    }

    private static func softLimit(_ sample: Float) -> Float {
        let knee: Float = 0.85
        let span: Float = 0.98 - knee
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let limited = knee + span * tanh((magnitude - knee) / span)
        return sample >= 0 ? limited : -limited
    }
}
