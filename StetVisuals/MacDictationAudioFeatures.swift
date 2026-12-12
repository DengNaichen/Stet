import Foundation
import simd

public struct MacDictationAudioVisualSummary: Equatable, Sendable {
    public let level: Float
    public let groupedBands: SIMD4<Float>
}

public struct MacDictationCapsuleVisualSignals: Equatable, Sendable {
    /// Unwindowed mono RMS for microphone input. Manual previews supply a normalized level instead.
    public let inputRMS: Float?
    public let estimatedSummary: MacDictationAudioVisualSummary
    public var body: Double { Double(estimatedSummary.level) }

    public static let zero = Self(inputRMS: nil, level: 0)

    private init(inputRMS: Float?, level: Float, groups: SIMD4<Float> = .zero) {
        self.inputRMS = inputRMS
        estimatedSummary = MacDictationAudioVisualSummary(level: level, groupedBands: groups)
    }

    public init(inputRMS: Float) {
        let rms = inputRMS.isFinite ? max(0, inputRMS) : 0
        // Preserve the legacy shader's perceptual response between -60 and -20 dBFS.
        let level = rms > 0 ? min(1, max(0, (20 * log10(rms) + 60) / 40)) : 0
        let softKnee = level * level * (3 - 2 * level)
        self.init(inputRMS: rms, level: pow(softKnee, 0.65))
    }

    public init(body: Double, presence: Double, pulse: Double, articulation: Double) {
        let values = SIMD4<Float>(Float(body), Float(presence), Float(pulse), Float(articulation))
        let groups = simd_clamp(values, .zero, SIMD4(repeating: 1))
        self.init(inputRMS: nil, level: groups.max(), groups: groups)
    }

    public func scaled(by gain: Float) -> Self {
        let gain = max(0, gain)
        return Self(
            inputRMS: inputRMS.map { $0 * gain },
            level: min(1, estimatedSummary.level * gain),
            groups: simd_min(estimatedSummary.groupedBands * gain, SIMD4(repeating: 1))
        )
    }

    // Only scalar shader previews use synthetic bands. Capture never builds an array.
    public var bands: [MacDictationAudioBandFeature] {
        (0..<12).map { index in
            let group = index / 3
            return MacDictationAudioBandFeature(
                x: Float(index + 1) / 13,
                y: 0.25 + 0.12 * Float(group),
                weight: estimatedSummary.groupedBands[group] / 3
            )
        }
    }
}

public struct MacDictationAudioBandFeature: Equatable, Sendable {
    public let x: Float
    public let y: Float
    public let weight: Float
}
