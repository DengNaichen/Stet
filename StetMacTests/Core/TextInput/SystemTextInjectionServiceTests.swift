#if os(macOS)
    import AppKit
    import Foundation
    import Testing

    @testable import Stet

    @MainActor
    @Suite("System Text Injection Service", .serialized)
    struct SystemTextInjectionServiceTests {
        @Test func simulatedCopyWaitsForDelayedClipboardAndRestoresOriginal() async {
            let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("original", forType: .string)
            let service = SystemTextInjectionService(
                clipboardService: TestClipboardService(), pasteboard: pasteboard)
            var polls = 0

            let selected = await service.selectedTextBySimulatedCopy(
                simulateCopyCommand: { true },
                sleep: { _ in
                    polls += 1
                    if polls == 3 {
                        pasteboard.clearContents()
                        pasteboard.setString(" selected ", forType: .string)
                    }
                }
            )

            #expect(selected == "selected")
            #expect(polls == 3)
            #expect(pasteboard.string(forType: .string) == "original")
        }

        @Test func simulatedCopyTimeoutLeavesClipboardUntouched() async {
            let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("original", forType: .string)
            let originalChangeCount = pasteboard.changeCount
            let service = SystemTextInjectionService(
                clipboardService: TestClipboardService(), pasteboard: pasteboard)
            var polls = 0

            let selected = await service.selectedTextBySimulatedCopy(
                simulateCopyCommand: { true }, sleep: { _ in polls += 1 }, attempts: 3)

            #expect(selected == nil)
            #expect(polls == 3)
            #expect(pasteboard.changeCount == originalChangeCount)
        }

        @Test func simulatedCopyCancellationRestoresCopyThatAlreadyCompleted() async {
            let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("original", forType: .string)
            let service = SystemTextInjectionService(
                clipboardService: TestClipboardService(), pasteboard: pasteboard)
            let selected = await service.selectedTextBySimulatedCopy(
                simulateCopyCommand: { true },
                sleep: { _ in
                    pasteboard.clearContents()
                    pasteboard.setString("selected", forType: .string)
                    throw CancellationError()
                }
            )
            #expect(selected == nil)
            #expect(pasteboard.string(forType: .string) == "original")
        }

        @Test func simulatedCopyCancellationStopsPolling() async {
            let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
            defer { pasteboard.releaseGlobally() }
            pasteboard.setString("original", forType: .string)
            let service = SystemTextInjectionService(
                clipboardService: TestClipboardService(), pasteboard: pasteboard)
            var polls = 0
            let selected = await service.selectedTextBySimulatedCopy(
                simulateCopyCommand: { true },
                sleep: { _ in
                    polls += 1
                    throw CancellationError()
                }
            )
            #expect(selected == nil)
            #expect(polls == 1)
            #expect(pasteboard.string(forType: .string) == "original")
        }

        private func makeService() -> SystemTextInjectionService {
            let clipboard = TestClipboardService()
            return SystemTextInjectionService(clipboardService: clipboard, pasteboard: clipboard.pasteboard)
        }

        @Test func externalCopyDuringPasteDelayNeverPostsCommand() async throws {
            let clipboard = TestClipboardService()
            let service = SystemTextInjectionService(clipboardService: clipboard, pasteboard: clipboard.pasteboard)
            clipboard.copy("A")
            let gate = TestSuspensionGate()
            var posted = false
            let task = Task {
                await service.performPasteClipboard(
                    into: nil, accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                    activateApplication: { _ in }, snapshotProvider: { nil },
                    simulatePasteCommand: {
                        posted = true
                        return true
                    },
                    sleep: { _ in await gate.wait() })
            }
            try #require(await TestSupport.eventuallyAsync { await gate.hasWaiter })
            clipboard.copy("U")
            await gate.open()
            #expect(await task.value == .eventPostFailed)
            #expect(!posted)
            #expect(clipboard.pasteboard.string(forType: .string) == "U")
        }

        @Test func cancellationDuringPasteDelayNeverPostsCommand() async throws {
            let service = makeService()
            let gate = TestSuspensionGate()
            var posted = false
            let task = Task { @MainActor in
                await service.performPasteClipboard(
                    into: nil,
                    accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                    activateApplication: { _ in },
                    snapshotProvider: { nil },
                    simulatePasteCommand: {
                        posted = true; return true
                    },
                    sleep: { _ in await gate.wait() }
                )
            }
            try #require(await TestSupport.eventuallyAsync { await gate.hasWaiter })
            task.cancel()
            await gate.open()
            #expect(await task.value == .eventPostFailed)
            #expect(!posted)
        }

        @Test func pasteCapturesVerificationSnapshotAfterTargetActivation() async throws {
            let service = makeService()
            let targetApplication = try #require(Self.activationCandidateApplication())
            let beforePaste = Self.makeSnapshot(
                value: "before",
                selectionLocation: 6,
                numberOfCharacters: 6
            )
            let afterPaste = Self.makeSnapshot(
                value: "before hello",
                selectionLocation: 12,
                numberOfCharacters: 12
            )
            var didActivateTarget = false
            var snapshotSequence = [beforePaste, afterPaste]

            let outcome = await service.performPasteClipboard(
                into: targetApplication,
                accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                activateApplication: { _ in
                    didActivateTarget = true
                },
                snapshotProvider: {
                    guard didActivateTarget else { return nil }
                    guard !snapshotSequence.isEmpty else { return afterPaste }
                    return snapshotSequence.removeFirst()
                },
                simulatePasteCommand: { true },
                sleep: { _ in },
                activationDelay: .milliseconds(0),
                prePasteDelay: .milliseconds(0),
                verificationPollInterval: .milliseconds(0),
                verificationAttempts: 1
            )

            #expect(outcome == .verifiedSuccess)
        }

        @Test func pasteVerificationRetriesBeforeFailing() async {
            let service = makeService()
            let beforePaste = Self.makeSnapshot(
                value: "before",
                selectionLocation: 6,
                numberOfCharacters: 6
            )
            let unchanged = beforePaste
            let mutated = Self.makeSnapshot(
                value: "before hello",
                selectionLocation: 12,
                numberOfCharacters: 12
            )
            var snapshots = [unchanged, unchanged, mutated]

            let outcome = await service.verifyPasteOutcome(
                comparedTo: beforePaste,
                snapshotProvider: {
                    guard !snapshots.isEmpty else { return mutated }
                    return snapshots.removeFirst()
                },
                sleep: { _ in },
                pollInterval: .milliseconds(0),
                attempts: 3
            )

            #expect(outcome == .verifiedSuccess)
        }

        @Test func pasteReturnsTextInputUnavailableWhenBaselineWasVerifiableButFollowUpsWereOpaque()
            async
        {
            let service = makeService()
            let beforePaste = Self.makeSnapshot(
                value: "before",
                selectionLocation: 6,
                numberOfCharacters: 6
            )

            let outcome = await service.verifyPasteOutcome(
                comparedTo: beforePaste,
                snapshotProvider: { nil },
                sleep: { _ in },
                pollInterval: .milliseconds(0),
                attempts: 2
            )

            #expect(outcome == .eventPostedVerificationUnavailableInTextInput)
        }

        @Test func pasteWaitsForVerifiableBaselineBeforeDeclaringVerificationUnavailable() async {
            let service = makeService()
            let beforePaste = Self.makeSnapshot(
                value: "before",
                selectionLocation: 6,
                numberOfCharacters: 6
            )
            let afterPaste = Self.makeSnapshot(
                value: "before hello",
                selectionLocation: 12,
                numberOfCharacters: 12
            )
            var didSimulatePaste = false
            var prePasteSnapshots: [SystemTextInjectionService.FocusedElementSnapshot?] = [
                nil,
                nil,
                beforePaste,
            ]
            var postPasteSnapshots: [SystemTextInjectionService.FocusedElementSnapshot?] = [
                afterPaste
            ]

            let outcome = await service.performPasteClipboard(
                into: nil,
                accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                activateApplication: { _ in },
                snapshotProvider: {
                    if didSimulatePaste {
                        guard !postPasteSnapshots.isEmpty else { return afterPaste }
                        return postPasteSnapshots.removeFirst()
                    }

                    guard !prePasteSnapshots.isEmpty else { return beforePaste }
                    return prePasteSnapshots.removeFirst()
                },
                simulatePasteCommand: {
                    didSimulatePaste = true
                    return true
                },
                sleep: { _ in },
                activationDelay: .milliseconds(0),
                prePasteDelay: .milliseconds(0),
                verificationBaselinePollInterval: .milliseconds(0),
                verificationBaselineAttempts: 3,
                verificationPollInterval: .milliseconds(0),
                verificationAttempts: 1
            )

            #expect(outcome == .verifiedSuccess)
        }

        @Test func pasteTreatsEditableButUnverifiableBaselineAsTextInputContext() async {
            let service = makeService()
            let likelyTextInput = Self.makeSnapshot(
                value: nil,
                selectionLocation: nil,
                numberOfCharacters: nil,
                role: "AXWebArea",
                isEditable: true
            )

            let outcome = await service.performPasteClipboard(
                into: nil,
                accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                activateApplication: { _ in },
                snapshotProvider: { likelyTextInput },
                simulatePasteCommand: { true },
                sleep: { _ in },
                activationDelay: .milliseconds(0),
                prePasteDelay: .milliseconds(0),
                verificationBaselinePollInterval: .milliseconds(0),
                verificationBaselineAttempts: 1,
                verificationPollInterval: .milliseconds(0),
                verificationAttempts: 1
            )

            #expect(outcome == .eventPostedVerificationUnavailableInTextInput)
        }

        @Test func pasteKeepsGenericUnavailableWhenBaselineHasNoTextInputSignal() async {
            let service = makeService()
            let unknownFocusedElement = Self.makeSnapshot(
                value: nil,
                selectionLocation: nil,
                numberOfCharacters: nil,
                role: "AXGroup",
                isEditable: false
            )

            let outcome = await service.performPasteClipboard(
                into: nil,
                accessState: .init(hasAccessibilityAccess: true, hasPostEventAccess: true),
                activateApplication: { _ in },
                snapshotProvider: { unknownFocusedElement },
                simulatePasteCommand: { true },
                sleep: { _ in },
                activationDelay: .milliseconds(0),
                prePasteDelay: .milliseconds(0),
                verificationBaselinePollInterval: .milliseconds(0),
                verificationBaselineAttempts: 1,
                verificationPollInterval: .milliseconds(0),
                verificationAttempts: 1
            )

            #expect(outcome == .eventPostedVerificationUnavailable)
        }

        private static func makeSnapshot(
            value: String?,
            selectionLocation: Int?,
            numberOfCharacters: Int?,
            role: String? = nil,
            isEditable: Bool? = nil
        ) -> SystemTextInjectionService.FocusedElementSnapshot {
            .init(
                value: value,
                selectedText: nil,
                selectionRange: selectionLocation.map { .init(location: $0, length: 0) },
                numberOfCharacters: numberOfCharacters,
                role: role,
                isEditable: isEditable
            )
        }

        private static func activationCandidateApplication() -> NSRunningApplication? {
            NSWorkspace.shared.runningApplications.first {
                !$0.isTerminated && $0.bundleIdentifier != Bundle.main.bundleIdentifier
            }
        }
    }
#endif
