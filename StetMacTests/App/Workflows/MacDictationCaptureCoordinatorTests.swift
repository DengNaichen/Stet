#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @testable import Stet

    @MainActor
    @Suite("Mac Dictation Capture Coordinator", .serialized)
    struct MacDictationCaptureCoordinatorTests {
        @Test func remoteCompatibilityChangesApplyToExistingCoordinator() async throws {
            func configuration(_ revision: Int, _ identifiers: [String]) throws -> Data {
                try JSONEncoder().encode(
                    AppCompatibilityStore.Configuration(
                        schemaVersion: 1, revision: revision, bundleIDs: identifiers))
            }
            var remote = try configuration(2, ["example.new-editor"])
            let store = AppCompatibilityStore(
                bundledData: try configuration(1, []), fetch: { remote })
            let injection = TestTextInjectionService()
            injection.pasteOutcome = .eventPostedVerificationUnavailable
            let coordinator = MacDictationCaptureCoordinator(
                clipboardService: TestClipboardService(), textInjectionService: injection,
                compatibilityStore: store,
                frontmostBundleIdentifierProvider: { "example.new-editor" })
            let settings = MacDictationCaptureCoordinator.CaptureSettings(
                shouldCopyToClipboard: true, shouldAutoPaste: true, shouldRevealPanelOnCapture: false)

            await store.refresh()
            let accepted = await coordinator.handleCompletedCapture(
                text: "hello", targetApplication: nil, settings: settings, showPanel: {})
            #expect(accepted == .completed)

            injection.pasteOutcome = .eventPostFailed
            let failedPost = await coordinator.handleCompletedCapture(
                text: "hello", targetApplication: nil, settings: settings, showPanel: {})
            #expect(failedPost == .failed(.pasteVerificationFailed))

            remote = try configuration(3, [])
            await store.refresh()
            injection.pasteOutcome = .eventPostedVerificationUnavailable
            let revoked = await coordinator.handleCompletedCapture(
                text: "hello", targetApplication: nil, settings: settings, showPanel: {})
            #expect(revoked == .failed(.pasteVerificationUnavailable))
        }

        private func makeCoordinator(
            clipboard: TestClipboardService,
            textInjection: TestTextInjectionService,
            frontmostBundleIdentifier: String? = nil
        ) -> MacDictationCaptureCoordinator {
            MacDictationCaptureCoordinator(
                clipboardService: clipboard,
                textInjectionService: textInjection,
                frontmostBundleIdentifierProvider: { frontmostBundleIdentifier }
            )
        }

        @MainActor
        private final class Capture {
            let clipboard = TestClipboardService()
            let injection = TestTextInjectionService()
            var reveals = 0

            func complete(
                _ text: String = "hello", bundleID: String? = nil,
                copy: Bool = false, paste: Bool = true, reveal: Bool = false
            ) async -> MacDictationCaptureCoordinator.CompletionOutcome {
                let coordinator = MacDictationCaptureCoordinator(
                    clipboardService: clipboard, textInjectionService: injection,
                    frontmostBundleIdentifierProvider: { bundleID })
                return await coordinator.handleCompletedCapture(
                    text: text, targetApplication: nil,
                    settings: .init(
                        shouldCopyToClipboard: copy, shouldAutoPaste: paste, shouldRevealPanelOnCapture: reveal),
                    showPanel: { self.reveals += 1 })
            }
        }

        @Test(arguments: [(true, false, false), (false, true, false), (true, true, true)])
        func successfulDelivery(copy: Bool, paste: Bool, reveal: Bool) async {
            let capture = Capture()
            capture.injection.pasteResult = true
            let outcome = await capture.complete(copy: copy, paste: paste, reveal: reveal)

            #expect(outcome == .completed)
            #expect(capture.clipboard.copiedTexts == ["hello"])
            #expect(capture.clipboard.transientFlags == [!copy])
            #expect(capture.injection.pasteTargets.count == (paste ? 1 : 0))
            #expect(capture.reveals == 0)
        }

        @Test(arguments: [true, false])
        func unavailablePasteRequestsAccessAndRevealsPanel(copy: Bool) async {
            let capture = Capture()
            capture.injection.isAvailable = false
            if !copy {
                capture.injection.accessState = .init(hasAccessibilityAccess: false, hasPostEventAccess: false)
            }
            capture.injection.pasteResult = false
            let outcome = await capture.complete(copy: copy, reveal: true)

            #expect(outcome == .failed(.autoPastePermissionMissing))
            #expect(capture.clipboard.copiedTexts == (copy ? ["hello"] : ["hello", "hello"]))
            #expect(capture.clipboard.transientFlags == (copy ? [false] : [true, false]))
            #expect(capture.injection.didRequestAccessIfNeeded)
            #expect(capture.reveals == 1)
        }

        @Test(arguments: [true, false])
        func disabledDeliveryLeavesPendingCopy(reveal: Bool) async {
            let capture = Capture()
            let outcome = await capture.complete(paste: false, reveal: reveal)
            #expect(outcome == .clipboardPending)
            #expect(capture.clipboard.copiedTexts.isEmpty)
            #expect(capture.injection.pasteTargets.isEmpty)
            #expect(capture.reveals == (reveal ? 1 : 0))
        }

        @Test func copyToClipboardCopiesText() {
            let clipboard = TestClipboardService()
            let textInjection = TestTextInjectionService()
            let coordinator = makeCoordinator(clipboard: clipboard, textInjection: textInjection)

            coordinator.copyToClipboard("snippet")

            #expect(clipboard.copiedTexts == ["snippet"])
            #expect(clipboard.transientFlags == [false])
        }

        @Test(arguments: [nil, "com.apple.TextEdit"] as [String?])
        func genericVerificationUnavailableRecoversClipboard(bundleID: String?) async {
            let capture = Capture()
            capture.injection.pasteOutcome = .eventPostedVerificationUnavailable
            let outcome = await capture.complete(bundleID: bundleID)
            #expect(outcome == .failed(.pasteVerificationUnavailable))
            #expect(capture.clipboard.copiedTexts == ["hello", "hello"])
            #expect(capture.clipboard.transientFlags == [true, false])
            #expect(capture.injection.pasteTargets.count == 1)
            #expect(!capture.injection.didRequestAccessIfNeeded)
            #expect(capture.reveals == 0)
        }

        private static let optimisticApps = [
            "com.microsoft.VSCode",
            "com.todesktop.230313mzl4w4u92",
            "co.anysphere.cursor.nightly",
            "com.tencent.xinWeChat",
            "com.mitchellh.ghostty",
            "com.electron.lark",
            "com.bytedance.macos.feishu",
            "com.larksuite.larkApp",
            "com.anthropic.claudefordesktop",
            "cn.trae.app",
            "now.typeless.desktop",
            "app.motrix.native",
            "com.1password.1password",
            "com.alibaba.DingTalkMac",
            "com.tencent.WeWorkMac",
            "com.tencent.qq",
            "com.tencent.meeting",
            "com.bot.pc.doubao",
            "com.alibaba.tongyi",
            "com.moonshot.kimichat",
            "com.yuque.app",
            "com.tencent.mac.tdappdesktop",
            "com.shimo.desktop.main",
            "com.kingsoft.wpsoffice.mac",
            "com.kingsoft.wpsoffice.mac.global",
        ]

        @Test(
            arguments: optimisticApps + [
                "com.hnc.SomeElectronApp",
                "com.hnc.Discord",
                "com.google.Chrome",
                "com.anthropic.Claude",
                "com.linear",
                "com.tinyspeck.slackmacgap",
                "md.obsidian",
                "com.openai.codex",
                "notion.id",
                "com.google.antigravity",
                "dev.zed.app",
                "dev.zed.Zed",
            ])
        func likelyTextInputSkipsRecovery(bundleID: String) async {
            await expectTransientPaste(bundleID, .eventPostedVerificationUnavailableInTextInput)
        }

        @Test(
            arguments: optimisticApps, [TextInjectionOutcome.eventPostedVerificationUnavailable, .verificationFailed])
        func optimisticAppsSkipRecovery(bundleID: String, outcome: TextInjectionOutcome) async {
            await expectTransientPaste(bundleID, outcome)
        }

        private func expectTransientPaste(_ bundleID: String, _ pasteOutcome: TextInjectionOutcome) async {
            let capture = Capture()
            capture.injection.pasteOutcome = pasteOutcome
            let outcome = await capture.complete(bundleID: bundleID, reveal: true)
            #expect(outcome == .completed)
            #expect(capture.clipboard.copiedTexts == ["hello"])
            #expect(capture.clipboard.transientFlags == [true])
            #expect(capture.injection.pasteTargets.count == 1)
            #expect(!capture.injection.didRequestAccessIfNeeded)
            #expect(capture.reveals == 0)
        }

        @Test func verificationUnavailableRequestsMissingAccessibilityAccess() async {
            let capture = Capture()
            capture.injection.accessState = .init(hasAccessibilityAccess: false, hasPostEventAccess: true)
            capture.injection.pasteOutcome = .eventPostedVerificationUnavailable
            let outcome = await capture.complete()
            #expect(outcome == .failed(.pasteVerificationUnavailable))
            #expect(capture.injection.didRequestAccessIfNeeded)
        }

        @Test func completedCaptureSkipsEmptyText() async {
            let capture = Capture()
            let outcome = await capture.complete(" \n\t ", copy: true, reveal: true)
            #expect(outcome == .completed)
            #expect(capture.clipboard.copiedTexts.isEmpty)
            #expect(capture.injection.pasteTargets.isEmpty)
        }

        @Test(arguments: [false, true])
        func cancelledPasteRestoresOnlyItsOwnClipboardOverride(userCopied: Bool) async throws {
            let pasteboard = NSPasteboard(name: .init("StetTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("original", forType: .string)
            let injection = TestTextInjectionService()
            let gate = TestSuspensionGate()
            injection.pasteGate = gate
            let coordinator = MacDictationCaptureCoordinator(
                clipboardService: SystemClipboardService(pasteboard: pasteboard),
                textInjectionService: injection,
                pasteboard: pasteboard
            )
            let task = Task { @MainActor in
                await coordinator.handleCompletedCapture(
                    text: "cancelled", targetApplication: nil,
                    settings: .init(
                        shouldCopyToClipboard: false, shouldAutoPaste: true, shouldRevealPanelOnCapture: false
                    ), showPanel: {}
                )
            }
            try #require(await TestSupport.eventuallyAsync { await gate.hasWaiter })
            #expect(pasteboard.string(forType: .string) == "cancelled")
            if userCopied {
                pasteboard.clearContents()
                pasteboard.setString("user copy", forType: .string)
            }
            task.cancel()
            await gate.open()
            #expect(await task.value == .cancelled)
            #expect(pasteboard.string(forType: .string) == (userCopied ? "user copy" : "original"))
        }

        @Test func cancellationDuringInjectionDoesNotFallbackToClipboard() async throws {
            let clipboard = TestClipboardService()
            let injection = TestTextInjectionService()
            let gate = TestSuspensionGate()
            injection.pasteGate = gate
            injection.pasteOutcome = .eventPostFailed
            let coordinator = makeCoordinator(clipboard: clipboard, textInjection: injection)
            let task = Task { @MainActor in
                await coordinator.handleCompletedCapture(
                    text: "cancelled",
                    targetApplication: nil,
                    settings: .init(
                        shouldCopyToClipboard: false, shouldAutoPaste: true, shouldRevealPanelOnCapture: false
                    ),
                    showPanel: { Issue.record("Cancelled output revealed the panel") }
                )
            }
            try #require(await TestSupport.eventuallyAsync { await gate.hasWaiter })
            task.cancel()
            await gate.open()
            #expect(await task.value == .cancelled)
            // Only the initial temporary copy is allowed; no recovery copy after cancellation.
            #expect(clipboard.copiedTexts == ["cancelled"])
        }

        @Test func cancelledTaskDoesNotAutoPaste() async {
            let clipboard = TestClipboardService()
            let textInjection = TestTextInjectionService()
            let coordinator = makeCoordinator(clipboard: clipboard, textInjection: textInjection)

            let task = Task { @MainActor in
                withUnsafeCurrentTask { $0?.cancel() }
                return await coordinator.handleCompletedCapture(
                    text: "hello",
                    targetApplication: nil,
                    settings: .init(
                        shouldCopyToClipboard: false,
                        shouldAutoPaste: true,
                        shouldRevealPanelOnCapture: false
                    ),
                    showPanel: {}
                )
            }

            let outcome = await task.value
            #expect(outcome == .cancelled)
            #expect(clipboard.copiedTexts.isEmpty)
            #expect(textInjection.pasteTargets.isEmpty)
        }
    }
#endif
