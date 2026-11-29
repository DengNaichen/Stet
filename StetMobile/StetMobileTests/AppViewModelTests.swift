import Combine
import Foundation
import Testing
@testable import StetMobile

@MainActor
struct AppViewModelTests {
    @Test
    func incomingURLsRouteToSettingsAndSetup() async {
        let coordinator = RoutingDictationCoordinator()
        let dictationViewModel = SenseVoiceViewModel(coordinator: coordinator)
        var speechAuthRequests = 0
        let subject = AppViewModel(
            dictationViewModel: dictationViewModel,
            requestSpeechAuthorization: { speechAuthRequests += 1 }
        )
        dictationViewModel.start()

        subject.selectedTab = .dictionary
        #expect(subject.handleIncomingURL(URL(string: "stetmobile://other")!) == false)
        #expect(subject.selectedTab == .dictionary)
        #expect(coordinator.recoverCallCount == 0)
        #expect(speechAuthRequests == 0)

        #expect(subject.handleIncomingURL(URL(string: "stetmobile://settings")!))
        #expect(subject.selectedTab == .settings)
        #expect(coordinator.recoverCallCount == 0)
        #expect(speechAuthRequests == 0)

        #expect(subject.handleIncomingURL(URL(string: "stetmobile://setup")!))
        #expect(subject.selectedTab == .dictation)
        #expect(coordinator.recoverCallCount == 1)
        #expect(speechAuthRequests == 1)

        await coordinator.shutdown()
    }

    @Test
    func rawCoordinatorFailureIsNotExposed() async {
        let coordinator = RoutingDictationCoordinator()
        let subject = SenseVoiceViewModel(coordinator: coordinator)
        var states = subject.$state.values.makeAsyncIterator()
        _ = await states.next()
        subject.start()

        coordinator.emit(
            .failed(
                sessionId: nil,
                message: "The Apple Speech language model could not be installed."
            )
        )

        #expect(
            await states.next()
                == .failed("Dictation isn't available right now. Please try again.")
        )
        #expect(subject.partialStatus == "Dictation isn't available right now. Please try again.")
        await coordinator.shutdown()
    }

    @Test
    func recordingUpdatesLevelDirectlyAndProcessingFreezesTheLastLevel() async {
        let coordinator = RoutingDictationCoordinator()
        let subject = SenseVoiceViewModel(coordinator: coordinator)
        var states = subject.$state.values.makeAsyncIterator()
        _ = await states.next()
        subject.start()

        coordinator.emit(.recording(sessionId: "session-a"))
        #expect(await states.next() == .recording)

        subject.updateRecordingLevel(0.4)
        #expect(isNear(subject.recordingLevel, 0.4))

        subject.updateRecordingLevel(0.9)
        #expect(isNear(subject.recordingLevel, 0.9))

        coordinator.emit(.transcribing(sessionId: "session-a"))
        #expect(await states.next() == .processing)
        let frozenLevel = subject.recordingLevel

        subject.updateRecordingLevel(0.1)
        #expect(subject.recordingLevel == frozenLevel)

        coordinator.emit(.completed(sessionId: "session-a", text: "hello", metrics: nil))
        #expect(await states.next() == .idle)
        #expect(subject.recordingLevel == 0)
        await coordinator.shutdown()
    }

    private func isNear(_ lhs: Double, _ rhs: Double, tolerance: Double = 0.000_001) -> Bool {
        abs(lhs - rhs) <= tolerance
    }
}

@MainActor
private final class RoutingDictationCoordinator: DictationSessionCoordinating {
    let events: AsyncStream<DictationCoordinatorEvent>
    private(set) var phase: DictationCoordinatorPhase = .idle

    private let continuation: AsyncStream<DictationCoordinatorEvent>.Continuation
    private(set) var recoverCallCount = 0

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func start() {}
    func recoverAudioSession() {
        recoverCallCount += 1
    }
    func startRecording(sessionId _: String) {}
    func stopRecording(sessionId _: String?) {}
    func cancelRecording(sessionId _: String) {}

    func shutdown() async {
        continuation.finish()
    }

    func emit(_ event: DictationCoordinatorEvent) {
        continuation.yield(event)
    }
}
