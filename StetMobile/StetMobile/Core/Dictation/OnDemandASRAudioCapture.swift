import Foundation
import OSLog

/// On-demand `AVAudioEngine` audio capture for in-app dictation in `StetMobile`.
/// Unlike `PersistentASRAudioCapture`, this never activates the microphone on launch or keeps
/// an audio session alive while idle—it starts hardware only during an active recording and
/// deactivates the audio session immediately on stop.
nonisolated final class OnDemandASRAudioCapture: ASRAudioCapturing, @unchecked Sendable {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile",
        category: "OnDemandASRAudioCapture"
    )

    private let strategy: ASRAudioInputStrategy
    private let hardware: any ASRAudioCaptureHardware
    private let lock = NSLock()
    private var activeHandler: ASRAudioFrameHandler?

    init(
        strategy: ASRAudioInputStrategy = .builtInPreferred,
        hardware: (any ASRAudioCaptureHardware)? = nil
    ) {
        self.strategy = strategy
        self.hardware = hardware ?? AVAudioEngineASRAudioCaptureHardware(strategy: strategy)
    }

    func prepare() async throws {
        // Intentionally do not grab the microphone until the user starts recording.
    }

    func start(handler: @escaping ASRAudioFrameHandler) async throws {
        try lock.withLock {
            guard activeHandler == nil else {
                throw ASRAudioCaptureError.consumerAlreadyActive
            }
            activeHandler = handler
        }

        do {
            let resolution = try await hardware.prepare { [weak self] result in
                self?.deliver(result)
            }
            Self.logger.info(
                "event=on_demand_capture_started strategy=\(self.strategy.rawValue, privacy: .public) resolution=\(resolution.logValue, privacy: .public)"
            )
        } catch {
            lock.withLock {
                activeHandler = nil
            }
            hardware.teardown()
            throw error
        }
    }

    func stop() {
        let wasActive = lock.withLock { () -> Bool in
            let hadHandler = activeHandler != nil
            activeHandler = nil
            return hadHandler
        }
        if wasActive || hardware.isRunning {
            hardware.teardown()
            Self.logger.info("event=on_demand_capture_stopped strategy=\(self.strategy.rawValue, privacy: .public)")
        }
    }

    func reset() async throws {
        stop()
    }

    func teardown() {
        stop()
    }

    private func deliver(_ result: Result<ASRAudioFrame, ASRAudioCaptureError>) {
        let handler = lock.withLock { activeHandler }
        handler?(result)
    }
}
