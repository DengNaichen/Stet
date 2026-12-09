import AppKit
import ApplicationServices
import StetCore

/// A bound target can report a focus/protection change without exposing any text.
nonisolated protocol CorrectionSnapshotReading: Sendable {
    func read() async -> MacCorrectionReader.Reading
}

/// Serializes AX IPC off the main actor. An observation always reuses the
/// captured element and (for hc) the captured pane.
actor MacCorrectionReader {
    nonisolated enum Reading: Sendable {
        case value(String)
        case unavailable
        case differentTarget
        case protectedContent
    }

    nonisolated struct Capture: Sendable {
        let observation: CorrectionObservation
        let strategy: String
        let reader: any CorrectionSnapshotReading
    }

    enum Failure: String, Error {
        case noExternalFrontmostApp, noFocusedElement, protectedContent, textUnavailable, invalidInitialSnapshot
    }

    private let ax: CorrectionAX
    private var wakeAttempts: [pid_t: TimeInterval] = [:]

    private let frontmostPID: @Sendable () -> pid_t?
    init(
        ax: CorrectionAX = .init(),
        frontmostPID: @escaping @Sendable () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    ) {
        self.ax = ax
        self.frontmostPID = frontmostPID
    }

    nonisolated static func isTerminal(_ bundleID: String?) -> Bool {
        switch bundleID?.lowercased() {
        case "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
            "dev.warp.warp-stable", "dev.warp.warp-preview", "dev.herdr.app":
            true
        default: false
        }
    }

    func wakeIfNeeded(_ app: AXUIElement, pid: pid_t, now: TimeInterval) {
        wakeAttempts = wakeAttempts.filter { now - $0.value < 60 }
        guard wakeAttempts[pid] == nil else { return }
        wakeAttempts[pid] = now
        ax.wake(app)
    }

    private func isFront(_ app: NSRunningApplication) -> Bool {
        !Task.isCancelled && !app.isTerminated && frontmostPID() == app.processIdentifier
    }

    func capture(app: NSRunningApplication, inserted: String) async throws -> Capture {
        // Activation runs concurrently with this preflight. The paste path
        // cancels it at Cmd-V, so a late baseline can never verify a paste.
        let activationDeadline = ContinuousClock.now + .milliseconds(200)
        while !isFront(app) {
            try Task.checkCancellation()
            guard !app.isTerminated, ContinuousClock.now < activationDeadline else {
                throw Failure.noExternalFrontmostApp
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        let pid = app.processIdentifier
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.08)
        let terminal = Self.isTerminal(app.bundleIdentifier)
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard isFront(app) else { throw Failure.noExternalFrontmostApp }
            let field = ax.focused(pid: pid, app: root)
            if let field {
                guard ax.permitsContent(field) else { throw Failure.protectedContent }
                let target = CorrectionAXTarget(
                    ax: ax, app: app, root: root, field: field, terminal: terminal, frontmostPID: frontmostPID)
                let role = ax.value(field, kAXRoleAttribute) as? String
                if role != kAXWindowRole && role != kAXApplicationRole, let before = ax.text(field, terminal: terminal)
                {
                    let now = ProcessInfo.processInfo.systemUptime
                    if terminal {
                        guard
                            let observation = CorrectionObservation(
                                terminalBefore: before, inserted: inserted, startedAt: now)
                        else { throw Failure.invalidInitialSnapshot }
                        return Capture(observation: observation, strategy: "terminalAX", reader: target)
                    }
                    if let selection = ax.range(field, kAXSelectedTextRangeAttribute),
                        let observation = CorrectionObservation(
                            before: before, selection: selection, inserted: inserted, startedAt: now)
                    {
                        return Capture(observation: observation, strategy: "bookmark", reader: target)
                    }
                    guard
                        let observation = CorrectionObservation(
                            before: before, selection: nil, inserted: inserted, startedAt: now)
                    else { throw Failure.invalidInitialSnapshot }
                    return Capture(observation: observation, strategy: "selectionless", reader: target)
                }
                if app.bundleIdentifier == "dev.herdr.app", role == kAXWindowRole, let url = app.executableURL {
                    let reader = HerdrScreenReader(app: url)
                    if let pane = await reader.focusedTarget(),
                        await target.check() == nil,
                        let before = await reader.screen(of: pane), await target.check() == nil,
                        let observation = CorrectionObservation(
                            terminalBefore: before, inserted: inserted, startedAt: ProcessInfo.processInfo.systemUptime)
                    {
                        return Capture(
                            observation: observation, strategy: "terminalHerdr",
                            reader: HerdrCorrectionTarget(window: target, reader: reader, pane: pane))
                    }
                }
            }
            guard attempt == 0 else { throw field == nil ? Failure.noFocusedElement : Failure.textUnavailable }
            wakeIfNeeded(root, pid: pid, now: ProcessInfo.processInfo.systemUptime)
            try await Task.sleep(for: .milliseconds(12))
        }
        throw Failure.textUnavailable
    }

}

private actor CorrectionAXTarget: CorrectionSnapshotReading {
    let ax: CorrectionAX
    let app: NSRunningApplication
    let root: AXUIElement
    let field: AXUIElement
    let terminal: Bool
    let frontmostPID: @Sendable () -> pid_t?

    init(
        ax: CorrectionAX, app: NSRunningApplication, root: AXUIElement, field: AXUIElement, terminal: Bool,
        frontmostPID: @escaping @Sendable () -> pid_t?
    ) {
        self.ax = ax
        self.app = app
        self.root = root
        self.field = field
        self.terminal = terminal
        self.frontmostPID = frontmostPID
    }

    func check() -> MacCorrectionReader.Reading? {
        guard !Task.isCancelled, !app.isTerminated, frontmostPID() == app.processIdentifier else {
            return .differentTarget
        }
        guard let focused = ax.focused(pid: app.processIdentifier, app: root) else { return .unavailable }
        guard ax.permitsContent(focused) else { return .protectedContent }
        return CFEqual(focused, field) ? nil : .differentTarget
    }

    func read() -> MacCorrectionReader.Reading {
        if let failure = check() { return failure }
        guard let text = ax.text(field, terminal: terminal) else { return .unavailable }
        return check() ?? .value(text)
    }
}

private nonisolated struct HerdrCorrectionTarget: CorrectionSnapshotReading {
    let window: CorrectionAXTarget
    let reader: HerdrScreenReader
    let pane: HerdrScreenReader.Target

    @concurrent func read() async -> MacCorrectionReader.Reading {
        guard let focused = await reader.focusedTarget() else { return .unavailable }
        guard focused == pane else { return .differentTarget }
        if let failure = await window.check() { return failure }
        guard let screen = await reader.screen(of: pane) else { return .unavailable }
        return await window.check() ?? .value(screen)
    }
}
