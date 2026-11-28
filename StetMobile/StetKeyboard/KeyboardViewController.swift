import AVFoundation
import Foundation
import StetCore
import UIKit

private enum KeyboardButtonState: Equatable {
    case idle
    case starting
    case recording
    case processing
    case done
    case error
}

private enum KeyboardSetupAction: Equatable {
    case openStetSetup
    case openStetSettings

    var url: URL {
        switch self {
        case .openStetSetup:
            URL(string: "stetmobile://setup")!
        case .openStetSettings:
            URL(string: "stetmobile://settings")!
        }
    }
}

final class KeyboardViewController: UIInputViewController {
    private enum Layout {
        static let keyboardHeight: CGFloat = 236
        static let actionDiameter: CGFloat = 124
        static let returnWidth: CGFloat = 120
        static let returnHeight: CGFloat = 48
        static let utilityDiameter: CGFloat = 48
        static let horizontalInset: CGFloat = 20
        static let actionSpacing: CGFloat = 14
        static let actionStackVerticalOffset: CGFloat = 2
    }

    private let deleteButton = UIButton(type: .system)
    private let actionButton = UIButton(type: .custom)
    private let returnButton = UIButton(type: .system)
    private let nextKeyboardButton = UIButton(type: .system)
    private let statusBannerButton = UIButton(type: .system)
    private let actionStack = UIStackView()
    private let thinkingOrbView = KeyboardThinkingOrbCanvasView()

    private let webAudioCapture = WebAudioCapture()
    private let speechSettingsStore = SpeechRecognitionSettingsStore()
    private let rewriteSettingsStore = RewriteSettingsStore()
    private lazy var engine: AppleSpeechDictationEngine = {
        let engine = AppleSpeechDictationEngine(
            settingsStore: speechSettingsStore,
            dictionary: AppGroupDictionaryReader(),
            audioCapture: webAudioCapture,
            allowsAssetDownload: false
        )
        engine.onVolumeUpdate = { [weak self] level in
            Task { @MainActor [weak self] in
                guard let self, self.buttonState == .recording else { return }
                self.latestVolume = Double(level)
                self.updateThinkingOrb()
            }
        }
        return engine
    }()

    private lazy var coordinator: DictationSessionCoordinator = DictationSessionCoordinator(
        engine: engine,
        permissionProvider: ExistingMicrophonePermissionProvider(),
        postProcessor: SettingsTranscriptPostProcessor(
            settingsStore: rewriteSettingsStore,
            dictionary: AppGroupDictionaryReader()
        ),
        observesAudioSessionNotifications: false,
        timingStore: .shared,
        activityRecorder: QueuedKeyboardDictationActivityRecorder()
    )

    private var buttonState: KeyboardButtonState = .idle
    private var isVisible = false
    private var latestVolume: Double = 0
    private var activeSessionId: String?
    private var activeStatusAction: KeyboardSetupAction?
    private var eventsTask: Task<Void, Never>?
    private var preflightTask: Task<Void, Never>?
    private var doneResetTimer: Timer?
    private var errorResetTimer: Timer?
    private var deleteInitialTimer: Timer?
    private var deleteRepeatTimer: Timer?

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let notificationFeedback = UINotificationFeedbackGenerator()

    override func loadView() {
        view = UIInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureKeyboardHeight()
        configureActionButton()
        configureControlButtons()
        configureNextKeyboardButton()
        configureStatusBanner()
        webAudioCapture.attach(to: view)
        startCoordinatorEvents()
        updateActionButton()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        nextKeyboardButton.isHidden = !needsInputModeSwitchKey
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isVisible = true
        speechSettingsStore.reloadFromDefaults()
        rewriteSettingsStore.reloadFromDefaults()
        webAudioCapture.attach(to: view)
        updateActionButton()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        impactFeedback.prepare()
        notificationFeedback.prepare()
        updateActionButton()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        isVisible = false
        preflightTask?.cancel()
        preflightTask = nil
        stopDoneResetTimer()
        stopErrorResetTimer()
        stopDeleteRepeat()

        if let sessionId = activeSessionId {
            activeSessionId = nil
            coordinator.cancelRecording(sessionId: sessionId)
        } else {
            webAudioCapture.stop()
        }

        if buttonState != .idle {
            buttonState = .idle
            latestVolume = 0
            updateActionButton()
        } else {
            updateThinkingOrb()
        }
    }

    deinit {
        eventsTask?.cancel()
        preflightTask?.cancel()
        webAudioCapture.teardown()
    }

    // MARK: - View Setup

    private func configureKeyboardHeight() {
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: Layout.keyboardHeight)
        heightConstraint.priority = UILayoutPriority(999)
        heightConstraint.isActive = true
    }

    private func configureActionButton() {
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        actionButton.addTarget(self, action: #selector(handleActionButton), for: .touchUpInside)
        actionButton.addTarget(self, action: #selector(handleActionPressDown), for: .touchDown)
        actionButton.addTarget(
            self,
            action: #selector(handleActionPressUp),
            for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit]
        )
        actionButton.accessibilityIdentifier = "DictationButton"
        // Non-zero alpha ensures UIKit hit-testing always hits the full circular target.
        actionButton.backgroundColor = UIColor.label.withAlphaComponent(0.001)
        actionButton.layer.cornerRadius = Layout.actionDiameter / 2
        actionButton.clipsToBounds = false

        thinkingOrbView.translatesAutoresizingMaskIntoConstraints = false
        actionButton.addSubview(thinkingOrbView)

        NSLayoutConstraint.activate([
            actionButton.widthAnchor.constraint(equalToConstant: Layout.actionDiameter),
            actionButton.heightAnchor.constraint(equalToConstant: Layout.actionDiameter),
            thinkingOrbView.leadingAnchor.constraint(equalTo: actionButton.leadingAnchor),
            thinkingOrbView.trailingAnchor.constraint(equalTo: actionButton.trailingAnchor),
            thinkingOrbView.topAnchor.constraint(equalTo: actionButton.topAnchor),
            thinkingOrbView.bottomAnchor.constraint(equalTo: actionButton.bottomAnchor),
        ])
    }

    private func configureControlButtons() {
        configureEditingButton(
            deleteButton,
            systemImage: "delete.left.fill",
            accessibilityLabel: "Delete",
            width: Layout.utilityDiameter,
            height: Layout.utilityDiameter,
            action: nil
        )
        deleteButton.accessibilityIdentifier = "DeleteButton"
        deleteButton.addTarget(self, action: #selector(handleDeleteDown), for: .touchDown)
        deleteButton.addTarget(
            self,
            action: #selector(handleDeleteUp),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )

        configureEditingButton(
            returnButton,
            title: "return",
            accessibilityLabel: "New Line",
            width: Layout.returnWidth,
            height: Layout.returnHeight,
            action: #selector(handleReturnButton)
        )
        returnButton.accessibilityIdentifier = "ReturnButton"

        actionStack.axis = .vertical
        actionStack.alignment = .center
        actionStack.spacing = Layout.actionSpacing
        actionStack.translatesAutoresizingMaskIntoConstraints = false
        actionStack.addArrangedSubview(actionButton)
        actionStack.addArrangedSubview(returnButton)
        view.addSubview(actionStack)
        view.addSubview(deleteButton)

        NSLayoutConstraint.activate([
            actionStack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            actionStack.centerYAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.centerYAnchor,
                constant: Layout.actionStackVerticalOffset
            ),
            deleteButton.topAnchor.constraint(equalTo: actionButton.topAnchor, constant: 8),
            deleteButton.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -Layout.horizontalInset
            ),
        ])
    }

    private func configureEditingButton(
        _ button: UIButton,
        systemImage: String? = nil,
        title: String? = nil,
        accessibilityLabel: String,
        width: CGFloat,
        height: CGFloat = 48,
        action: Selector?
    ) {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.image = systemImage.flatMap(UIImage.init(systemName:))
        configuration.title = title
        configuration.baseBackgroundColor = .secondarySystemFill
        configuration.baseForegroundColor = .label

        if systemImage != nil {
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: 19,
                weight: .regular
            )
        }

        if title != nil {
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var updatedAttributes = attributes
                updatedAttributes.font = .preferredFont(forTextStyle: .callout)
                return updatedAttributes
            }
        }

        button.configuration = configuration
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
        if let action {
            button.addTarget(self, action: action, for: .touchUpInside)
        }

        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: width),
            button.heightAnchor.constraint(equalToConstant: height),
        ])
    }

    private func configureNextKeyboardButton() {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "globe")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 26,
            weight: .regular
        )
        configuration.baseForegroundColor = .label

        nextKeyboardButton.configuration = configuration
        nextKeyboardButton.accessibilityLabel = "Next Keyboard"
        nextKeyboardButton.accessibilityIdentifier = "NextKeyboardButton"
        nextKeyboardButton.translatesAutoresizingMaskIntoConstraints = false
        nextKeyboardButton.addTarget(
            self,
            action: #selector(handleNextKeyboard(_:event:)),
            for: .allTouchEvents
        )
        view.addSubview(nextKeyboardButton)

        NSLayoutConstraint.activate([
            nextKeyboardButton.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: Layout.horizontalInset
            ),
            nextKeyboardButton.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -4),
            nextKeyboardButton.widthAnchor.constraint(equalToConstant: 48),
            nextKeyboardButton.heightAnchor.constraint(equalToConstant: 48),
        ])
    }

    private func configureStatusBanner() {
        var configuration = UIButton.Configuration.tinted()
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = .secondarySystemFill
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var updated = attributes
            updated.font = .preferredFont(forTextStyle: .caption1)
            return updated
        }

        statusBannerButton.configuration = configuration
        statusBannerButton.translatesAutoresizingMaskIntoConstraints = false
        statusBannerButton.isHidden = true
        statusBannerButton.addTarget(self, action: #selector(handleStatusBannerTap), for: .touchUpInside)
        view.addSubview(statusBannerButton)

        NSLayoutConstraint.activate([
            statusBannerButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            statusBannerButton.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            statusBannerButton.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 16
            ),
            statusBannerButton.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16
            ),
        ])
    }

    // MARK: - Coordinator Lifecycle

    private func startCoordinatorEvents() {
        guard eventsTask == nil else { return }
        let events = coordinator.events
        eventsTask = Task { @MainActor [weak self] in
            for await event in events {
                guard !Task.isCancelled else { break }
                self?.handle(event)
            }
        }
        coordinator.start()
    }

    private func handle(_ event: DictationCoordinatorEvent) {
        switch event {
        case .loading:
            break

        case .ready:
            if activeSessionId == nil, buttonState != .done, buttonState != .error {
                publishState(.idle)
            }

        case .starting(let sessionId):
            guard sessionId == activeSessionId else { return }
            hideStatusBanner()
            publishState(.starting)

        case .recording(let sessionId):
            guard sessionId == activeSessionId else { return }
            hideStatusBanner()
            publishState(.recording)

        case .transcribing(let sessionId), .rewriting(let sessionId):
            guard sessionId == activeSessionId else { return }
            publishState(.processing)

        case .partialTranscript:
            break

        case .completed(let sessionId, let text, _):
            guard sessionId == activeSessionId else { return }
            activeSessionId = nil
            latestVolume = 0
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                textDocumentProxy.insertText(trimmed)
                notificationFeedback.notificationOccurred(.success)
                showDoneConfirmation()
            } else {
                publishState(.idle)
            }

        case .failed(let sessionId, let message):
            if let sessionId, sessionId != activeSessionId {
                return
            }
            if activeSessionId != nil {
                activeSessionId = nil
                latestVolume = 0
                showErrorBanner(message: message, action: inferredAction(for: message))
            }
        }
    }

    // MARK: - Actions

    @objc private func handleActionPressDown() {
        guard buttonState != .processing else { return }
        UIView.animate(withDuration: 0.16, delay: 0, usingSpringWithDamping: 1.0, initialSpringVelocity: 0) {
            self.actionButton.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
        }
    }

    @objc private func handleActionPressUp() {
        UIView.animate(withDuration: 0.24, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.actionButton.transform = .identity
        }
    }

    @objc private func handleActionButton() {
        switch buttonState {
        case .idle, .done, .error:
            stopDoneResetTimer()
            stopErrorResetTimer()
            hideStatusBanner()
            beginDirectDictation()

        case .starting:
            cancelActiveDictation()

        case .recording:
            stopActiveDictation()

        case .processing:
            return
        }

        impactFeedback.impactOccurred()
        impactFeedback.prepare()
    }

    @objc private func handleStatusBannerTap() {
        guard let action = activeStatusAction else {
            hideStatusBanner()
            return
        }
        openContainingApp(url: action.url)
    }

    @objc private func handleNextKeyboard(_ sender: UIButton, event: UIEvent) {
        handleInputModeList(from: sender, with: event)
    }

    @objc private func handleDeleteDown() {
        textDocumentProxy.deleteBackward()
        deleteInitialTimer?.invalidate()
        deleteInitialTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            self?.beginDeleteRepeat()
        }
    }

    @objc private func handleDeleteUp() {
        stopDeleteRepeat()
    }

    private func beginDeleteRepeat() {
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.textDocumentProxy.deleteBackward()
        }
    }

    private func stopDeleteRepeat() {
        deleteInitialTimer?.invalidate()
        deleteInitialTimer = nil
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
    }

    @objc private func handleReturnButton() {
        textDocumentProxy.insertText("\n")
    }

    // MARK: - Direct In-Keyboard Dictation Flow

    private func beginDirectDictation() {
        guard hasFullAccess else {
            showErrorBanner(message: "Enable Allow Full Access in iOS Settings", action: nil)
            return
        }

        guard AVAudioApplication.shared.recordPermission == .granted else {
            showErrorBanner(message: "Tap to allow Microphone in Stet", action: .openStetSetup)
            return
        }

        speechSettingsStore.reloadFromDefaults()
        rewriteSettingsStore.reloadFromDefaults()

        let sessionId = UUID().uuidString
        activeSessionId = sessionId
        latestVolume = 0
        publishState(.starting)

        preflightTask?.cancel()
        preflightTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.preflightTask = nil }

            do {
                guard try await self.speechSettingsStore.installedTargetIfAvailable() != nil else {
                    guard self.activeSessionId == sessionId else { return }
                    self.activeSessionId = nil
                    self.showErrorBanner(
                        message: "Tap to download Speech Model in Stet",
                        action: .openStetSettings
                    )
                    return
                }
            } catch {
                guard self.activeSessionId == sessionId else { return }
                self.activeSessionId = nil
                self.showErrorBanner(message: error.localizedDescription, action: .openStetSettings)
                return
            }

            guard !Task.isCancelled, self.activeSessionId == sessionId else { return }

            if case .failed = self.coordinator.phase {
                self.coordinator.recoverAudioSession()
            }

            let isReady = await self.waitForCoordinatorIdle(timeoutSeconds: 6.0)
            guard !Task.isCancelled, self.activeSessionId == sessionId else { return }
            guard isReady else {
                self.activeSessionId = nil
                let message: String
                if case .failed(let failureMessage) = self.coordinator.phase {
                    message = failureMessage
                } else {
                    message = "Speech recognition is not ready. Try again."
                }
                self.showErrorBanner(message: message, action: self.inferredAction(for: message))
                return
            }

            self.coordinator.startRecording(sessionId: sessionId)
        }
    }

    private func stopActiveDictation() {
        guard let sessionId = activeSessionId else { return }
        publishState(.processing)
        coordinator.stopRecording(sessionId: sessionId)
    }

    private func cancelActiveDictation() {
        preflightTask?.cancel()
        preflightTask = nil
        if let sessionId = activeSessionId {
            activeSessionId = nil
            coordinator.cancelRecording(sessionId: sessionId)
        } else {
            webAudioCapture.stop()
        }
        latestVolume = 0
        publishState(.idle)
    }

    private func waitForCoordinatorIdle(timeoutSeconds: Double) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
        while !Task.isCancelled {
            switch coordinator.phase {
            case .idle:
                return true
            case .failed:
                return false
            case .inactive, .loading, .starting, .recording, .transcribing, .rewriting:
                if ContinuousClock.now >= deadline {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
        return false
    }

    // MARK: - UI State & Banners

    private func publishState(_ state: KeyboardButtonState) {
        guard buttonState != state else {
            updateThinkingOrb()
            return
        }
        buttonState = state
        updateActionButton()
    }

    private func updateActionButton() {
        actionButton.isEnabled = true
        actionButton.isUserInteractionEnabled = buttonState != .processing

        switch buttonState {
        case .idle:
            actionButton.accessibilityLabel = "Start Dictation"
            actionButton.accessibilityValue = nil
            latestVolume = 0

        case .starting:
            actionButton.accessibilityLabel = "Cancel Dictation"
            actionButton.accessibilityValue = "Starting"
            latestVolume = 0

        case .recording:
            actionButton.accessibilityLabel = "Stop Dictation"
            actionButton.accessibilityValue = "Recording"

        case .processing:
            actionButton.accessibilityLabel = "Processing Dictation"
            actionButton.accessibilityValue = "Thinking"

        case .done:
            actionButton.accessibilityLabel = "Dictation Complete"
            actionButton.accessibilityValue = "Done"
            latestVolume = 0

        case .error:
            actionButton.accessibilityLabel = "Retry Dictation"
            actionButton.accessibilityValue = "Error"
            latestVolume = 0
        }

        updateThinkingOrb()
    }

    private func updateThinkingOrb() {
        let orbMode: KeyboardThinkingOrbMode
        let orbLevel: Double?
        switch buttonState {
        case .idle:
            orbMode = .idle
            orbLevel = nil
        case .starting:
            orbMode = .searching
            orbLevel = nil
        case .recording:
            orbMode = .listening
            orbLevel = latestVolume
        case .processing:
            orbMode = .thinking
            orbLevel = nil
        case .done:
            orbMode = .done
            orbLevel = nil
        case .error:
            orbMode = .error
            orbLevel = nil
        }

        thinkingOrbView.configure(mode: orbMode, level: orbLevel, isActive: isVisible)
    }

    private func showDoneConfirmation() {
        stopDoneResetTimer()
        publishState(.done)
        doneResetTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            guard let self, self.buttonState == .done else { return }
            self.publishState(.idle)
        }
    }

    private func stopDoneResetTimer() {
        doneResetTimer?.invalidate()
        doneResetTimer = nil
    }

    private func showErrorBanner(message: String, action: KeyboardSetupAction?) {
        stopErrorResetTimer()
        activeStatusAction = action
        var configuration = statusBannerButton.configuration ?? .tinted()
        configuration.title = message
        configuration.image = action != nil ? UIImage(systemName: "arrow.up.forward.app") : nil
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 6
        statusBannerButton.configuration = configuration
        statusBannerButton.isHidden = false
        notificationFeedback.notificationOccurred(.error)
        publishState(.error)

        let autoHideDelay: TimeInterval = action == nil ? 3.5 : 8.0
        errorResetTimer = Timer.scheduledTimer(withTimeInterval: autoHideDelay, repeats: false) { [weak self] _ in
            guard let self, self.buttonState == .error else { return }
            self.hideStatusBanner()
            self.publishState(.idle)
        }
    }

    private func hideStatusBanner() {
        activeStatusAction = nil
        statusBannerButton.isHidden = true
    }

    private func stopErrorResetTimer() {
        errorResetTimer?.invalidate()
        errorResetTimer = nil
    }

    private func inferredAction(for message: String) -> KeyboardSetupAction? {
        let lower = message.lowercased()
        if lower.contains("microphone") || lower.contains("permission") {
            return .openStetSetup
        }
        if lower.contains("model") || lower.contains("language") {
            return .openStetSettings
        }
        return nil
    }

    private func openContainingApp(url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}
