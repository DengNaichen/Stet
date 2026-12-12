#if os(macOS)
    import Accelerate
    import AVFoundation

    public struct MacDictationAudioFeatureAnalyzer: Sendable {
        // Keep the recorder's failable initialization contract.
        public init?() {}

        public func analyze(buffer: AVAudioPCMBuffer) -> MacDictationCapsuleVisualSignals {
            let frames = Int(buffer.frameLength)
            let channels = Int(buffer.format.channelCount)
            guard frames > 0, channels > 0, buffer.format.sampleRate > 0,
                let data = buffer.floatChannelData
            else { return .zero }

            let stride = buffer.stride
            var rms: Float = 0
            if channels == 1 {
                vDSP_rmsqv(data[0], stride, &rms, vDSP_Length(frames))
            } else {
                // Downmix before squaring so opposite phases cancel just as they do in mono.
                var sum: Float = 0
                for frame in 0..<frames {
                    var sample: Float = 0
                    for channel in 0..<channels {
                        sample += data[channel][frame * stride]
                    }
                    sample /= Float(channels)
                    sum += sample * sample
                }
                rms = sqrt(sum / Float(frames))
            }
            guard rms.isFinite, rms > 0 else { return .zero }
            return MacDictationCapsuleVisualSignals(inputRMS: rms)
        }
    }
#endif
