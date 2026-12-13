#if os(macOS)
    import AppKit
    import Foundation
    import os

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
        category: "perfTrace"
    )
    private let dictationLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
        category: "dictation"
    )

    @MainActor
    final class PasteboardRestoreCoordinator {
        private let restoreDelay: Duration
        private let sleep: @Sendable (Duration) async throws -> Void
        private struct Override {
            let original: PasteboardSnapshot
            let temporary: PasteboardSnapshot
            let changeCount: Int

            func matches(_ pasteboard: NSPasteboard) -> Bool {
                changeCount == pasteboard.changeCount && temporary.matches(pasteboard)
                    && changeCount == pasteboard.changeCount
            }
        }

        private var pending: Override?
        private(set) var pendingRestoreTask: Task<Void, Never>?
        var temporaryChangeCount: Int? { pending?.changeCount }

        init(
            restoreDelay: Duration = .milliseconds(800),
            sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
        ) {
            self.restoreDelay = restoreDelay
            self.sleep = sleep
        }

        deinit {
            pendingRestoreTask?.cancel()
        }

        /// Only uninterrupted temporary writes may share the first original.
        func copy(
            _ text: String, transient: Bool, using clipboard: any ClipboardService, on pasteboard: NSPasteboard
        ) -> Bool {
            let previous = pending
            discardPendingRestore()
            guard transient else { return clipboard.copy(text, transient: false) }

            let original: PasteboardSnapshot
            if let previous, previous.matches(pasteboard) {
                original = previous.original
            } else {
                original = PasteboardSnapshot.capture(from: pasteboard)
            }
            // Publish the pair only on success. A failed write must leave no reusable original.
            guard clipboard.copy(text, transient: true) else { return false }

            let changeCount = pasteboard.changeCount
            guard pasteboard.string(forType: .string) == text else { return false }
            let temporary = PasteboardSnapshot.capture(from: pasteboard)
            guard pasteboard.changeCount == changeCount else { return false }
            pending = Override(original: original, temporary: temporary, changeCount: changeCount)
            emitPasteboardTrace(stage: "temporary_write", pasteboard: pasteboard)
            return true
        }

        @discardableResult
        func scheduleRestoreIfNeeded(
            on pasteboard: NSPasteboard,
            delayOverride: Duration? = nil
        ) -> Task<Void, Never>? {
            guard let pending, pending.matches(pasteboard) else {
                discardPendingRestore()
                emitPasteboardTrace(
                    stage: "schedule_restore_skipped",
                    pasteboard: pasteboard,
                    details: "reason=not_owner"
                )
                return nil
            }

            let effectiveDelay = delayOverride ?? restoreDelay
            emitPasteboardTrace(
                stage: "schedule_restore",
                pasteboard: pasteboard,
                details:
                    "delayMs=\(durationMilliseconds(effectiveDelay)) originalItemCount=\(pending.original.itemCount) temporaryItemCount=\(pending.temporary.itemCount)"
            )
            pendingRestoreTask?.cancel()
            let restoreTask = Task { @MainActor [weak self, sleep] in
                try? await sleep(effectiveDelay)
                guard let self, !Task.isCancelled else { return }

                pendingRestoreTask = nil
                restoreImmediatelyIfNeeded(on: pasteboard)
            }
            pendingRestoreTask = restoreTask
            return restoreTask
        }

        @discardableResult
        func restoreImmediatelyIfNeeded(on pasteboard: NSPasteboard) -> Bool {
            let current = pending
            discardPendingRestore()
            guard let current, current.matches(pasteboard) else {
                emitPasteboardTrace(stage: "restore_skipped_mismatch", pasteboard: pasteboard)
                return false
            }

            current.original.restore(to: pasteboard)
            emitPasteboardTrace(
                stage: "restore_applied",
                pasteboard: pasteboard,
                details: "restoredItemCount=\(current.original.itemCount)"
            )
            return true
        }

        func discardPendingRestore() {
            pendingRestoreTask?.cancel()
            pendingRestoreTask = nil
            pending = nil
            logger.info(
                "PasteboardTrace stage=discard_pending"
            )
        }

        private func emitPasteboardTrace(
            stage: String,
            pasteboard: NSPasteboard,
            details: String? = nil
        ) {
            let detailsSuffix = details.map { " \($0)" } ?? ""
            logger.info(
                "PasteboardTrace stage=\(stage) changeCount=\(pasteboard.changeCount) pendingOriginalSnapshot=\(self.pending != nil)\(detailsSuffix)"
            )
        }

        private func durationMilliseconds(_ duration: Duration) -> String {
            let components = duration.components
            let milliseconds =
                (Double(components.seconds) * 1_000)
                + (Double(components.attoseconds) / 1_000_000_000_000_000)
            return String(format: "%.1f", milliseconds)
        }
    }

    struct PasteboardSnapshot {
        private let items: [[NSPasteboard.PasteboardType: Data]]

        var itemCount: Int {
            items.count
        }

        static func capture(from pasteboard: NSPasteboard) -> Self {
            let items = (pasteboard.pasteboardItems ?? []).map { item in
                var payload: [NSPasteboard.PasteboardType: Data] = [:]

                for type in item.types {
                    if let data = item.data(forType: type) {
                        payload[type] = data
                    }
                }

                return payload
            }

            return Self(items: items)
        }

        func matches(_ pasteboard: NSPasteboard) -> Bool {
            Self.capture(from: pasteboard).items == items
        }

        func restore(to pasteboard: NSPasteboard) {
            pasteboard.clearContents()

            let restoredItems = items.compactMap { payload -> NSPasteboardItem? in
                let item = NSPasteboardItem()
                var hasContent = false

                for (type, data) in payload {
                    if item.setData(data, forType: type) {
                        hasContent = true
                    }
                }

                return hasContent ? item : nil
            }

            if !restoredItems.isEmpty {
                let success = pasteboard.writeObjects(restoredItems)
                if !success {
                    dictationLogger.warning(
                        "Pasteboard restore failed: unable to write restored items to pasteboard"
                    )
                }
            } else if !items.isEmpty {
                dictationLogger.warning(
                    "Pasteboard restore failed: no items could be restored from snapshot"
                )
            }
        }
    }
#endif
