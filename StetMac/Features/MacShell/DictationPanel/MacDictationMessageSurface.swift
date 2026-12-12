#if os(macOS)
    import SwiftUI
    import StetVisuals

    struct MacDictationMessageSurface: View {
        enum Kind { case clipboard, error }

        let kind: Kind
        let text: String
        let layout: MacDictationPanelLayout
        let onFinish: () -> Void

        private var tint: Color { kind == .error ? .red : .white }
        @State private var contentVisible = false

        private var surfaceShape: RoundedRectangle {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
        }

        var body: some View {
            VStack(spacing: 8) {
                Text(verbatim: text)
                    .font(.system(size: 15, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .padding(.horizontal, 24)

                Button(action: onFinish) {
                    HStack(spacing: 6) {
                        Image(systemName: kind == .error ? "exclamationmark.triangle.fill" : "scissors")
                            .font(.system(size: 11, weight: .bold))
                        Text(kind == .error ? LocalizedStringKey("Dismiss") : "OK")
                            .font(.system(size: 11, weight: .heavy, design: .rounded))
                    }
                    .foregroundStyle(kind == .error ? Color.red : .primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background {
                        Capsule()
                            .fill(tint.opacity(0.12))
                            .overlay {
                                Capsule().stroke(tint.opacity(kind == .error ? 0.2 : 0.1), lineWidth: 0.5)
                            }
                    }
                }
                .buttonStyle(.plain)
            }
            .frame(width: layout.panelSize.width, height: layout.panelSize.height, alignment: .center)
            .stetGlassEffect(in: surfaceShape)
            .opacity(contentVisible ? 1 : 0)
            .offset(y: contentVisible ? 0 : 8)
            .scaleEffect(contentVisible ? 1 : 0.985)
            .onAppear {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.9).delay(0.09)) {
                    contentVisible = true
                }
            }
        }
    }
#endif
