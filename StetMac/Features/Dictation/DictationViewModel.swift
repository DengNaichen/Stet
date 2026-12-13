import Foundation
import Combine
#if os(macOS)
    import StetCore
    import StetVisuals
#endif

/// Adapts session output for views and owns feedback after text delivery.
@MainActor
final class DictationViewModel: ObservableObject {
    typealias ResultTransformer = DictationSession.ResultTransformer

    @Published private(set) var state: DictationState
    let metering = DictationMeteringState()

    private let session: DictationSession
    private var cancellables = Set<AnyCancellable>()

    var isBusy: Bool { session.state.isBusy || session.isReleasingCapture }

    var busyUpdates: AnyPublisher<Bool, Never> {
        session.$state.combineLatest(session.$isReleasingCapture)
            .map { $0.isBusy || $1 }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var captureSessionID: UInt64 { session.captureSessionID }
    var recordingLevel: Double { metering.recordingLevel }
    #if os(macOS)
        var audioFeatures: MacDictationCapsuleVisualSignals { metering.audioFeatures }
    #endif

    init(session: DictationSession) {
        self.session = session
        state = session.state
        session.$state
            .sink { [weak self] in self?.state = $0 }
            .store(in: &cancellables)
        session.$hasPreparedCapture.dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        session.$recordingLevel
            .sink { [weak self] in self?.metering.recordingLevel = $0 }
            .store(in: &cancellables)
        #if os(macOS)
            session.$audioFeatures
                .sink { [weak self] in self?.metering.audioFeatures = $0 }
                .store(in: &cancellables)
        #endif
    }

    func send(_ action: DictationAction) {
        DictationRuntimeProbe.shared.markAction("dictationAction.\(actionName(for: action))")
        switch action {
        case .startTapped:
            guard case .idle = state else { return }
            startCapture()
        case .stopTapped:
            guard state.isCaptureInFlight else { return }
            stopCapture()
        case .resetTapped:
            session.cancel()
        case .transcriptionSucceeded(let text):
            state = .result(text)
        case .clipboardPending(let text):
            state = .clipboardPending(text)
        case .transcriptionFailed(let failure):
            state = .error(failure)
        }
    }

    func prewarm() async {
        await session.prewarm()
    }

    func startCapture(activateWhenReady: Bool = true, transform: ResultTransformer? = nil) {
        session.startCapture(activateWhenReady: activateWhenReady, transform: transform)
    }

    func activateCaptureWindow() {
        session.activateCaptureWindow()
    }

    func stopCapture(onCaptureStopped: (@MainActor @Sendable () -> Void)? = nil) {
        session.stopCapture(onCaptureStopped: onCaptureStopped)
    }

    private func actionName(for action: DictationAction) -> String {
        switch action {
        case .startTapped: "startTapped"
        case .stopTapped: "stopTapped"
        case .resetTapped: "resetTapped"
        case .transcriptionSucceeded: "transcriptionSucceeded"
        case .clipboardPending: "clipboardPending"
        case .transcriptionFailed: "transcriptionFailed"
        }
    }
}

/// High-frequency visualization changes are observed only by the capsule.
@MainActor
final class DictationMeteringState: ObservableObject {
    @Published var recordingLevel = 0.0
    #if os(macOS)
        @Published var audioFeatures = MacDictationCapsuleVisualSignals.zero
    #endif
}
