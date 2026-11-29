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

    var isBusy: Bool {
        switch self {
        case .starting, .recording, .processing:
            true
        case .idle, .done, .error:
            false
        }
    }
}

private enum BottomUtilityMode: Equatable {
    case dismissKeyboard
    case undoLastDictation
}

private enum NativeKeycapKind {
    case glass
    case secondary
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
        static let keyboardHeight: CGFloat = 214
        static let topInset: CGFloat = 12
        static let horizontalInset: CGFloat = 10
        static let wingWidth: CGFloat = 108
        static let wingSpacing: CGFloat = 7
        static let wingKeyHeight: CGFloat = 44
        static let wingCornerRadius: CGFloat = 14
        static let actionDiameter: CGFloat = 112
        static let cancelWidth: CGFloat = 54
        static let cancelHeight: CGFloat = 44
        static let bottomRowHeight: CGFloat = 42
        static let bottomUtilityWidth: CGFloat = 50
        static let returnWidth: CGFloat = 86
        static let bottomSpacing: CGFloat = 7
        static let bottomInset: CGFloat = 6
        static let stageBottomSpacing: CGFloat = 8
    }

    private let wingStageGuide = UILayoutGuide()
    private let leftWingStack = UIStackView()
    private let rightWingStack = UIStackView()
    private var punctuationButtons: [UIButton] = []
    private var activePunctuation: [String] = []

    private let actionButton = UIButton(type: .custom)
    private let cancelButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)

    private let bottomRowStack = UIStackView()
    private let nextKeyboardButton = UIButton(type: .system)
    private let languageButton = UIButton(type: .system)
    private let bottomUtilityButton = UIButton(type: .system)
    private let spaceButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)

    private let statusBannerButton = UIButton(type: .system)
    private let partialTranscriptLabel = UILabel()
    private let thinkingOrbView = KeyboardThinkingOrbCanvasView()

    private let webAudioCapture = WebAudioCapture()
    private let speechSettingsStore = SpeechRecognitionSettingsStore()
    private let rewriteSettingsStore = RewriteSettingsStore()
    private lazy var engine: KeyboardHybridSpeechEngine = {
        let engine = KeyboardHybridSpeechEngine(
            settingsStore: speechSettingsStore,
            dictionary: AppGroupDictionaryReader(),
            audioCapture: webAudioCapture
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
    private var bottomUtilityMode: BottomUtilityMode?
    private var isVisible = false
    private var latestVolume: Double = 0
    private var activeSessionId: String?
    private var activeStatusAction: KeyboardSetupAction?
    private var undoTracker = KeyboardLastDictationUndoTracker()
    private var cursorTrackpad = KeyboardCursorTrackpad()
    private var spacePanGesture: UIPanGestureRecognizer?
    private var eventsTask: Task<Void, Never>?
    private var preflightTask: Task<Void, Never>?
    private var doneResetTimer: Timer?
    private var errorResetTimer: Timer?
    private var deleteInitialTimer: Timer?
    private var deleteRepeatTimer: Timer?

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let lightImpactFeedback = UIImpactFeedbackGenerator(style: .light)
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private let notificationFeedback = UINotificationFeedbackGenerator()

    override func viewDidLoad() {
        super.viewDidLoad()
        configureSurface()
        configureKeyboardHeight()
        configureBottomRow()
        configureWingStage()
        configureTopOverlays()
        webAudioCapture.attach(to: view)
        startCoordinatorEvents()
        updateLanguageUI()
        updateReturnKeyAppearance()
        updateActionButton()
        updateInteractiveControls(animated: false)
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
        updateLanguageUI()
        updateReturnKeyAppearance()
        updateActionButton()
        updateInteractiveControls(animated: false)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isVisible = true
        impactFeedback.prepare()
        lightImpactFeedback.prepare()
        selectionFeedback.prepare()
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
        setDeleteButtonHighlighted(false)
        resetSpaceTrackpad()
        hidePartialTranscript()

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
            updateInteractiveControls(animated: false)
        } else {
            updateThinkingOrb()
        }
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        updateReturnKeyAppearance()
        undoTracker.reconcile(documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput)
        updateBottomUtilityButton(animated: true)
    }

    deinit {
        eventsTask?.cancel()
        preflightTask?.cancel()
        webAudioCapture.teardown()
    }

    // MARK: - View Setup

    private func configureSurface() {
        // Keep the root input view transparent so controls sit directly on the native iOS 26 keyboard surface.
        inputView?.allowsSelfSizing = true
        view.backgroundColor = .clear
        view.isOpaque = false
    }

    private func configureKeyboardHeight() {
        let heightConstraint = view.heightAnchor.constraint(equalToConstant: Layout.keyboardHeight)
        heightConstraint.priority = UILayoutPriority(999)
        heightConstraint.isActive = true
    }

    private func configureBottomRow() {
        configureNextKeyboardButton()
        configureLanguageButton()
        configureBottomUtilityButton()
        configureSpaceButton()
        configureReturnButton()

        bottomRowStack.axis = .horizontal
        bottomRowStack.alignment = .fill
        bottomRowStack.distribution = .fill
        bottomRowStack.spacing = Layout.bottomSpacing
        bottomRowStack.translatesAutoresizingMaskIntoConstraints = false
        bottomRowStack.addArrangedSubview(nextKeyboardButton)
        bottomRowStack.addArrangedSubview(languageButton)
        bottomRowStack.addArrangedSubview(bottomUtilityButton)
        bottomRowStack.addArrangedSubview(spaceButton)
        bottomRowStack.addArrangedSubview(returnButton)
        view.addSubview(bottomRowStack)

        NSLayoutConstraint.activate([
            bottomRowStack.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: Layout.horizontalInset
            ),
            bottomRowStack.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -Layout.horizontalInset
            ),
            bottomRowStack.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -Layout.bottomInset
            ),
            bottomRowStack.heightAnchor.constraint(equalToConstant: Layout.bottomRowHeight),
        ])
    }

    private func configureWingStage() {
        view.addLayoutGuide(wingStageGuide)
        configureLeftWing()
        configureRightWing()
        configureActionButton()
        configureCancelButton()

        view.addSubview(leftWingStack)
        view.addSubview(rightWingStack)
        view.addSubview(actionButton)
        view.addSubview(cancelButton)

        NSLayoutConstraint.activate([
            wingStageGuide.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor,
                constant: Layout.topInset
            ),
            wingStageGuide.bottomAnchor.constraint(
                equalTo: bottomRowStack.topAnchor,
                constant: -Layout.stageBottomSpacing
            ),
            wingStageGuide.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: Layout.horizontalInset
            ),
            wingStageGuide.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -Layout.horizontalInset
            ),

            leftWingStack.leadingAnchor.constraint(equalTo: wingStageGuide.leadingAnchor),
            leftWingStack.centerYAnchor.constraint(equalTo: wingStageGuide.centerYAnchor),
            leftWingStack.widthAnchor.constraint(equalToConstant: Layout.wingWidth),

            rightWingStack.trailingAnchor.constraint(equalTo: wingStageGuide.trailingAnchor),
            rightWingStack.centerYAnchor.constraint(equalTo: wingStageGuide.centerYAnchor),
            rightWingStack.widthAnchor.constraint(equalToConstant: Layout.wingWidth),

            actionButton.centerXAnchor.constraint(equalTo: wingStageGuide.centerXAnchor),
            actionButton.centerYAnchor.constraint(equalTo: wingStageGuide.centerYAnchor),

            cancelButton.centerXAnchor.constraint(equalTo: leftWingStack.centerXAnchor),
            cancelButton.centerYAnchor.constraint(equalTo: actionButton.centerYAnchor),
        ])
    }

    private func configureLeftWing() {
        leftWingStack.axis = .vertical
        leftWingStack.alignment = .fill
        leftWingStack.distribution = .fillEqually
        leftWingStack.spacing = Layout.wingSpacing
        leftWingStack.translatesAutoresizingMaskIntoConstraints = false

        let symbols = KeyboardWingKeys.leftSymbols
        let topRow = makeWingRow([
            makeLeftSymbolButton(index: 0, symbol: symbols[0]),
            makeLeftSymbolButton(index: 1, symbol: symbols[1]),
        ])
        let bottomRow = makeWingRow([
            makeLeftSymbolButton(index: 2, symbol: symbols[2]),
            makeLeftSymbolButton(index: 3, symbol: symbols[3]),
        ])
        leftWingStack.addArrangedSubview(topRow)
        leftWingStack.addArrangedSubview(bottomRow)
    }

    private func configureRightWing() {
        rightWingStack.axis = .vertical
        rightWingStack.alignment = .fill
        rightWingStack.distribution = .fillEqually
        rightWingStack.spacing = Layout.wingSpacing
        rightWingStack.translatesAutoresizingMaskIntoConstraints = false

        configureDeleteButton()

        let initialPunctuation = KeyboardWingKeys.rightPunctuation(for: speechSettingsStore.selectedLanguage)
        activePunctuation = initialPunctuation

        let firstPunct = makePunctuationButton(index: 0, symbol: initialPunctuation[0])
        let secondPunct = makePunctuationButton(index: 1, symbol: initialPunctuation[1])
        let thirdPunct = makePunctuationButton(index: 2, symbol: initialPunctuation[2])
        punctuationButtons = [firstPunct, secondPunct, thirdPunct]

        // Top-right corner is reserved for the native delete key.
        let topRow = makeWingRow([firstPunct, deleteButton])
        let bottomRow = makeWingRow([secondPunct, thirdPunct])
        rightWingStack.addArrangedSubview(topRow)
        rightWingStack.addArrangedSubview(bottomRow)
    }

    private func makeWingRow(_ buttons: [UIButton]) -> UIStackView {
        let row = UIStackView(arrangedSubviews: buttons)
        row.axis = .horizontal
        row.alignment = .fill
        row.distribution = .fillEqually
        row.spacing = Layout.wingSpacing
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: Layout.wingKeyHeight).isActive = true
        return row
    }

    private func makeLeftSymbolButton(index: Int, symbol: String) -> UIButton {
        let button = UIButton(type: .system)
        configureNativeKeyButton(
            button,
            kind: .glass,
            title: symbol,
            font: .systemFont(ofSize: 19, weight: .regular),
            cornerRadius: Layout.wingCornerRadius,
            accessibilityLabel: KeyboardWingKeys.accessibilityLabel(for: symbol),
            width: nil,
            height: Layout.wingKeyHeight,
            action: #selector(handleLeftSymbolButton(_:))
        )
        button.tag = index
        button.accessibilityIdentifier = "LeftSymbolButton_\(index)"
        return button
    }

    private func makePunctuationButton(index: Int, symbol: String) -> UIButton {
        let button = UIButton(type: .system)
        configureNativeKeyButton(
            button,
            kind: .glass,
            title: symbol,
            font: .systemFont(ofSize: 19, weight: .regular),
            cornerRadius: Layout.wingCornerRadius,
            accessibilityLabel: KeyboardWingKeys.accessibilityLabel(for: symbol),
            width: nil,
            height: Layout.wingKeyHeight,
            action: #selector(handlePunctuationButton(_:))
        )
        button.tag = index
        button.accessibilityIdentifier = "PunctuationButton_\(index)"
        return button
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

    private func configureCancelButton() {
        configureNativeKeyButton(
            cancelButton,
            kind: .glass,
            systemImage: "xmark",
            cornerRadius: nil,
            accessibilityLabel: "Cancel Dictation",
            width: Layout.cancelWidth,
            height: Layout.cancelHeight,
            action: #selector(handleCancelButton)
        )
        cancelButton.accessibilityIdentifier = "CancelDictationButton"
        cancelButton.alpha = 0
        cancelButton.isUserInteractionEnabled = false
    }

    private func configureDeleteButton() {
        configureNativeKeyButton(
            deleteButton,
            kind: .secondary,
            systemImage: "delete.left",
            symbolPointSize: 18,
            cornerRadius: Layout.wingCornerRadius,
            accessibilityLabel: "Delete",
            width: nil,
            height: Layout.wingKeyHeight,
            action: nil
        )
        deleteButton.accessibilityIdentifier = "DeleteButton"
        deleteButton.addTarget(self, action: #selector(handleDeleteDown), for: .touchDown)
        deleteButton.addTarget(
            self,
            action: #selector(handleDeleteUp),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
    }

    private func configureNextKeyboardButton() {
        configureNativeKeyButton(
            nextKeyboardButton,
            kind: .secondary,
            systemImage: "globe",
            cornerRadius: nil,
            accessibilityLabel: "Next Keyboard",
            width: Layout.bottomRowHeight,
            height: Layout.bottomRowHeight,
            action: nil
        )
        nextKeyboardButton.accessibilityIdentifier = "NextKeyboardButton"
        nextKeyboardButton.addTarget(
            self,
            action: #selector(handleNextKeyboard(_:event:)),
            for: .allTouchEvents
        )
    }

    private func configureLanguageButton() {
        configureNativeKeyButton(
            languageButton,
            kind: .secondary,
            title: KeyboardLanguageSwitch.shortBadge(for: speechSettingsStore.selectedLanguage),
            font: .systemFont(ofSize: 15, weight: .regular),
            cornerRadius: nil,
            accessibilityLabel: "Switch Dictation Language",
            width: Layout.bottomUtilityWidth,
            height: Layout.bottomRowHeight,
            action: #selector(handleLanguageButton)
        )
        languageButton.accessibilityIdentifier = "LanguageSwitchButton"
    }

    private func configureBottomUtilityButton() {
        configureNativeKeyButton(
            bottomUtilityButton,
            kind: .secondary,
            systemImage: "keyboard.chevron.compact.down",
            cornerRadius: nil,
            accessibilityLabel: "Dismiss Keyboard",
            width: Layout.bottomUtilityWidth,
            height: Layout.bottomRowHeight,
            action: #selector(handleBottomUtilityButton)
        )
        bottomUtilityButton.accessibilityIdentifier = "DismissKeyboardButton"
    }

    private func configureSpaceButton() {
        configureNativeKeyButton(
            spaceButton,
            kind: .glass,
            title: "space",
            font: .preferredFont(forTextStyle: .callout),
            cornerRadius: nil,
            accessibilityLabel: "Space",
            width: nil,
            height: Layout.bottomRowHeight,
            action: #selector(handleSpaceButton)
        )
        spaceButton.accessibilityIdentifier = "SpaceButton"
        spaceButton.accessibilityHint = "Swipe left or right to move the cursor"
        spaceButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spaceButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSpacePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        spaceButton.addGestureRecognizer(pan)
        spacePanGesture = pan
    }

    private func configureReturnButton() {
        configureNativeKeyButton(
            returnButton,
            kind: .secondary,
            title: "return",
            font: .preferredFont(forTextStyle: .callout),
            cornerRadius: nil,
            accessibilityLabel: "Return",
            width: Layout.returnWidth,
            height: Layout.bottomRowHeight,
            action: #selector(handleReturnButton)
        )
        returnButton.accessibilityIdentifier = "ReturnButton"
    }

    private func configureNativeKeyButton(
        _ button: UIButton,
        kind: NativeKeycapKind,
        systemImage: String? = nil,
        symbolPointSize: CGFloat = 17,
        title: String? = nil,
        font: UIFont? = nil,
        cornerRadius: CGFloat?,
        accessibilityLabel: String,
        width: CGFloat?,
        height: CGFloat,
        action: Selector?
    ) {
        var configuration = makeNativeConfiguration(kind: kind, cornerRadius: cornerRadius)
        configuration.image = systemImage.flatMap(UIImage.init(systemName:))
        configuration.title = title
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4)

        if systemImage != nil {
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: symbolPointSize,
                weight: .regular
            )
        }

        if let font {
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var updatedAttributes = attributes
                updatedAttributes.font = font
                return updatedAttributes
            }
        }

        button.configuration = configuration
        button.accessibilityLabel = accessibilityLabel
        button.translatesAutoresizingMaskIntoConstraints = false
        if let action {
            button.addTarget(self, action: action, for: .touchUpInside)
        }

        var constraints = [button.heightAnchor.constraint(equalToConstant: height)]
        if let width {
            constraints.append(button.widthAnchor.constraint(equalToConstant: width))
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func makeNativeConfiguration(kind: NativeKeycapKind, cornerRadius: CGFloat?) -> UIButton.Configuration {
        var configuration: UIButton.Configuration
        switch kind {
        case .glass:
            configuration = .glass()
        case .secondary:
            configuration = .gray()
        }

        if let cornerRadius {
            configuration.cornerStyle = .fixed
            configuration.background.cornerRadius = cornerRadius
        } else {
            configuration.cornerStyle = .capsule
        }
        return configuration
    }

    private func configureTopOverlays() {
        var configuration = UIButton.Configuration.glass()
        configuration.cornerStyle = .capsule
        configuration.baseForegroundColor = .label
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 14)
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

        partialTranscriptLabel.translatesAutoresizingMaskIntoConstraints = false
        partialTranscriptLabel.font = .preferredFont(forTextStyle: .footnote)
        partialTranscriptLabel.textColor = .secondaryLabel
        partialTranscriptLabel.textAlignment = .center
        partialTranscriptLabel.lineBreakMode = .byTruncatingHead
        partialTranscriptLabel.numberOfLines = 1
        partialTranscriptLabel.alpha = 0
        partialTranscriptLabel.isUserInteractionEnabled = false
        view.addSubview(partialTranscriptLabel)

        NSLayoutConstraint.activate([
            statusBannerButton.topAnchor.constraint(
                equalTo: view.topAnchor,
                constant: 4
            ),
            statusBannerButton.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            statusBannerButton.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 24
            ),
            statusBannerButton.trailingAnchor.constraint(
                lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -24
            ),

            partialTranscriptLabel.topAnchor.constraint(
                equalTo: view.topAnchor,
                constant: 4
            ),
            partialTranscriptLabel.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 28
            ),
            partialTranscriptLabel.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -28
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
            hidePartialTranscript()
            publishState(.starting)

        case .recording(let sessionId):
            guard sessionId == activeSessionId else { return }
            hideStatusBanner()
            publishState(.recording)

        case .transcribing(let sessionId), .rewriting(let sessionId):
            guard sessionId == activeSessionId else { return }
            hidePartialTranscript()
            publishState(.processing)

        case .partialTranscript(let sessionId, let text):
            guard sessionId == activeSessionId, buttonState == .recording else { return }
            updatePartialTranscript(text)

        case .completed(let sessionId, let text, _):
            guard sessionId == activeSessionId else { return }
            activeSessionId = nil
            latestVolume = 0
            hidePartialTranscript()
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            KeyboardDiagnosticLog.record("kbd_completed session=\(sessionId.prefix(8)) chars=\(trimmed.count)")
            if !trimmed.isEmpty {
                textDocumentProxy.insertText(trimmed)
                undoTracker.recordInsertion(trimmed)
                notificationFeedback.notificationOccurred(.success)
                showDoneConfirmation()
            } else {
                publishState(.idle)
            }

        case .failed(let sessionId, let message):
            KeyboardDiagnosticLog.record(
                "kbd_failed session=\(sessionId?.prefix(8) ?? "none") message=\(message)"
            )
            if let sessionId, sessionId != activeSessionId {
                return
            }
            if activeSessionId != nil {
                activeSessionId = nil
                latestVolume = 0
                hidePartialTranscript()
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
            undoTracker.invalidate()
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

    @objc private func handleCancelButton() {
        cancelActiveDictation()
        lightImpactFeedback.impactOccurred()
        lightImpactFeedback.prepare()
    }

    @objc private func handleLeftSymbolButton(_ sender: UIButton) {
        let symbols = KeyboardWingKeys.leftSymbols
        guard symbols.indices.contains(sender.tag) else { return }
        insertSymbol(symbols[sender.tag])
    }

    @objc private func handlePunctuationButton(_ sender: UIButton) {
        guard activePunctuation.indices.contains(sender.tag) else { return }
        insertSymbol(activePunctuation[sender.tag])
    }

    private func insertSymbol(_ symbol: String) {
        undoTracker.invalidate()
        textDocumentProxy.insertText(symbol)
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        updateBottomUtilityButton(animated: true)
    }

    @objc private func handleLanguageButton() {
        speechSettingsStore.selectedLanguage = KeyboardLanguageSwitch.nextLanguage(
            after: speechSettingsStore.selectedLanguage
        )
        updateLanguageUI()
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
    }

    @objc private func handleBottomUtilityButton() {
        guard let mode = bottomUtilityMode else { return }
        switch mode {
        case .dismissKeyboard:
            dismissKeyboard()

        case .undoLastDictation:
            let deleteCount = undoTracker.consumeUndoDeleteCount(
                documentContextBeforeInput: textDocumentProxy.documentContextBeforeInput
            )
            guard deleteCount > 0 else {
                updateBottomUtilityButton(animated: true)
                return
            }
            for _ in 0..<deleteCount {
                textDocumentProxy.deleteBackward()
            }
            lightImpactFeedback.impactOccurred()
            lightImpactFeedback.prepare()
            updateBottomUtilityButton(animated: true)
        }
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
        setDeleteButtonHighlighted(true)
        performSingleDelete()
        deleteInitialTimer?.invalidate()
        deleteInitialTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            self?.beginDeleteRepeat()
        }
    }

    @objc private func handleDeleteUp() {
        stopDeleteRepeat()
        setDeleteButtonHighlighted(false)
    }

    private func setDeleteButtonHighlighted(_ isHighlighted: Bool) {
        let symbolName = isHighlighted ? "delete.left.fill" : "delete.left"
        var configuration =
            deleteButton.configuration
            ?? makeNativeConfiguration(
                kind: .secondary,
                cornerRadius: Layout.wingCornerRadius
            )
        configuration.image = UIImage(systemName: symbolName)
        deleteButton.configuration = configuration
    }

    private func performSingleDelete() {
        textDocumentProxy.deleteBackward()
        undoTracker.handleManualBackwardDelete()
        updateBottomUtilityButton(animated: true)
    }

    private func beginDeleteRepeat() {
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            self?.performSingleDelete()
        }
    }

    private func stopDeleteRepeat() {
        deleteInitialTimer?.invalidate()
        deleteInitialTimer = nil
        deleteRepeatTimer?.invalidate()
        deleteRepeatTimer = nil
    }

    @objc private func handleSpaceButton() {
        undoTracker.invalidate()
        textDocumentProxy.insertText(" ")
        selectionFeedback.selectionChanged()
        selectionFeedback.prepare()
        updateBottomUtilityButton(animated: true)
    }

    @objc private func handleSpacePan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            cursorTrackpad.reset()
            selectionFeedback.prepare()

        case .changed:
            let wasActive = cursorTrackpad.isActive
            let delta = cursorTrackpad.update(translationX: gesture.translation(in: spaceButton).x)
            if !wasActive && cursorTrackpad.isActive {
                undoTracker.invalidate()
                updateSpaceButtonTrackpadAppearance(isTracking: true)
                updateBottomUtilityButton(animated: true)
            }
            if delta != 0 {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: delta)
                selectionFeedback.selectionChanged()
                selectionFeedback.prepare()
            }

        case .ended, .cancelled, .failed:
            resetSpaceTrackpad()

        default:
            break
        }
    }

    private func resetSpaceTrackpad() {
        let wasActive = cursorTrackpad.isActive
        cursorTrackpad.reset()
        if wasActive {
            updateSpaceButtonTrackpadAppearance(isTracking: false)
        }
    }

    @objc private func handleReturnButton() {
        undoTracker.invalidate()
        textDocumentProxy.insertText("\n")
        lightImpactFeedback.impactOccurred()
        lightImpactFeedback.prepare()
        updateBottomUtilityButton(animated: true)
    }

    // MARK: - Direct In-Keyboard Dictation Flow

    private func beginDirectDictation() {
        KeyboardDiagnosticLog.record(
            "kbd_tap_start full_access=\(hasFullAccess) mic_perm=\(AVAudioApplication.shared.recordPermission.rawValue)"
        )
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
                KeyboardDiagnosticLog.record("kbd_preflight_not_ready message=\(message)")
                self.showErrorBanner(message: message, action: self.inferredAction(for: message))
                return
            }

            self.coordinator.startRecording(sessionId: sessionId)
        }
    }

    private func stopActiveDictation() {
        guard let sessionId = activeSessionId else { return }
        hidePartialTranscript()
        publishState(.processing)
        coordinator.stopRecording(sessionId: sessionId)
    }

    private func cancelActiveDictation() {
        preflightTask?.cancel()
        preflightTask = nil
        hidePartialTranscript()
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

    // MARK: - UI State & Overlays

    private func publishState(_ state: KeyboardButtonState) {
        guard buttonState != state else {
            updateThinkingOrb()
            updateInteractiveControls(animated: true)
            return
        }
        buttonState = state
        updateActionButton()
        updateInteractiveControls(animated: true)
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

    private func updateInteractiveControls(animated: Bool) {
        updateBottomUtilityButton(animated: animated)

        let editingEnabled = !buttonState.isBusy
        let showCancel = buttonState == .starting || buttonState == .recording
        if !editingEnabled {
            stopDeleteRepeat()
            setDeleteButtonHighlighted(false)
            resetSpaceTrackpad()
        }

        leftWingStack.isUserInteractionEnabled = editingEnabled
        rightWingStack.isUserInteractionEnabled = editingEnabled
        languageButton.isUserInteractionEnabled = editingEnabled
        bottomUtilityButton.isUserInteractionEnabled = editingEnabled
        spaceButton.isUserInteractionEnabled = editingEnabled
        returnButton.isUserInteractionEnabled = editingEnabled
        spacePanGesture?.isEnabled = editingEnabled
        cancelButton.isUserInteractionEnabled = showCancel

        let wingAlpha: CGFloat = editingEnabled ? 1.0 : 0.0
        let bottomAlpha: CGFloat = editingEnabled ? 1.0 : 0.36
        let cancelAlpha: CGFloat = showCancel ? 1.0 : 0.0

        let apply = {
            self.leftWingStack.alpha = wingAlpha
            self.rightWingStack.alpha = wingAlpha
            self.cancelButton.alpha = cancelAlpha
            self.languageButton.alpha = bottomAlpha
            self.bottomUtilityButton.alpha = bottomAlpha
            self.spaceButton.alpha = bottomAlpha
            self.returnButton.alpha = bottomAlpha
        }

        if animated {
            UIView.animate(
                withDuration: 0.18,
                delay: 0,
                options: [.beginFromCurrentState, .curveEaseOut],
                animations: apply
            )
        } else {
            apply()
        }
    }

    private func updateLanguageUI() {
        let language = speechSettingsStore.selectedLanguage
        let badge = KeyboardLanguageSwitch.shortBadge(for: language)
        var languageConfig =
            languageButton.configuration ?? makeNativeConfiguration(kind: .secondary, cornerRadius: nil)
        languageConfig.title = badge
        languageButton.configuration = languageConfig
        languageButton.accessibilityLabel = "Dictation Language: \(language.shortLabel)"

        let punctuation = KeyboardWingKeys.rightPunctuation(for: language)
        guard punctuation != activePunctuation else { return }
        activePunctuation = punctuation

        for (index, button) in punctuationButtons.enumerated() where punctuation.indices.contains(index) {
            let symbol = punctuation[index]
            var configuration =
                button.configuration
                ?? makeNativeConfiguration(
                    kind: .glass,
                    cornerRadius: Layout.wingCornerRadius
                )
            configuration.title = symbol
            button.configuration = configuration
            button.accessibilityLabel = KeyboardWingKeys.accessibilityLabel(for: symbol)
        }
    }

    private func updateBottomUtilityButton(animated: Bool) {
        let nextMode: BottomUtilityMode = undoTracker.canUndo ? .undoLastDictation : .dismissKeyboard
        guard bottomUtilityMode != nextMode else { return }
        bottomUtilityMode = nextMode

        var configuration: UIButton.Configuration
        switch nextMode {
        case .dismissKeyboard:
            configuration = makeNativeConfiguration(kind: .secondary, cornerRadius: nil)
            configuration.image = UIImage(systemName: "keyboard.chevron.compact.down")
            bottomUtilityButton.accessibilityLabel = "Dismiss Keyboard"
            bottomUtilityButton.accessibilityIdentifier = "DismissKeyboardButton"

        case .undoLastDictation:
            configuration = makeNativeConfiguration(kind: .glass, cornerRadius: nil)
            configuration.image = UIImage(systemName: "arrow.uturn.backward")
            bottomUtilityButton.accessibilityLabel = "Undo Last Dictation"
            bottomUtilityButton.accessibilityIdentifier = "UndoDictationButton"
        }

        configuration.baseForegroundColor = .label
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 17,
            weight: .regular
        )

        let apply = {
            self.bottomUtilityButton.configuration = configuration
        }
        if animated {
            UIView.transition(
                with: bottomUtilityButton,
                duration: 0.16,
                options: .transitionCrossDissolve,
                animations: apply
            )
        } else {
            apply()
        }
    }

    private func updateReturnKeyAppearance() {
        let title = KeyboardReturnKeyPresentation.title(for: textDocumentProxy.returnKeyType)
        guard returnButton.configuration?.title != title else { return }
        var configuration = returnButton.configuration ?? makeNativeConfiguration(kind: .secondary, cornerRadius: nil)
        configuration.title = title
        returnButton.configuration = configuration
        returnButton.accessibilityLabel = title.capitalized
    }

    private func updateSpaceButtonTrackpadAppearance(isTracking: Bool) {
        var configuration = spaceButton.configuration ?? makeNativeConfiguration(kind: .glass, cornerRadius: nil)
        configuration.title = isTracking ? "◀  ▶" : "space"
        spaceButton.configuration = configuration
    }

    private func updatePartialTranscript(_ text: String) {
        guard statusBannerButton.isHidden else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            hidePartialTranscript()
            return
        }
        partialTranscriptLabel.text = trimmed
        guard partialTranscriptLabel.alpha < 1 else { return }
        UIView.animate(withDuration: 0.16, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
            self.partialTranscriptLabel.alpha = 1
        }
    }

    private func hidePartialTranscript() {
        guard partialTranscriptLabel.alpha > 0 || partialTranscriptLabel.text != nil else { return }
        UIView.animate(
            withDuration: 0.14,
            delay: 0,
            options: [.beginFromCurrentState, .curveEaseOut],
            animations: {
                self.partialTranscriptLabel.alpha = 0
            },
            completion: { [weak self] _ in
                guard let self, self.partialTranscriptLabel.alpha == 0 else { return }
                self.partialTranscriptLabel.text = nil
            }
        )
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
        hidePartialTranscript()
        activeStatusAction = action
        var configuration = statusBannerButton.configuration ?? .glass()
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
        if lower.contains("microphone") || lower.contains("permission") || lower.contains("allow speech") {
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
