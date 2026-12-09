import Darwin
import Foundation

/// A read is bound to a local Herdr window, tab, pane and terminal address.
nonisolated struct HerdrScreenReader: Sendable {
    struct Target: Equatable, Sendable {
        let space: String
        let tab: String
        let pane: String
        let terminal: String
    }

    private struct Status: Decodable {
        let space: String
        let tab: String
        let focused_pane: String
        let layout: String
        let overlays: [String]
        struct FloatState: Decodable {}
        let floats: [String: FloatState]
    }
    private struct Layout: Decodable {
        struct Space: Decodable {
            let id: String
            let machine: String?
            let active: Bool
            let tabs: [Tab]
        }
        struct Tab: Decodable {
            let id: String
            let active: Bool
            let terminals: [Terminal]
        }
        struct Terminal: Decodable {
            let pane: String?
            let terminal: String
        }
        let spaces: [Space]
    }
    private struct Screen: Decodable {
        let complete: Bool
        let how: String
        let text: String
    }

    let app: URL
    var hc = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/hc")
    var run: @Sendable (URL, [String]) async -> Data? = { await output($0, $1) }

    private func status() async -> Status? {
        guard let data = await run(app, ["status"]), let status = try? JSONDecoder().decode(Status.self, from: data),
            status.layout == "main", status.overlays.isEmpty, status.floats.isEmpty
        else { return nil }
        return status
    }

    func focusedTarget() async -> Target? {
        guard let focus = await status(), let data = await run(app, ["ls"]),
            let layout = try? JSONDecoder().decode(Layout.self, from: data),
            let space = layout.spaces.first(where: { $0.active && $0.id == focus.space && $0.machine == nil }),
            let tab = space.tabs.first(where: { $0.active && $0.id == focus.tab })
        else { return nil }
        let panes = tab.terminals.filter { $0.pane == focus.focused_pane }
        guard panes.count == 1, let address = panes.first?.terminal,
            address.wholeMatch(of: /t[0-9a-z]+/) != nil
        else { return nil }
        return Target(space: space.id, tab: tab.id, pane: focus.focused_pane, terminal: address)
    }

    /// Caller has just resolved the target. Discard output if focus moved during IPC.
    func screen(of target: Target) async -> String? {
        guard let data = await run(hc, ["read", target.terminal, "--lines", "0", "--json"]),
            let screen = try? JSONDecoder().decode(Screen.self, from: data),
            screen.complete, screen.how == "screen", await focusedTarget() == target
        else { return nil }
        return String(decoding: screen.text.utf16.suffix(32_768), as: UTF16.self)
    }

    /// Drain the pipe while the process runs. A full pipe cannot block timeout
    /// handling, and neither stderr nor viewport data ever goes to a log/file.
    @concurrent static func output(_ executable: URL, _ arguments: [String], timeout: Duration = .milliseconds(120))
        async -> Data?
    {
        guard !Task.isCancelled, FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        let process = Process()
        let pipe = Pipe()
        let fd = pipe.fileHandleForReading.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return nil }
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let deadline = ContinuousClock.now + timeout
        do { try process.run() } catch { return nil }
        defer { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while !Task.isCancelled && ContinuousClock.now < deadline {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                guard data.count + count <= 1_048_576 else { return nil }
                data.append(contentsOf: buffer.prefix(count))
            } else if count == 0 && !process.isRunning {
                return process.terminationStatus == 0 ? data : nil
            } else if count < 0 && errno != EAGAIN && errno != EINTR {
                return nil
            } else {
                do { try await Task.sleep(for: .milliseconds(2)) } catch { return nil }
            }
        }
        return nil
    }
}
