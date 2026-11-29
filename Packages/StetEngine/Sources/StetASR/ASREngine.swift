import Foundation

nonisolated public struct ASRResult: Sendable {
    public let sessionId: String
    public let text: String
    public let isFinal: Bool
    public let metrics: ASRMetrics?
    /// BCP-47 language the recognizer ran with, when known.
    public let languageCode: String?

    public init(
        sessionId: String,
        text: String,
        isFinal: Bool,
        metrics: ASRMetrics? = nil,
        languageCode: String? = nil
    ) {
        self.sessionId = sessionId
        self.text = text
        self.isFinal = isFinal
        self.metrics = metrics
        self.languageCode = languageCode
    }
}

nonisolated public struct ASRMetrics: Sendable {
    public let audioDuration: Double
    public let cpuDuration: Double
    public let wallDuration: Double
    public let rtf: Double

    public init(audioDuration: Double, cpuDuration: Double, wallDuration: Double, rtf: Double) {
        self.audioDuration = audioDuration
        self.cpuDuration = cpuDuration
        self.wallDuration = wallDuration
        self.rtf = rtf
    }
}

public protocol ASREngine: AnyObject {
    var name: String { get }
    var resultStream: AsyncStream<ASRResult> { get }

    /// Idempotent setup for long-lived resources such as the audio session and engine.
    /// Per-session resources, including recognition models, may be loaded lazily by
    /// `start(sessionId:)`.
    func prepare() async throws

    /// Begin a recording session. Assumes `prepare()` has already run; will lazy-prepare otherwise.
    func start(sessionId: String) async throws

    /// End the current recording session and finalize any pending recognition work.
    /// Long-lived audio resources remain prepared for the next session.
    func stop()

    /// Abort the current recording session immediately without emitting a final result.
    /// Long-lived audio resources remain prepared for the next session.
    func cancel()

    /// Rebuild audio resources after the system media services process resets.
    func resetAudio() async throws

    /// Release long-lived audio resources while idle without terminating the engine.
    /// Calling `prepare()` or `start(sessionId:)` later re-initializes audio capture.
    func suspendAudio()

    /// Fully release resources: stop audio engine, finish result stream, drop models.
    func teardown()
}

public extension ASREngine {
    func cancel() {
        stop()
    }

    func resetAudio() async throws {
        try await prepare()
    }

    func suspendAudio() {}
}
