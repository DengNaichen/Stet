#if os(macOS)
    import AppKit
    import SwiftUI

    @MainActor
    final class MacPanelController: NSObject, NSWindowDelegate {
        var onHide: (() -> Void)?

        enum PresentationMode {
            case manual
            case transient
        }

        private final class CapsulePanel: NSPanel {
            override var canBecomeKey: Bool { true }
            override var canBecomeMain: Bool { false }
        }

        private var panel: NSPanel?
        private weak var observedAppModel: (any MacDictationPanelCoordinating)?

        var hasHostedContent: Bool {
            panel?.contentViewController != nil
        }

        func show(appModel: any MacDictationPanelCoordinating, mode: PresentationMode) {
            let screen = targetScreen()
            let layout = MacDictationPanelLayout.fixed
            let origin = screen.map { layout.origin(in: $0.visibleFrame) }
            let isNewAppModel = observedAppModel !== appModel

            observedAppModel = appModel

            if panel == nil {
                panel = makePanel(panelSize: layout.panelSize)
            }

            guard let panel else { return }

            if panel.contentViewController == nil || !panel.isVisible || isNewAppModel {
                // Keep the hosted SwiftUI tree alive while the panel is visible so
                // state-only updates do not restart the entrance animation.
                panel.contentViewController = NSHostingController(
                    rootView: MacDictationPanelView(layout: layout, appModel: appModel)
                )
            }

            if panel.frame.size != layout.panelSize {
                panel.setContentSize(layout.panelSize)
            }
            if let origin {
                if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
            } else {
                panel.center()
            }
            panel.orderFrontRegardless()

            if mode == .manual {
                panel.makeKey()
            }
        }

        func hide() {
            panel?.orderOut(nil)
            panel?.contentViewController = nil
            onHide?()
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            hide()
            return false
        }

        private func makePanel(panelSize: CGSize) -> NSPanel {
            let panel = CapsulePanel(
                contentRect: NSRect(origin: .zero, size: panelSize),
                styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )

            panel.delegate = self
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isMovableByWindowBackground = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.level = .statusBar
            panel.animationBehavior = .none
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
            panel.isReleasedWhenClosed = false
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.standardWindowButton(.closeButton)?.isHidden = true
            panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            panel.standardWindowButton(.zoomButton)?.isHidden = true

            return panel
        }

        private func targetScreen() -> NSScreen? {
            let mouseLocation = NSEvent.mouseLocation

            if let hoveredScreen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
                return hoveredScreen
            }

            return NSScreen.main ?? NSScreen.screens.first
        }
    }
#endif
