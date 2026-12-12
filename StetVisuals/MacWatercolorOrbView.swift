#if os(macOS)
    import Metal
    import SwiftUI
    import simd

    public struct MacDictationCapsuleVisualModel: Equatable {
        let state: MacDictationCapsuleVisualState
        let panelSize: CGSize
        let signals: MacDictationCapsuleVisualSignals
        let shaderTheme: MacDictationShaderTheme

        public init(
            state: MacDictationCapsuleVisualState,
            panelSize: CGSize,
            signals: MacDictationCapsuleVisualSignals,
            shaderTheme: MacDictationShaderTheme
        ) {
            self.state = state
            self.panelSize = panelSize
            self.signals = signals
            self.shaderTheme = shaderTheme
        }
    }

    public struct MacDictationCapsuleVisualActions {
        let onDismiss: () -> Void
        let onConfirm: () -> Void

        public init(
            onDismiss: @escaping () -> Void,
            onConfirm: @escaping () -> Void
        ) {
            self.onDismiss = onDismiss
            self.onConfirm = onConfirm
        }
    }

    public enum MacDictationCapsuleVisualShaderWarmup {
        @MainActor
        public static func prewarmIfAvailable() async {
            _ = MTLCreateSystemDefaultDevice()
        }
    }

    /// Fixed color roles shared by listening and Thinking. Theme selection never changes motion.
    struct MacWatercolorOrbPalette: Equatable {
        let groundLow: SIMD3<Float>
        let groundHigh: SIMD3<Float>
        let interlayer: SIMD3<Float>
        let lightPigment: SIMD3<Float>
        let pigment: SIMD3<Float>
        let densePigment: SIMD3<Float>

        init(theme: MacDictationShaderTheme) {
            if theme == .watercolor {
                // Preserve the approved browser's exact palette.
                groundLow = SIMD3(0.80, 0.943, 0.976)
                groundHigh = SIMD3(0.88, 0.977, 0.992)
                interlayer = SIMD3(0.998, 0.999, 0.991)
                lightPigment = SIMD3(0.075, 0.725, 0.985)
                pigment = SIMD3(0.023529, 0.631373, 0.968627)
                densePigment = SIMD3(0.012, 0.455, 0.895)
                return
            }

            // Reuse all three existing swatches: ground, interlayer, and pigment.
            // Dilution creates depth without inventing another palette or rotating colors by state.
            let source = theme.palette.idle
            let ground = SIMD3<Float>(Float(source.a.0), Float(source.a.1), Float(source.a.2))
            let ribbon = SIMD3<Float>(Float(source.b.0), Float(source.b.1), Float(source.b.2))
            let paint = SIMD3<Float>(Float(source.c.0), Float(source.c.1), Float(source.c.2))
            let paper = SIMD3<Float>(0.998, 0.999, 0.991)
            groundLow = simd_mix(ground, paper, SIMD3(repeating: 0.28))
            groundHigh = simd_mix(ground, paper, SIMD3(repeating: 0.60))
            interlayer = simd_mix(ribbon, paper, SIMD3(repeating: 0.20))
            lightPigment = simd_mix(paint, paper, SIMD3(repeating: 0.22))
            pigment = paint
            densePigment = simd_mix(paint, ground, SIMD3(repeating: 0.38))
        }
    }

    private final class WatercolorShaderBundle: NSObject {}

    struct MacWatercolorOrbPaint: View {
        private static let hasMetal = MTLCreateSystemDefaultDevice() != nil
        let frame: MacWatercolorOrbFrame
        let theme: MacDictationShaderTheme

        private var palette: MacWatercolorOrbPalette { MacWatercolorOrbPalette(theme: theme) }

        var body: some View {
            Group {
                if Self.hasMetal {
                    Circle().fill(.white)
                        .colorEffect(
                            ShaderLibrary.bundle(Bundle(for: WatercolorShaderBundle.self)).stetWatercolorOrb(
                                .float2(64, 64),
                                .float(Float(frame.phase)),
                                .float(Float(frame.anchor)),
                                .float(Float(frame.motion)),
                                .float(Float(frame.tone)),
                                .float(Float(MacWatercolorOrbPreset.weave)),
                                .float(Float(MacWatercolorOrbPreset.grain)),
                                .float3(Float(frame.idleWave.x), Float(frame.idleWave.y), Float(frame.idleWave.z)),
                                shaderColor(palette.groundLow), shaderColor(palette.groundHigh),
                                shaderColor(palette.interlayer), shaderColor(palette.lightPigment),
                                shaderColor(palette.pigment), shaderColor(palette.densePigment)
                            )
                        )
                } else {
                    Circle().fill(
                        LinearGradient(
                            colors: [palette.groundHigh, palette.interlayer, palette.lightPigment, palette.pigment]
                                .map { Color(red: Double($0.x), green: Double($0.y), blue: Double($0.z)) },
                            startPoint: .top, endPoint: .bottom
                        )
                    )
                }
            }
            .frame(width: 64, height: 64)
            // Scale the complete paint for voice response and the Thinking transition.
            .scaleEffect(frame.orbScale)
            .allowsHitTesting(false)
        }

        private func shaderColor(_ color: SIMD3<Float>) -> Shader.Argument {
            .float3(color.x, color.y, color.z)
        }
    }

    public typealias MacDictationCapsuleVisualView = MacWatercolorOrbView

    public struct MacWatercolorOrbView: View {
        let model: MacDictationCapsuleVisualModel
        let actions: MacDictationCapsuleVisualActions

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Namespace private var glassNamespace
        @State private var motion = MacWatercolorOrbMotion()
        @State private var presentation = MacWatercolorOrbPresentation()
        @State private var previousDate: Date?

        public init(model: MacDictationCapsuleVisualModel, actions: MacDictationCapsuleVisualActions) {
            self.model = model
            self.actions = actions
        }

        public var body: some View {
            TimelineView(
                .animation(
                    minimumInterval: MacWatercolorOrbPreset.frameInterval,
                    paused: Self.isTimelinePaused(
                        reduceMotion: reduceMotion,
                        isVisible: motion.isVisible,
                        presentation: presentation,
                        at: .now
                    )
                )
            ) { context in
                let progress = presentation.progress(at: context.date)
                ZStack {
                    MacDictationGlassContainer(spacing: MacWatercolorOrbLayout.glassSpacing * motion.frame.scale) {
                        ZStack {
                            glassButton("xmark", label: "Cancel dictation", id: "cancel", side: -1, progress: progress)
                            {
                                actions.onDismiss()
                            }
                            glassButton(
                                "checkmark", label: "Finish dictation", id: "confirm", side: 1, progress: progress
                            ) {
                                actions.onConfirm()
                            }
                            .disabled(model.state == .processing)

                            Color.clear
                                .frame(width: motion.frame.orbDiameter, height: motion.frame.orbDiameter)
                                .stetGlassEffect(in: Circle())
                                .stetGlassID("main", in: glassNamespace)
                                .allowsHitTesting(false)
                        }
                    }
                    MacWatercolorOrbPaint(frame: motion.frame, theme: model.shaderTheme)
                        .accessibilityLabel(Text(statusLabel, bundle: .main))
                        .accessibilityIdentifier("dictation.watercolorOrb")
                }
                .opacity(min(1, progress * 3))
                .frame(width: model.panelSize.width, height: model.panelSize.height)
                .accessibilityHidden(!motion.isVisible)
                .onChange(of: context.date) { _, date in
                    if let previousDate {
                        motion.advance(
                            by: date.timeIntervalSince(previousDate),
                            level: MacWatercolorOrbMotion.voiceLevel(for: model.signals)
                        )
                    }
                    presentation.settleIfFinished(at: date)
                    previousDate = motion.isVisible ? date : nil
                }
            }
            .onAppear { synchronize() }
            .onChange(of: model.state) { _, _ in synchronize() }
            .onChange(of: reduceMotion) { _, _ in synchronize() }
            .onDisappear {
                previousDate = nil
                motion.setState(.hidden)
                presentation.setVisible(false, at: .now, reduceMotion: true)
            }
        }

        static func isTimelinePaused(
            reduceMotion: Bool,
            isVisible: Bool,
            presentation: MacWatercolorOrbPresentation,
            at date: Date
        ) -> Bool {
            reduceMotion || (!isVisible && !presentation.isAnimating(at: date))
        }

        private var statusLabel: LocalizedStringKey {
            switch model.state {
            case .processing: "Thinking"
            case .starting: "Starting microphone"
            default: "Listening"
            }
        }

        private func synchronize() {
            motion.setState(model.state, reduceMotion: reduceMotion)
            presentation.setVisible(motion.isVisible, at: .now, reduceMotion: reduceMotion)
            previousDate = nil
        }

        private func glassButton(
            _ symbol: String, label: LocalizedStringKey, id: String, side: Double, progress: Double,
            action: @escaping () -> Void
        ) -> some View {
            let point = MacWatercolorOrbLayout.buttonPosition(progress: progress, side: side)
            return Button(action: action) {
                Image(systemName: symbol)
                    .font(.system(size: 12 * motion.frame.scale, weight: .semibold))
                    .foregroundStyle(.primary)
                    .opacity(min(1, max(0, (progress - 0.18) / 0.35)))
                    .frame(width: motion.frame.buttonDiameter, height: motion.frame.buttonDiameter)
                    .stetInteractiveGlassEffect(in: Circle())
                    .stetGlassID(id, in: glassNamespace)
                    .padding((MacWatercolorOrbLayout.hitDiameter - motion.frame.buttonDiameter) / 2)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .offset(x: point.x * motion.frame.scale, y: point.y * motion.frame.scale)
            .allowsHitTesting(motion.isVisible && progress > 0.98)
            .accessibilityHidden(!motion.isVisible || progress <= 0.98)
            .accessibilityLabel(Text(label, bundle: .main))
            .accessibilityIdentifier("dictation.\(id)")
            .help(Text(label, bundle: .main))
        }
    }

    /// Uses the same material and silence behavior in appearance settings, without session controls.
    public struct MacDictationCapsulePreviewView: View {
        let theme: MacDictationShaderTheme
        let scale: CGFloat

        public init(theme: MacDictationShaderTheme, scale: CGFloat = 1) {
            self.theme = theme
            self.scale = scale
        }

        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var motion = MacWatercolorOrbMotion()
        @State private var previousDate: Date?

        public var body: some View {
            TimelineView(
                .animation(
                    minimumInterval: MacWatercolorOrbPreset.frameInterval,
                    paused: reduceMotion || !motion.isVisible
                )
            ) {
                context in
                MacWatercolorOrbPaint(frame: motion.frame, theme: theme)
                    .onChange(of: context.date) { _, date in
                        if let previousDate { motion.advance(by: date.timeIntervalSince(previousDate), level: 0) }
                        previousDate = date
                    }
            }
            .onAppear { motion.setState(.listening, reduceMotion: reduceMotion) }
            .onChange(of: reduceMotion) { _, value in
                motion.setState(motion.state, reduceMotion: value)
                previousDate = nil
            }
            .onDisappear {
                previousDate = nil
                motion.setState(.hidden)
            }
            .accessibilityLabel(Text("\(Text(LocalizedStringKey(theme.title), bundle: .main)) preview", bundle: .main))
            .frame(width: 64, height: 64)
            .scaleEffect(scale)
            .frame(width: 64 * scale, height: 64 * scale)
        }
    }
#endif
