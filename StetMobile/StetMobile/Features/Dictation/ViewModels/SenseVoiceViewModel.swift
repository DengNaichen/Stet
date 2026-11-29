import Combine
import Foundation
import UIKit

@MainActor
final class SenseVoiceViewModel: ObservableObject {
    enum State: Equatable {
        case loading
        case idle
        case starting
        case recording
        case processing
        case rewriting
        case failed(String)
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var transcript = ""
    @Published private(set) var partialStatus = "Loading..."
    @Published private(set) var completedSessionId: String?
    @Published private(set) var recordingLevel: Double = 0

    private let coordinator: any DictationSessionCoordinating
    private var eventsListener: Task<Void, Never>?
    private let impactGenerator = UIImpactFeedbackGenerator(style: .medium)
    private let notificationGenerator = UINotificationFeedbackGenerator()

    init(coordinator: any DictationSessionCoordinating) {
        self.coordinator = coordinator
    }

    var isRecording: Bool {
        switch state {
        case .starting, .recording:
            true
        default:
            false
        }
    }

    var canToggleRecording: Bool {
        switch state {
        case .idle, .starting, .recording:
            true
        default:
            false
        }
    }

    func start() {
        guard eventsListener == nil else { return }

        let events = coordinator.events
        eventsListener = Task { @MainActor [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
        coordinator.start()
    }

    func ensureMicAlive() {
        coordinator.recoverAudioSession()
    }

    func toggleRecording() {
        guard canToggleRecording else { return }
        impactGenerator.impactOccurred()

        if isRecording {
            coordinator.stopRecording(sessionId: nil)
        } else {
            coordinator.startRecording(sessionId: UUID().uuidString)
        }
    }

    func clearTranscript() {
        transcript = ""
    }

    func updateRecordingLevel(_ level: Float) {
        guard state == .recording else { return }
        let normalized = Double(level)
        recordingLevel = normalized.isFinite ? min(max(normalized, 0), 1) : 0
    }

    private func handle(_ event: DictationCoordinatorEvent) {
        switch event {
        case .loading:
            recordingLevel = 0
            state = .loading
            partialStatus = "Preparing speech recognition..."

        case .ready:
            recordingLevel = 0
            state = .idle
            partialStatus = "Ready. Dictate here or directly in the Stet keyboard."

        case .starting:
            recordingLevel = 0
            state = .starting
            partialStatus = "Starting microphone..."

        case .recording:
            state = .recording
            partialStatus = "Recording..."

        case .transcribing:
            state = .processing
            partialStatus = "Decoding..."

        case .rewriting:
            state = .rewriting
            partialStatus = "Rewriting..."

        case .partialTranscript(_, let text):
            transcript = text

        case .completed(let sessionId, let text, _):
            recordingLevel = 0
            transcript = text
            state = .idle
            completedSessionId = sessionId
            partialStatus = text.isEmpty ? "Empty result." : "Finished."
            if !text.isEmpty {
                notificationGenerator.notificationOccurred(.success)
            }

        case .failed:
            recordingLevel = 0
            let userFacingMessage = "Dictation isn't available right now. Please try again."
            state = .failed(userFacingMessage)
            partialStatus = userFacingMessage
        }
    }
}
