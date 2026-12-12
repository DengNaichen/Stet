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

private struct KeySpec {
    let button: UIButton
    let id: String
    let label: String
    var title: String?
    var image: String?
    var font: UIFont?
    var pointSize: CGFloat = 17
    var glass = false
    var corner: CGFloat?
    var width: CGFloat?
    var height: CGFloat = KeyboardViewController.Layout.bottomRowHeight
    var action: Selector?
    var events: UIControl.Event = .touchUpInside
}

private extension UIButton {
    func applyKeycap(_ spec: KeySpec, target: AnyObject) {
        var cap: UIButton.Configuration = spec.glass ? .glass() : .gray()
        cap.cornerStyle = spec.corner == nil ? .capsule : .fixed
        if let corner = spec.corner { cap.background.cornerRadius = corner }
        cap.baseForegroundColor = .label
        cap.contentInsets = .init(top: 0, leading: 4, bottom: 0, trailing: 4)
        cap.title = spec.title
        if let image = spec.image {
            cap.image = UIImage(systemName: image)
            cap.preferredSymbolConfigurationForImage = .init(pointSize: spec.pointSize, weight: .regular)
        }
        if let font = spec.font {
            cap.titleTextAttributesTransformer = .init { attributes in
                var updated = attributes
                updated.font = font
                return updated
            }
        }
        configuration = cap
        accessibilityIdentifier = spec.id
        accessibilityLabel = spec.label
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: spec.height).isActive = true
        if let width = spec.width { widthAnchor.constraint(equalToConstant: width).isActive = true }
        if let action = spec.action { addTarget(target, action: action, for: spec.events) }
    }

    func applyKeycap(_ update: (inout UIButton.Configuration) -> Void) {
        guard var cap = configuration else { return }
        update(&cap)
        configuration = cap
    }
}

@MainActor
private final class KeyboardDeleteRepeater {
    private var timer: Timer?

    func start(_ delete: @escaping @MainActor () -> Void) {
        stop()
        delete()
        // Initial hold plus the first repeat interval, matching the native key cadence.
        let timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { _ in
            MainActor.assumeIsolated { delete() }
        }
        timer.fireDate = Date(timeIntervalSinceNow: 0.35 + 0.06)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}

private final class KeyboardBannerView: UIButton {
    private(set) var action: KeyboardSetupAction?

    func configure() {
        var cap = UIButton.Configuration.glass()
        cap.cornerStyle = .capsule
        cap.baseForegroundColor = .label
        cap.contentInsets = .init(top: 5, leading: 14, bottom: 5, trailing: 14)
        cap.titleTextAttributesTransformer = .init { attributes in
            var updated = attributes
            updated.font = .preferredFont(forTextStyle: .caption1)
            return updated
        }
        cap.imagePlacement = .trailing
        cap.imagePadding = 6
        configuration = cap
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
    }

    func show(_ message: String, action: KeyboardSetupAction?) {
        self.action = action
        applyKeycap {
            $0.title = message
            $0.image = action == nil ? nil : UIImage(systemName: "arrow.up.forward.app")
        }
        isHidden = false
    }

    func hide() {
        action = nil
        isHidden = true
    }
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
    fileprivate enum Layout {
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

    private let banner = KeyboardBannerView(type: .system)
    private let partialTranscriptLabel = UILabel()
    private let thinkingOrbView = KeyboardThinkingOrbCanvasView()

    private let webAudioCapture = WebAudioCapture()
    private let speechSettingsStore = SpeechRecognitionSettingsStore()
    private let rewriteSettingsStore = StetMobileAppGroup.makeRewriteSettings()
    private let dictionary = DictionaryModel.appGroupReader()
    private lazy var engine: SwitchingSpeechEngine = {
        let engine = SwitchingSpeechEngine(
            settingsStore: speechSettingsStore,
            dictionary: dictionary,
            audioCapture: webAudioCapture,
            legacyEngine: LegacySFSpeechDictationEngine(dictionary: dictionary)
        )
        engine.onVolumeUpdate = { [weak self] level in
            guard let self, self.buttonState == .recording else { return }
            self.latestVolume = Double(level)
            self.updateThinkingOrb()
        }
        return engine
    }()

    private lazy var coordinator: DictationSessionCoordinator = DictationSessionCoordinator(
        engine: engine,
        permissionProvider: ExistingMicrophonePermissionProvider(),
        postProcessor: SettingsTranscriptPostProcessor(
            settingsStore: rewriteSettingsStore,
            dictionary: dictionary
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
    private var undoTracker = KeyboardLastDictationUndoTracker()
    private var cursorTrackpad = KeyboardCursorTrackpad()
    private var spacePanGesture: UIPanGestureRecognizer?
    private var eventsTask: Task<Void, Never>?
    private var preflightTask: Task<Void, Never>?
    private var resetTimer: Timer?
    private let deleteRepeater = KeyboardDeleteRepeater()

    private let impactFeedback = UIImpactFeedbackGenerator(style: .medium)
    private let lightImpactFeedback = UIImpactFeedbackGenerator(style: .light)
    private let selectionFeedback = UISelectionFeedbackGenerator()
    private let notificationFeedback = UINotificationFeedbackGenerator()

    override func viewDidLoad() {
        super.viewDidLoad()
        configureSurface()
        configureKeyboardHeight()
        configureKeys()
        configureBottomRow()
        configureWingStage()
        configureTopOverlays()
        webAudioCapture.attach(to: view)
        startCoordinatorEvents()
        refreshControls()
    }

    private func refreshControls() {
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
        webAudioCapture.attach(to: view)
        refreshControls()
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
        resetTimer?.invalidate()
        handleDeleteUp()
        resetSpaceTrackpad()
        hidePartialTranscript()

        if let sessionId = activeSessionId {
            activeSessionId = nil
            coordinator.cancelRecording(sessionId: sessionId)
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
        Task { @MainActor [webAudioCapture] in
            webAudioCapture.teardown()
        }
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
        configureWings()
        configureActionButton()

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

    private func configureWings() {
        for stack in [leftWingStack, rightWingStack] {
            stack.axis = .vertical
            stack.distribution = .fillEqually
            stack.spacing = Layout.wingSpacing
            stack.translatesAutoresizingMaskIntoConstraints = false
        }
        let left = symbolKeys(KeyboardWingKeys.leftSymbols, prefix: "LeftSymbolButton")
        activePunctuation = KeyboardWingKeys.rightPunctuation(for: speechSettingsStore.selectedLanguage)
        punctuationButtons = symbolKeys(activePunctuation, prefix: "PunctuationButton")
        leftWingStack.addArrangedSubview(makeWingRow([left[0], left[1]]))
        leftWingStack.addArrangedSubview(makeWingRow([left[2], left[3]]))
        rightWingStack.addArrangedSubview(makeWingRow([punctuationButtons[0], deleteButton]))
        rightWingStack.addArrangedSubview(makeWingRow([punctuationButtons[1], punctuationButtons[2]]))
    }

    private func symbolKeys(_ symbols: [String], prefix: String) -> [UIButton] {
        symbols.enumerated().map { index, symbol in
            let button = UIButton(type: .system)
            let spec = KeySpec(
                button: button, id: "\(prefix)_\(index)",
                label: KeyboardWingKeys.accessibilityLabel(for: symbol), title: symbol, font: .systemFont(ofSize: 19),
                glass: true, corner: Layout.wingCornerRadius, height: Layout.wingKeyHeight,
                action: #selector(handleSymbol(_:)))
            button.applyKeycap(spec, target: self)
            return button
        }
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

    private func configureKeys() {
        let callout = UIFont.preferredFont(forTextStyle: .callout)
        let keys: [KeySpec] = [
            .init(
                button: cancelButton, id: "CancelDictationButton", label: "Cancel Dictation",
                image: "xmark", glass: true, width: Layout.cancelWidth, height: Layout.cancelHeight,
                action: #selector(handleCancelButton)),
            .init(
                button: deleteButton, id: "DeleteButton", label: "Delete", image: "delete.left",
                pointSize: 18, corner: Layout.wingCornerRadius, height: Layout.wingKeyHeight,
                action: #selector(handleDeleteDown), events: .touchDown),
            .init(
                button: nextKeyboardButton, id: "NextKeyboardButton", label: "Next Keyboard",
                image: "globe", width: Layout.bottomRowHeight,
                action: #selector(handleNextKeyboard(_:event:)), events: .allTouchEvents),
            .init(
                button: languageButton, id: "LanguageSwitchButton", label: "Switch Dictation Language",
                font: .systemFont(ofSize: 15), width: Layout.bottomUtilityWidth, action: #selector(handleLanguageButton)
            ),
            .init(
                button: bottomUtilityButton, id: "DismissKeyboardButton", label: "Dismiss Keyboard",
                image: "keyboard.chevron.compact.down", width: Layout.bottomUtilityWidth,
                action: #selector(handleBottomUtilityButton)),
            .init(
                button: spaceButton, id: "SpaceButton", label: "Space", title: "space",
                font: callout, glass: true, action: #selector(handleSpaceButton)),
            .init(
                button: returnButton, id: "ReturnButton", label: "Return", title: "return",
                font: callout, width: Layout.returnWidth, action: #selector(handleReturnButton)),
        ]
        for key in keys { key.button.applyKeycap(key, target: self) }
        cancelButton.alpha = 0
        cancelButton.isUserInteractionEnabled = false
        deleteButton.addTarget(
            self, action: #selector(handleDeleteUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        spaceButton.accessibilityHint = "Swipe left or right to move the cursor"
        spaceButton.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spaceButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleSpacePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        spaceButton.addGestureRecognizer(pan)
        spacePanGesture = pan
    }

    private func configureTopOverlays() {
        banner.configure()
        banner.addTarget(self, action: #selector(handleStatusBannerTap), for: .touchUpInside)
        view.addSubview(banner)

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
            banner.topAnchor.constraint(
                equalTo: view.topAnchor,
                constant: 4
            ),
            banner.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            banner.leadingAnchor.constraint(
                greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 24
            ),
            banner.trailingAnchor.constraint(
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
            if preflightTask != nil, let sessionId = activeSessionId, coordinator.phase == .idle {
                preflightTask?.cancel()
                preflightTask = nil
                coordinator.startRecording(sessionId: sessionId)
                return
            }
            if activeSessionId == nil, buttonState != .done, buttonState != .error {
                publishState(.idle)
            }

        case .starting(let sessionId):
            guard sessionId == activeSessionId else { return }
            banner.hide()
            hidePartialTranscript()
            publishState(.starting)

        case .recording(let sessionId):
            guard sessionId == activeSessionId else { return }
            banner.hide()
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
            if let sessionId, sessionId != activeSessionId { return }
            if sessionId == nil, coordinator.phase != .failed(message: message) { return }
            if activeSessionId != nil {
                preflightTask?.cancel()
                preflightTask = nil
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
            resetTimer?.invalidate()
            banner.hide()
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

    @objc private func handleSymbol(_ sender: UIButton) {
        if let symbol = sender.configuration?.title { insertSymbol(symbol) }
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
        guard let action = banner.action else {
            banner.hide()
            return
        }
        openContainingApp(url: action.url)
    }

    @objc private func handleNextKeyboard(_ sender: UIButton, event: UIEvent) {
        handleInputModeList(from: sender, with: event)
    }

    @objc private func handleDeleteDown() {
        setDeleteButtonHighlighted(true)
        deleteRepeater.start { [weak self] in self?.performSingleDelete() }
    }

    @objc private func handleDeleteUp() {
        deleteRepeater.stop()
        setDeleteButtonHighlighted(false)
    }

    private func setDeleteButtonHighlighted(_ highlighted: Bool) {
        deleteButton.applyKeycap { $0.image = UIImage(systemName: highlighted ? "delete.left.fill" : "delete.left") }
    }

    private func performSingleDelete() {
        textDocumentProxy.deleteBackward()
        undoTracker.handleManualBackwardDelete()
        updateBottomUtilityButton(animated: true)
    }

    @objc private func handleSpaceButton() { insertSymbol(" ") }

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

        let sessionId = UUID().uuidString
        activeSessionId = sessionId
        latestVolume = 0
        publishState(.starting)

        if case .failed = coordinator.phase {
            coordinator.recoverAudioSession()
        }
        if coordinator.phase == .idle {
            coordinator.startRecording(sessionId: sessionId)
            return
        }

        preflightTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(6))
            } catch { return }
            guard let self, self.activeSessionId == sessionId else { return }
            self.preflightTask = nil
            self.activeSessionId = nil
            let message = "Speech recognition is not ready. Try again."
            KeyboardDiagnosticLog.record("kbd_preflight_not_ready message=\(message)")
            self.showErrorBanner(message: message, action: self.inferredAction(for: message))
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
        }
        latestVolume = 0
        publishState(.idle)
    }

    // MARK: - UI State & Overlays

    private func publishState(_ state: KeyboardButtonState) {
        buttonState = state
        updateActionButton()
        updateInteractiveControls(animated: true)
    }

    private func updateActionButton() {
        actionButton.isUserInteractionEnabled = buttonState != .processing
        let accessibility: (String, String?) =
            switch buttonState {
            case .idle: ("Start Dictation", nil)
            case .starting: ("Cancel Dictation", "Starting")
            case .recording: ("Stop Dictation", "Recording")
            case .processing: ("Processing Dictation", "Thinking")
            case .done: ("Dictation Complete", "Done")
            case .error: ("Retry Dictation", "Error")
            }
        (actionButton.accessibilityLabel, actionButton.accessibilityValue) = accessibility
        if buttonState != .recording && buttonState != .processing { latestVolume = 0 }
        updateThinkingOrb()
    }

    private func updateInteractiveControls(animated: Bool) {
        updateBottomUtilityButton(animated: animated)

        let editingEnabled = !buttonState.isBusy
        let showCancel = buttonState == .starting || buttonState == .recording
        if !editingEnabled {
            handleDeleteUp()
            resetSpaceTrackpad()
        }

        leftWingStack.isUserInteractionEnabled = editingEnabled
        rightWingStack.isUserInteractionEnabled = editingEnabled
        let editingKeys = [languageButton, bottomUtilityButton, spaceButton, returnButton]
        for key in editingKeys { key.isUserInteractionEnabled = editingEnabled }
        spacePanGesture?.isEnabled = editingEnabled
        cancelButton.isUserInteractionEnabled = showCancel

        let wingAlpha: CGFloat = editingEnabled ? 1.0 : 0.0
        let bottomAlpha: CGFloat = editingEnabled ? 1.0 : 0.36
        let cancelAlpha: CGFloat = showCancel ? 1.0 : 0.0

        let apply = {
            self.leftWingStack.alpha = wingAlpha
            self.rightWingStack.alpha = wingAlpha
            self.cancelButton.alpha = cancelAlpha
            for key in editingKeys { key.alpha = bottomAlpha }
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
        languageButton.applyKeycap { $0.title = badge }
        languageButton.accessibilityLabel = "Dictation Language: \(language.shortLabel)"

        let punctuation = KeyboardWingKeys.rightPunctuation(for: language)
        guard punctuation != activePunctuation else { return }
        activePunctuation = punctuation

        for (index, button) in punctuationButtons.enumerated() where punctuation.indices.contains(index) {
            let symbol = punctuation[index]
            button.applyKeycap { $0.title = symbol }
            button.accessibilityLabel = KeyboardWingKeys.accessibilityLabel(for: symbol)
        }
    }

    private func updateBottomUtilityButton(animated: Bool) {
        let nextMode: BottomUtilityMode = undoTracker.canUndo ? .undoLastDictation : .dismissKeyboard
        guard bottomUtilityMode != nextMode else { return }
        bottomUtilityMode = nextMode

        let undo = nextMode == .undoLastDictation
        bottomUtilityButton.accessibilityLabel = undo ? "Undo Last Dictation" : "Dismiss Keyboard"
        bottomUtilityButton.accessibilityIdentifier = undo ? "UndoDictationButton" : "DismissKeyboardButton"
        let apply = {
            self.bottomUtilityButton.applyKeycap {
                $0 = undo ? .glass() : .gray()
                $0.cornerStyle = .capsule
                $0.image = UIImage(systemName: undo ? "arrow.uturn.backward" : "keyboard.chevron.compact.down")
                $0.baseForegroundColor = .label
                $0.preferredSymbolConfigurationForImage = .init(pointSize: 17, weight: .regular)
            }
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
        returnButton.applyKeycap { $0.title = title }
        returnButton.accessibilityLabel = title.capitalized
    }

    private func updateSpaceButtonTrackpadAppearance(isTracking: Bool) {
        spaceButton.applyKeycap { $0.title = isTracking ? "◀  ▶" : "space" }
    }

    private func updatePartialTranscript(_ text: String) {
        guard banner.isHidden else { return }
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
        let mode: KeyboardThinkingOrbMode =
            switch buttonState {
            case .idle: .idle
            case .starting: .searching
            case .recording: .listening
            case .processing: .thinking
            case .done: .done
            case .error: .error
            }
        thinkingOrbView.configure(
            mode: mode, level: buttonState == .recording ? latestVolume : nil, isActive: isVisible)
    }

    private func showDoneConfirmation() {
        showTemporaryState(.done, duration: 0.9)
    }

    private func showErrorBanner(message: String, action: KeyboardSetupAction?) {
        hidePartialTranscript()
        banner.show(message, action: action)
        notificationFeedback.notificationOccurred(.error)
        showTemporaryState(.error, duration: action == nil ? 3.5 : 8)
    }

    private func showTemporaryState(_ state: KeyboardButtonState, duration: TimeInterval) {
        resetTimer?.invalidate()
        publishState(state)
        resetTimer = Timer.scheduledTimer(withTimeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.buttonState == state else { return }
                self.banner.hide()
                self.publishState(.idle)
            }
        }
    }

    private func inferredAction(for message: String) -> KeyboardSetupAction? {
        let lower = message.lowercased()
        if lower.contains("microphone") || lower.contains("permission") || lower.contains("allow speech") {
            return .openStetSetup
        }
        if lower.contains("model") || lower.contains("language") || lower.contains("api key")
            || lower.contains("dashscope") || lower.contains("settings")
        {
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
