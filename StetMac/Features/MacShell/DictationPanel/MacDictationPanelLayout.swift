#if os(macOS)
    import SwiftUI

    struct MacDictationPanelLayout {
        let panelSize: CGSize
        let bottomInset: CGFloat
        let scale: CGFloat

        static let fixed = MacDictationPanelLayout(
            panelSize: CGSize(width: 370, height: 106),
            bottomInset: 12,
            scale: 0.66
        )

        func origin(in visibleFrame: CGRect) -> CGPoint {
            CGPoint(x: visibleFrame.midX - panelSize.width / 2, y: visibleFrame.minY + bottomInset)
        }
    }

    struct MacDictationPanelView: View {
        @StateObject private var viewModel: MacDictationPanelViewModel

        let layout: MacDictationPanelLayout

        init(layout: MacDictationPanelLayout, appModel: any MacDictationPanelCoordinating) {
            self.layout = layout
            _viewModel = StateObject(wrappedValue: MacDictationPanelViewModel(appModel: appModel))
        }

        var body: some View {
            let panelSize = layout.panelSize

            Group {
                if case .clipboardPending(let text) = viewModel.state {
                    MacDictationMessageSurface(
                        kind: .clipboard,
                        text: text,
                        layout: layout,
                        onFinish: viewModel.performPrimaryAction
                    )
                } else if case .error(let failure) = viewModel.state {
                    MacDictationMessageSurface(
                        kind: .error,
                        text: failure.surfaceErrorMessage,
                        layout: layout,
                        onFinish: { viewModel.hidePanel() }
                    )
                } else {
                    MacDictationCapsuleSurface(
                        viewModel: viewModel,
                        panelSize: panelSize
                    )
                }
            }
            .frame(width: panelSize.width, height: panelSize.height)

        }
    }
#endif
