import Foundation
import StetVisuals

nonisolated protocol AudioLevelSource: Sendable {
    func makeAudioLevelStream() async -> AsyncStream<Double>
    func makeAudioFeatureStream() async -> AsyncStream<MacDictationCapsuleVisualSignals>
}

extension AudioLevelSource {
    func makeAudioFeatureStream() async -> AsyncStream<MacDictationCapsuleVisualSignals> {
        AsyncStream { $0.finish() }
    }
}
