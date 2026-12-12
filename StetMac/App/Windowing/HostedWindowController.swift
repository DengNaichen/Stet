#if os(macOS)
    import AppKit
    import SwiftUI

    @MainActor
    final class HostedWindowController: MacPermissionGatePresenting {
        enum Content { case onboarding, permissions }

        private let content: Content
        private var controller: NSWindowController?

        init(_ content: Content) { self.content = content }

        func show(appModel: any MacPermissionsCoordinating) {
            let window: NSWindow
            if let existing = controller?.window {
                if content == .onboarding {
                    guard !existing.isVisible else { return }
                    if existing.isMiniaturized { existing.deminiaturize(nil) }
                }
                window = existing
            } else {
                switch content {
                case .onboarding:
                    window = NSWindow(
                        contentViewController: NSHostingController(rootView: OnboardingView(appModel: appModel)))
                    window.title = ""
                    window.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
                    window.titleVisibility = .hidden
                    window.titlebarAppearsTransparent = true
                    window.isOpaque = true
                    window.backgroundColor = .windowBackgroundColor
                    window.setContentSize(
                        NSSize(width: OnboardingMetrics.windowWidth, height: OnboardingMetrics.windowHeight))
                case .permissions:
                    let view = RuntimePermissionFailureView(viewModel: .init(coordinator: appModel)) { [weak self] in
                        self?.hide()
                    }
                    window = NSWindow(contentViewController: NSHostingController(rootView: view))
                    window.title = String(localized: "Permissions Required")
                    window.styleMask = [.titled, .closable]
                    window.level = .floating
                }
                window.isReleasedWhenClosed = false
                window.center()
                controller = NSWindowController(window: window)
                controller?.showWindow(nil)
            }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }

        func hide() {
            controller?.close()
            controller = nil
        }
    }
#endif
