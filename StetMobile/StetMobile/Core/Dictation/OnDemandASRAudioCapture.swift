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
    private var activeGeneration: UUID?

    init(
        strategy: ASRAudioInputStrategy = .builtInPreferred,
        hardware: (any ASRAudioCaptureHardware)? = nil
    ) {
        self.strategy = strategy
        self.hardware = hardware ?? AVAudioEngineASRAudioCaptureHardware(strategy: strategy)
    }

    nonisolated func prepare() async throws {
        // Intentionally do not grab the microphone until the user starts recording.
    }

    nonisolated func start(generation: UUID, handler: @escaping ASRCaptureHandler) async throws {
        try lock.withLock {
            guard activeGeneration == nil else {
                throw ASRAudioCaptureError.consumerAlreadyActive
            }
            activeGeneration = generation
        }

        do {
            let resolution = try await hardware.prepare { [weak self] result in
                guard let self, self.lock.withLock({ self.activeGeneration == generation }) else { return }
                handler(result.mapError { $0 as any Error })
            }
            Self.logger.info(
                "event=on_demand_capture_started strategy=\(self.strategy.rawValue, privacy: .public) resolution=\(resolution.logValue, privacy: .public)"
            )
        } catch {
            stop(generation: generation)
            throw error
        }
    }

    nonisolated func stop(generation: UUID) {
        let wasActive = lock.withLock {
            guard activeGeneration == generation else { return false }
            activeGeneration = nil
            return true
        }
        if wasActive { hardware.teardown() }
    }

    nonisolated func reset() async throws { teardown() }

    nonisolated func teardown() {
        lock.withLock { activeGeneration = nil }
        hardware.teardown()
    }
}
