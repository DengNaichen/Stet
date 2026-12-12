import SwiftUI

/// A quiet, continuous input meter that stays empty when the microphone is silent.
struct MicrophoneAudioLevelMeter: View {
    let level: Double

    private var normalizedLevel: Double { level.isFinite ? min(1, max(0, level)) : 0 }

    var body: some View {
        GeometryReader { geometry in
            Capsule()
                .fill(MacUI.LinearSurfaces.selection)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(MacUI.LinearSurfaces.ink.opacity(MacUI.LinearMetrics.audioMeterFillOpacity))
                        .frame(width: geometry.size.width * normalizedLevel)
                }
        }
        .frame(height: MacUI.LinearMetrics.audioMeterHeight)
        .animation(MacUI.Motion.audioMeter, value: normalizedLevel)
        .accessibilityLabel("Microphone input level")
        .accessibilityValue("\(Int(normalizedLevel * 100)) percent")
    }
}
