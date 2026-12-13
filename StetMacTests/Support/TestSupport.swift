import AppKit
@preconcurrency import AVFoundation
import Foundation
import StetAI
import StetCore
import Testing
import CoreAudio

@testable import Stet

enum TestSupport {
    private nonisolated static let captureDiscoveryQueue = DispatchQueue(
        label: "StetTests.CaptureDeviceDiscovery",
        qos: .utility
    )

    nonisolated static func makeUserDefaults(suiteName: String = "StetTests.\(UUID().uuidString)")
        -> UserDefaults
    {
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    nonisolated static func temporaryFileURL(_ name: String = UUID().uuidString, ext: String = "tmp") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
            .appendingPathExtension(ext)
    }

    nonisolated static func temporaryDirectoryURL(_ name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
    }

    nonisolated static func availableCaptureDevices() async -> [AVCaptureDevice] {
        await withCheckedContinuation { continuation in
            captureDiscoveryQueue.async {
                continuation.resume(returning: MacCaptureAudioDevicePlanner.availableCaptureDevices())
            }
        }
    }

    static func jsonBody(from request: URLRequest) throws -> [String: Any] {
        let data = try requestBodyData(from: request)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func requestBodyData(from request: URLRequest) throws -> Data {
        if let httpBody = request.httpBody {
            return httpBody
        }

        guard let stream = request.httpBodyStream else {
            throw TestError.expected
        }

        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4_096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let bytesRead = stream.read(&buffer, maxLength: bufferSize)
            if bytesRead < 0 {
                throw stream.streamError ?? TestError.expected
            }
            if bytesRead == 0 {
                break
            }
            data.append(contentsOf: buffer.prefix(bytesRead))
        }

        return data
    }

    @MainActor
    static func eventually(
        timeout: Duration = .seconds(10),
        pollInterval: Duration = .milliseconds(10),
        condition: @MainActor @escaping () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout

        while clock.now < deadline {
            if condition() {
                return true
            }

            try? await Task.sleep(for: pollInterval)
        }

        await Task.yield()
        return condition()
    }

    nonisolated static func eventuallyAsync(
        timeout: Duration = .seconds(10),
        pollInterval: Duration = .milliseconds(10),
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout

        while clock.now < deadline {
            if await condition() {
                return true
            }

            try? await Task.sleep(for: pollInterval)
        }

        await Task.yield()
        return await condition()
    }
}

enum TestError: Error, Equatable {
    case expected
}

final class TestSecretStore: DictationSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func loadString(forAccount account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    func saveString(_ value: String, forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedValue.isEmpty {
            values.removeValue(forKey: account)
        } else {
            values[account] = trimmedValue
        }
    }

    func deleteString(forAccount account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        values.removeValue(forKey: account)
    }
}

@MainActor
final class TestClipboardService: ClipboardService {
    let pasteboard = NSPasteboard.withUniqueName()
    isolated deinit { pasteboard.releaseGlobally() }

    private(set) var copyOperations: [(text: String, transient: Bool)] = []
    var shouldFailCopy = false

    var copiedTexts: [String] {
        copyOperations.map(\.text)
    }

    var transientFlags: [Bool] {
        copyOperations.map(\.transient)
    }

    @discardableResult
    func copy(_ text: String, transient: Bool) -> Bool {
        copyOperations.append((text, transient))
        guard !shouldFailCopy else {
            pasteboard.clearContents()
            return false
        }
        return SystemClipboardService(pasteboard: pasteboard).copy(text, transient: transient)
    }
}

@MainActor
final class TestTextInjectionService: TextInjectionService {
    var isAvailable = true
    var didRequestAccess = false
    var didRequestAccessIfNeeded = false
    var didOpenAccessibilitySettings = false
    var pasteResult = true
    var pasteOutcome: TextInjectionOutcome = .verifiedSuccess
    var pasteGate: TestSuspensionGate?
    var replacementOutcome: TextReplacementOutcome = .replaced
    var selectedTextValue: String?
    var accessState = TextInjectionAccessState(
        hasAccessibilityAccess: true,
        hasPostEventAccess: true
    )
    private(set) var pasteTargets: [String?] = []
    private(set) var replacementTexts: [String] = []

    func requestAccess() {
        didRequestAccess = true
    }

    func requestAccessIfNeeded() {
        didRequestAccessIfNeeded = !isAvailable || !accessState.hasAccessibilityAccess
    }

    func openAccessibilitySettings() {
        didOpenAccessibilitySettings = true
    }

    func pasteClipboard(into application: NSRunningApplication?) async -> TextInjectionOutcome {
        pasteTargets.append(application?.bundleIdentifier)
        await pasteGate?.wait()
        return pasteResult ? pasteOutcome : .verificationFailed
    }

    func selectedText() -> String? {
        selectedTextValue
    }

    func replaceSelectedText(
        _ text: String,
        into application: NSRunningApplication?,
        keepResultInClipboard: Bool
    ) async -> TextReplacementOutcome {
        replacementTexts.append(text)
        pasteTargets.append(application?.bundleIdentifier)
        guard pasteResult else {
            let failure: TextInjectionOutcome = isAvailable ? .verificationFailed : .eventPostFailed
            return .injectionFailed(failure)
        }
        return replacementOutcome
    }
}

// Swift 6.3 (Xcode 26.6) can infer an invalid nonisolated modifier on cross-file actors
// conforming to Stet's nonisolated protocols in batch builds. Both services keep that conformance on a class.
final class ControllableSpeechService: SpeechService, TestAudioLevelSource, Sendable {
    enum StartBehavior: Sendable {
        case immediate
        case suspended
        case fail(any Error & Sendable)
    }

    enum ActivationBehavior: Sendable {
        case immediate
        case suspended
        case fail(any Error & Sendable)
    }

    enum StopBehavior: Sendable {
        case immediate(SpeechTranscriptionResult)
        case suspended
        case fail(any Error & Sendable)
    }

    let audioLevelBridge = LatestValueBroadcast<Double>()
    private let storage = Storage()

    func setStartBehavior(_ behavior: StartBehavior) async { await storage.setStartBehavior(behavior) }
    func setActivationBehavior(_ behavior: ActivationBehavior) async { await storage.setActivationBehavior(behavior) }
    func setStopBehavior(_ behavior: StopBehavior) async { await storage.setStopBehavior(behavior) }
    func setCancelFailsPendingStop(_ shouldFail: Bool) async { await storage.setCancelFailsPendingStop(shouldFail) }

    func counts() async -> (start: Int, activate: Int, stop: Int, cancel: Int) {
        await storage.counts()
    }

    func startRecording() async throws { try await storage.startRecording() }

    func startRecordingAndActivate() async throws {
        try await startRecording()
        try await activateRecordingWindow()
    }

    func activateRecordingWindow() async throws { try await storage.activateRecordingWindow() }

    func stopRecording(
        onCaptureStopped: (@Sendable () async -> Void)? = nil
    ) async throws -> SpeechTranscriptionResult {
        try await storage.stopRecording(onCaptureStopped: onCaptureStopped)
    }

    func cancelRecording() async { await storage.cancelRecording() }
    func prewarm() async {}
    func allowStart() async { await storage.allowStart() }
    func allowActivation() async { await storage.allowActivation() }

    func finishStop(with text: String) async {
        await finishStop(with: SpeechTranscriptionResult(text))
    }

    func finishStop(with result: SpeechTranscriptionResult) async {
        await storage.finishStop(with: result)
    }

    func failStop(with error: any Error & Sendable = TestError.expected) async {
        await storage.failStop(with: error)
    }

    func emitLevel(_ level: Double) async {
        audioLevelBridge.emit(level)
    }

    private actor Storage {
        private var startContinuation: CheckedContinuation<Void, Error>?
        private var activationContinuation: CheckedContinuation<Void, Error>?
        private var stopContinuation: CheckedContinuation<SpeechTranscriptionResult, Error>?

        private var startBehavior: StartBehavior = .immediate
        private var activationBehavior: ActivationBehavior = .immediate
        private var stopBehavior: StopBehavior = .immediate("transcript")
        private var cancelFailsPendingStop = true
        private var startCallCount = 0
        private var activationCallCount = 0
        private var stopCallCount = 0
        private var cancelCallCount = 0

        func setStartBehavior(_ behavior: StartBehavior) {
            startBehavior = behavior
        }

        func setActivationBehavior(_ behavior: ActivationBehavior) {
            activationBehavior = behavior
        }

        func setStopBehavior(_ behavior: StopBehavior) {
            stopBehavior = behavior
        }

        func setCancelFailsPendingStop(_ shouldFail: Bool) {
            cancelFailsPendingStop = shouldFail
        }

        func counts() -> (start: Int, activate: Int, stop: Int, cancel: Int) {
            (startCallCount, activationCallCount, stopCallCount, cancelCallCount)
        }

        func startRecording() async throws {
            startCallCount += 1

            switch startBehavior {
            case .immediate:
                return
            case .suspended:
                try await withCheckedThrowingContinuation { continuation in
                    startContinuation = continuation
                }
            case .fail(let error):
                throw error
            }
        }

        func activateRecordingWindow() async throws {
            activationCallCount += 1

            switch activationBehavior {
            case .immediate:
                return
            case .suspended:
                try await withCheckedThrowingContinuation { continuation in
                    activationContinuation = continuation
                }
            case .fail(let error):
                throw error
            }
        }

        func stopRecording(
            onCaptureStopped: (@Sendable () async -> Void)?
        ) async throws -> SpeechTranscriptionResult {
            stopCallCount += 1

            switch stopBehavior {
            case .immediate(let result):
                if let onCaptureStopped {
                    await onCaptureStopped()
                }
                return result
            case .suspended:
                if let onCaptureStopped {
                    await onCaptureStopped()
                }
                return try await withCheckedThrowingContinuation { continuation in
                    stopContinuation = continuation
                }
            case .fail(let error):
                throw error
            }
        }

        func cancelRecording() {
            cancelCallCount += 1
            startContinuation?.resume(throwing: CancellationError())
            startContinuation = nil
            activationContinuation?.resume(throwing: CancellationError())
            activationContinuation = nil
            guard cancelFailsPendingStop else { return }
            stopContinuation?.resume(throwing: CancellationError())
            stopContinuation = nil
        }

        func allowStart() {
            startContinuation?.resume(returning: ())
            startContinuation = nil
        }

        func allowActivation() {
            activationContinuation?.resume(returning: ())
            activationContinuation = nil
        }

        func finishStop(with result: SpeechTranscriptionResult) {
            stopContinuation?.resume(returning: result)
            stopContinuation = nil
        }

        func failStop(with error: any Error & Sendable) {
            stopContinuation?.resume(throwing: error)
            stopContinuation = nil
        }
    }
}

actor RecordingRewriteService: TextRewriteService {
    private let onPrewarm: @Sendable () -> Void

    init(onPrewarm: @escaping @Sendable () -> Void = {}) {
        self.onPrewarm = onPrewarm
    }

    private(set) var requests: [TextRewriteRequest] = []
    private(set) var prewarmRequests: [TextRewriteRequest] = []
    private var result = "rewritten"
    private var error: (any Error & Sendable)?

    func setResult(_ result: String) {
        self.result = result
    }

    func setError(_ error: (any Error & Sendable)?) {
        self.error = error
    }

    func recordedRequests() -> [TextRewriteRequest] {
        requests
    }

    func recordedPrewarmRequests() -> [TextRewriteRequest] {
        prewarmRequests
    }

    func prewarm(_ request: TextRewriteRequest) async {
        prewarmRequests.append(request)
        onPrewarm()
    }

    func rewrite(_ request: TextRewriteRequest) async throws -> String {
        requests.append(request)
        if let error {
            throw error
        }
        return result
    }
}

final class URLProtocolStub: URLProtocol, @unchecked Sendable {
    static let sessionIdentifierHeader = "X-Stet-Test-Session-ID"

    private static let lock = NSLock()
    private static var handlers: [String: @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)] = [:]

    static func makeSession(
        handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? = nil
    ) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        let id = UUID().uuidString
        configuration.httpAdditionalHeaders = [sessionIdentifierHeader: id]
        lock.withLock { handlers[id] = handler }
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let sessionID = request.value(forHTTPHeaderField: Self.sessionIdentifierHeader)
        let handler = Self.lock.withLock { sessionID.flatMap { Self.handlers[$0] } }
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: TestError.expected)
            return
        }

        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Holds an async dependency at a known suspension, even if its caller is cancelled.
actor TestSuspensionGate {
    private let onWait: @Sendable () -> Void

    init(onWait: @escaping @Sendable () -> Void = {}) {
        self.onWait = onWait
    }

    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private(set) var hasWaiter = false
    private(set) var observedCancellation = false

    func wait() async {
        await withTaskCancellationHandler {
            guard !isOpen else { return }
            hasWaiter = true
            onWait()
            await withCheckedContinuation { continuations.append($0) }
        } onCancel: {
            Task { await self.markCancelled() }
        }
    }

    private func markCancelled() { observedCancellation = true }

    func open() {
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

#if os(macOS)
    @MainActor
    final class FakeShellPresenter: MacShellPresenting {
        var onVisibilityChange: (() -> Void)?
        private(set) var isPanelVisible = false
        private(set) var applyDockVisibilityCalls: [Bool] = []
        private(set) var openSettingsCalls: [Bool] = []
        private(set) var settingsDidAppearCalls: [Bool] = []
        private(set) var settingsDidDisappearCalls: [Bool] = []
        private(set) var showTransientPanelCallCount = 0
        private(set) var hidePanelCallCount = 0

        func showPanel(appModel: any MacDictationPanelCoordinating) {
            isPanelVisible = true
            onVisibilityChange?()
        }

        func showTransientPanel(appModel: any MacDictationPanelCoordinating) {
            showTransientPanelCallCount += 1
            isPanelVisible = true
            onVisibilityChange?()
        }

        func hidePanel() {
            hidePanelCallCount += 1
            isPanelVisible = false
            onVisibilityChange?()
        }

        func togglePanel(appModel: any MacDictationPanelCoordinating) {
            isPanelVisible.toggle()
            onVisibilityChange?()
        }

        func panelDidHide() {
            isPanelVisible = false
            onVisibilityChange?()
        }

        func cancelScheduledPanelHide() {}

        func scheduleTransientPanelHideIfNeeded(currentState: @escaping @MainActor () -> DictationState) {
            _ = currentState()
        }

        func applyDockVisibility(showInDock: Bool) {
            applyDockVisibilityCalls.append(showInDock)
        }

        func openSettings(currentShowInDockPreference: Bool, using action: () -> Void) {
            openSettingsCalls.append(currentShowInDockPreference)
            action()
        }

        func settingsDidAppear(currentShowInDockPreference: Bool) {
            settingsDidAppearCalls.append(currentShowInDockPreference)
        }

        func settingsDidDisappear(currentShowInDockPreference: Bool) {
            settingsDidDisappearCalls.append(currentShowInDockPreference)
        }
    }

    @MainActor
    private final class TestPermissionGatePresenter: MacPermissionGatePresenting {

        func show(appModel: any MacPermissionsCoordinating) {}

        func hide() {}
    }

    @MainActor
    private final class TestHotkeyRegistrar: MacDictationHotkeyRegistering {

        func clearDictationHandlers() {}

        func registerDictationKeyDown(_ handler: @escaping () -> Void) {}
    }

    @MainActor
    final class TestMediaPlaybackController: MediaPlaybackControlling {
        private(set) var pauseCallCount = 0
        private(set) var resumeCallCount = 0

        func pausePlaybackIfNeeded() {
            pauseCallCount += 1
        }

        func resumePlaybackIfNeeded() {
            resumeCallCount += 1
        }
    }

    @MainActor
    final class TestSystemAudioMuting: SystemAudioMuting {
        private(set) var activateCallCount = 0
        private(set) var restoreCallCount = 0
        var canMute = true
        var onActivate: (() -> Void)?

        func activateMuteIfNeeded() -> Bool {
            activateCallCount += 1
            onActivate?()
            return canMute
        }

        func restoreMuteIfNeeded() {
            restoreCallCount += 1
        }
    }

    private final class SessionWorkspace: AppBranchWorkspaceObserving {
        var frontmostApplication: AppBranchWorkspaceApplicationSnapshot?

        func observeFrontmostApplicationChanges(_ handler: @escaping () -> Void) -> AppBranchWorkspaceObservationToken {
            AppBranchWorkspaceObservationToken(observer: NSObject())
        }

        func removeObservation(_ token: AppBranchWorkspaceObservationToken) {}
    }

    @MainActor
    final class SessionFixture {
        let speechService = ControllableSpeechService()
        let textInjectionService = TestTextInjectionService()
        let clipboardService = TestClipboardService()
        let shell = FakeShellPresenter()
        let media = TestMediaPlaybackController()
        let mute = TestSystemAudioMuting()
        let workflow: MacDictationWorkflowController
        let session: MacAppSessionController

        init(defaults: UserDefaults? = nil, clock: TestClock? = nil, bundleID: String? = nil) {
            let preferences = defaults ?? TestSupport.makeUserDefaults()
            if defaults == nil {
                preferences.set(true, forKey: MacPreferences.onboardingCompleted)
                preferences.set(false, forKey: MacPreferences.interactionSoundsEnabled)
            }
            let capture = MacDictationCaptureCoordinator(
                clipboardService: clipboardService,
                textInjectionService: textInjectionService,
                pasteboard: clipboardService.pasteboard,
                frontmostBundleIdentifierProvider: { bundleID }
            )
            workflow = MacDictationWorkflowController(
                dictationViewModel: DictationViewModel(session: DictationSession(speechService: speechService)),
                captureCoordinator: capture,
                mediaPlaybackController: media,
                systemAudioMuting: mute,
                settingsStore: DictationSettingsStore(defaults: preferences, secretStore: TestSecretStore()),
                interactionSoundPlayer: InteractionSoundPlayer(),
                mediaResumeDelay: clock == nil ? .zero : .seconds(1),
                mediaResumeSleep: { try await clock?.sleep(for: $0) }
            )
            session = MacAppSessionController(
                workflowController: workflow,
                shellPresentationController: shell,
                permissionGateController: TestPermissionGatePresenter(),
                permissionManager: MacPermissionManager(
                    textInjectionService: textInjectionService, microphoneAccessStatusProvider: { .allowed }),
                appBranchMonitor: AppBranchMonitor(workspace: SessionWorkspace()),
                defaults: preferences,
                notificationCenter: NotificationCenter(),
                hotkeyRegistrar: TestHotkeyRegistrar()
            )
            if let clock {
                session.clipboardPendingAutoDismissSleep = { try await clock.sleep(for: $0) }
            }
        }
    }
#endif

protocol TestAudioLevelSource: AudioLevelSource {
    var audioLevelBridge: LatestValueBroadcast<Double> { get }
}

extension TestAudioLevelSource {
    func makeAudioLevelStream() async -> AsyncStream<Double> { audioLevelBridge.makeStream() }
}

extension TestSupport {
    nonisolated static func makeAudioFile() throws -> URL {
        let url = temporaryFileURL(ext: "wav")
        try Data("audio-bytes".utf8).write(to: url)
        return url
    }
}

final class TestTranscriptionService: AudioFileTranscriptionService, Sendable {
    enum Outcome: Sendable {
        case success(String)
        case failure(any Error & Sendable)
    }

    typealias Invocation = (fileURL: URL, languageCode: String?, prompt: String?, duration: TimeInterval?)

    private let storage: Storage

    convenience init(result: String) {
        self.init(outcome: .success(result))
    }

    init(outcome: Outcome) {
        storage = Storage(outcome: outcome)
    }

    func setGate(_ gate: TestSuspensionGate) async { await storage.setGate(gate) }
    func setNilPromptGate(_ gate: TestSuspensionGate) async { await storage.setNilPromptGate(gate) }
    func setNilPromptOutcome(_ outcome: Outcome) async { await storage.setNilPromptOutcome(outcome) }
    func setOutcome(_ outcome: Outcome) async { await storage.setOutcome(outcome) }
    func callCount() async -> Int { await storage.callCount }
    func prompts() async -> [String?] { await storage.prompts }
    func lastInvocation() async -> Invocation? { await storage.lastInvocation }

    func transcribe(
        audioFileAt fileURL: URL,
        languageCode: String?,
        prompt: String?,
        audioDurationSeconds: TimeInterval?
    ) async throws -> TranscriptionResult {
        try await storage.transcribe(
            audioFileAt: fileURL,
            languageCode: languageCode,
            prompt: prompt,
            audioDurationSeconds: audioDurationSeconds
        )
    }

    private actor Storage {
        private var outcome: Outcome
        private var gate: TestSuspensionGate?
        private var nilPromptGate: TestSuspensionGate?
        private var nilPromptOutcome: Outcome?

        func setGate(_ gate: TestSuspensionGate) { self.gate = gate }
        func setNilPromptGate(_ gate: TestSuspensionGate) { nilPromptGate = gate }
        func setNilPromptOutcome(_ outcome: Outcome) { nilPromptOutcome = outcome }
        private(set) var callCount = 0
        private(set) var lastInvocation: Invocation?
        private(set) var prompts: [String?] = []

        init(outcome: Outcome) {
            self.outcome = outcome
        }

        func setOutcome(_ outcome: Outcome) {
            self.outcome = outcome
        }

        func transcribe(
            audioFileAt fileURL: URL,
            languageCode: String?,
            prompt: String?,
            audioDurationSeconds: TimeInterval?
        ) async throws -> TranscriptionResult {
            callCount += 1
            lastInvocation = (
                fileURL: fileURL, languageCode: languageCode, prompt: prompt, duration: audioDurationSeconds
            )
            prompts.append(prompt)
            #expect(!fileURL.path.isEmpty)
            if prompt == nil {
                await nilPromptGate?.wait()
                try Task.checkCancellation()
                if let nilPromptOutcome { return try result(for: nilPromptOutcome, languageCode: languageCode) }
            }
            await gate?.wait()
            return try result(for: outcome, languageCode: languageCode)
        }

        private func result(for outcome: Outcome, languageCode: String?) throws -> TranscriptionResult {
            switch outcome {
            case .success(let value):
                return TranscriptionResult(text: value, languageCode: languageCode)
            case .failure(let error):
                throw error
            }
        }
    }
}

extension TestSupport {
    nonisolated static let builtInMic = Stet.AudioHardwareDevice(
        id: 1, uid: "built-in", name: "MacBook Microphone", transportType: kAudioDeviceTransportTypeBuiltIn)
    nonisolated static let usbMic = Stet.AudioHardwareDevice(
        id: 2, uid: "usb", name: "USB Mic", transportType: kAudioDeviceTransportTypeUSB)

    nonisolated static func makePCMFileURL(samples: [Int16]) throws -> URL {
        let fileURL = TestSupport.temporaryFileURL(ext: "wav")
        let outputFormat = try #require(
            AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: TranscriptionUploadAudioFormat.macSampleRate,
                channels: TranscriptionUploadAudioFormat.macChannelCount,
                interleaved: false
            )
        )
        let audioFile = try AVAudioFile(
            forWriting: fileURL,
            settings: outputFormat.settings,
            commonFormat: outputFormat.commonFormat,
            interleaved: outputFormat.isInterleaved
        )

        let chunkSize = 4_096
        for startIndex in stride(from: 0, to: samples.count, by: chunkSize) {
            let endIndex = min(startIndex + chunkSize, samples.count)
            let frameCount = endIndex - startIndex
            let buffer = try #require(
                AVAudioPCMBuffer(
                    pcmFormat: outputFormat,
                    frameCapacity: AVAudioFrameCount(frameCount)
                )
            )
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channelData = try #require(buffer.int16ChannelData)

            for sampleIndex in 0..<frameCount {
                channelData[0][sampleIndex] = samples[startIndex + sampleIndex]
            }

            try audioFile.write(from: buffer)
        }

        return fileURL
    }

    private nonisolated static func speech(at time: Double) -> (envelope: Double, signal: Double) {
        let envelope = 0.55 + 0.45 * sin(2 * .pi * 2.8 * time)
        let glide = 170.0 + 35.0 * sin(2 * .pi * 1.3 * time)
        let carrier =
            sin(2 * .pi * glide * time)
            + 0.45 * sin(2 * .pi * glide * 2.0 * time)
            + 0.18 * sin(2 * .pi * glide * 3.0 * time)
        return (envelope, 0.72 * carrier + 0.08 * sin(2 * .pi * 2_300 * time))
    }

    nonisolated static func makeSpeechLikeSamples(count: Int, amplitude: Float) -> [Float] {
        var samples = Array(repeating: Float(0), count: count)
        for index in 2_400..<(count - 2_400) {
            let (envelope, signal) = speech(at: Double(index) / 16_000)
            samples[index] = max(-1, min(amplitude * Float(envelope) * Float(signal), 1))
        }
        return samples
    }

    nonisolated static func makeSpeechLikeSamples(amplitude: Int16) -> [Int16] {
        let silence = Array(repeating: Int16(0), count: 2_400)
        let spoken = (0..<11_200).map { index -> Int16 in
            let (envelope, signal) = speech(at: Double(index) / 16_000)
            return Int16(clamping: Int(Double(amplitude) * envelope * signal))
        }
        return silence + spoken + silence
    }

    private nonisolated static func noise<T>(count: Int, sample: (Double, Double) -> T) -> [T] {
        var state: UInt32 = 0x1234_ABCD
        return (0..<count).map { index in
            state = 1_664_525 &* state &+ 1_013_904_223
            return sample(Double(index) / 16_000, Double(Int32(bitPattern: state)) / Double(Int32.max))
        }
    }

    nonisolated static func makeStationaryNoiseSamples(count: Int, harmonic: Double = 0) -> [Float] {
        noise(count: count) { time, white in
            let hum = 0.3 * sin(2 * .pi * 90.0 * time) + harmonic * sin(2 * .pi * 180.0 * time)
            return Float(0.015 * white + 0.02 * hum)
        }
    }

    nonisolated static func makeStationaryNoiseSamples() -> [Int16] {
        noise(count: 16_000) { time, white in
            let hum =
                sin(2 * .pi * 90.0 * time) + 0.55 * sin(2 * .pi * 180.0 * time) + 0.2 * sin(2 * .pi * 1_700.0 * time)
            return Int16(clamping: Int(180.0 * hum + 35.0 * white))
        }
    }
}
