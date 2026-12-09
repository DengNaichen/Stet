#if os(macOS)
    import AppKit
    import ApplicationServices
    import os
    import StetAI
    import StetCore
    import StetRewrite

    /// Observes only the field captured immediately before our own dictation paste,
    /// settles at most once when editing ends, and evaluates candidate edits asynchronously.
    @MainActor
    final class MacCorrectionLearningService {
        private static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.Stet",
            category: "CorrectionLearning"
        )

        typealias Reading = MacCorrectionReader.Reading
        private let reader = MacCorrectionReader()
        private var preparation: Task<Void, Never>?
        private let dictionary: DictionaryModel
        private let evaluatePair: @MainActor (CorrectionEditPair) async -> [String]
        private var observation: CorrectionObservation?
        private var read: (() async -> Reading)?
        private var task: Task<Void, Never>?
        private var keyMonitor: Any?
        private var generation = UUID()
        private var unreadableSince: TimeInterval?
        private var preparedTarget: (pid: pid_t, app: String, strategy: String)?
        private var pendingEvaluations: [UUID: Task<Void, Never>] = [:]

        init(
            dictionary: DictionaryModel = DictionaryModel(),
            evaluatePair: @escaping @MainActor (CorrectionEditPair) async -> [String] = { _ in [] }
        ) {
            self.dictionary = dictionary
            self.evaluatePair = evaluatePair
        }

        static func live(
            settingsStore: DictationSettingsStore,
            session: URLSession? = nil
        ) -> MacCorrectionLearningService {
            let learningSession: URLSession =
                session
                ?? {
                    let config = URLSessionConfiguration.ephemeral
                    config.timeoutIntervalForRequest = CloudGlossaryLearningService.defaultTimeoutInterval
                    config.timeoutIntervalForResource = CloudGlossaryLearningService.defaultTimeoutInterval
                    return URLSession(configuration: config)
                }()

            return MacCorrectionLearningService(dictionary: settingsStore.dictionaryModel) { pair in
                let snapshot = settingsStore.loadSnapshot()
                guard settingsStore.loadPersonalDictionaryEnabled() else {
                    Self.logger.notice("CorrectionLearning skippedEvaluation reason=dictionaryDisabled")
                    return []
                }
                guard snapshot.isRewriteEnabled else {
                    Self.logger.notice("CorrectionLearning skippedEvaluation reason=rewriteDisabled")
                    return []
                }
                guard let rewriteConfiguration = snapshot.rewriteProviderConfiguration else {
                    Self.logger.notice("CorrectionLearning skippedEvaluation reason=rewriteNotConfigured")
                    return []
                }

                let service: any GlossaryLearningService
                switch rewriteConfiguration.backend {
                case .appleIntelligence:
                    if #available(macOS 26.0, *) {
                        service = AppleIntelligenceGlossaryLearningService()
                    } else {
                        Self.logger.notice("CorrectionLearning skippedEvaluation reason=appleIntelligenceUnsupportedOS")
                        return []
                    }
                case .remote, .google, .anthropic:
                    service = CloudGlossaryLearningService(
                        configuration: rewriteConfiguration,
                        session: learningSession
                    )
                }

                return (try? await service.extractTerms(from: pair)) ?? []
            }
        }

        /// Discards the active observation without evaluating (used when paste fails or cancels).
        func abort() {
            if observation != nil {
                Self.logger.notice("CorrectionLearning aborted reason=pasteCancelledOrFailed")
            }
            clearActiveObservation()
        }

        /// Settles any verified edit from the active observation and stops monitoring.
        func stop(trigger: String = "stop") {
            let active = observation
            let activeRead = read
            let hadGap = unreadableSince != nil
            clearActiveObservation()
            guard let active, dictionary.loadIsEnabled() else { return }
            let id = generation
            let settlementID = UUID()
            pendingEvaluations[settlementID] = Task {
                defer { pendingEvaluations.removeValue(forKey: settlementID) }
                let current = generation == id ? await activeRead?() : nil
                // A later paste may have started while the final read was in
                // flight. Only the last verified sample predates that paste.
                let final = generation == id ? current : nil
                if hadGap { guard case .value = final else { return } }
                settle(
                    active, current: final, completion: false, time: ProcessInfo.processInfo.systemUptime,
                    trigger: trigger)
            }
        }

        private func settleCached(trigger: String) {
            let active = unreadableSince == nil ? observation : nil
            clearActiveObservation()
            if let active {
                settle(
                    active, current: nil, completion: false, time: ProcessInfo.processInfo.systemUptime,
                    trigger: trigger)
            }
        }

        func finishCurrentObservation(
            at time: TimeInterval = ProcessInfo.processInfo.systemUptime,
            triggeredByCompletionKey: Bool = false,
            trigger: String? = nil
        ) async {
            let active = observation
            let activeRead = read
            let hadGap = unreadableSince != nil
            clearActiveObservation()
            let id = generation
            guard let active, dictionary.loadIsEnabled() else { return }
            let current = await activeRead?()
            guard generation == id, dictionary.loadIsEnabled() else { return }
            if hadGap { guard case .value = current else { return } }
            settle(
                active, current: current, completion: triggeredByCompletionKey, time: time,
                trigger: trigger ?? (triggeredByCompletionKey ? "completionKey" : "finish"))
        }

        private func settle(
            _ observation: CorrectionObservation, current: Reading?, completion: Bool, time: TimeInterval,
            trigger triggerLabel: String
        ) {
            guard dictionary.loadIsEnabled() else { return }
            var activeObservation = observation
            let currentField: String?
            switch current {
            case .value(let value): currentField = value
            case .protectedContent, .unavailable:
                Self.logger.notice(
                    "CorrectionLearning settled action=skip trigger=\(triggerLabel, privacy: .public) reason=unreadableTarget"
                )
                return
            default: currentField = nil
            }
            let result = activeObservation.finish(
                currentField: currentField,
                triggeredByCompletionKey: completion,
                at: time
            )
            switch result {
            case .evaluate(let pair):
                Self.logger.notice(
                    "CorrectionLearning settled action=evaluate trigger=\(triggerLabel, privacy: .public) originalChars=\(pair.original.count, privacy: .public) editedChars=\(pair.edited.count, privacy: .public)"
                )
                enqueueEvaluation(for: pair)
            case .finished, .waiting:
                Self.logger.notice(
                    "CorrectionLearning settled action=skip trigger=\(triggerLabel, privacy: .public) reason=\(activeObservation.lastTerminationReason ?? "unknown", privacy: .public)"
                )
            }
        }

        func waitForPendingEvaluations() async {
            while let entry = pendingEvaluations.first {
                await entry.value.value
                pendingEvaluations.removeValue(forKey: entry.key)
            }
        }

        func prepare(inserted: String, application: NSRunningApplication?) {
            settleCached(trigger: "nextPaste")
            guard dictionary.loadIsEnabled() else {
                Self.logger.notice("CorrectionLearning prepare skipped reason=dictionaryDisabled")
                return
            }
            guard AXIsProcessTrusted() else {
                Self.logger.notice("CorrectionLearning prepare skipped reason=accessibilityNotTrusted")
                return
            }
            guard let app = application ?? NSWorkspace.shared.frontmostApplication,
                app.bundleIdentifier != Bundle.main.bundleIdentifier
            else {
                Self.logger.notice("CorrectionLearning prepare skipped reason=noExternalFrontmostApp")
                return
            }
            let id = generation
            preparation = Task {
                defer { if generation == id { preparation = nil } }
                let appID = app.bundleIdentifier ?? "unknown"
                do {
                    let capture = try await reader.capture(app: app, inserted: inserted)
                    guard !Task.isCancelled, generation == id, dictionary.loadIsEnabled() else { return }
                    preparedTarget = (app.processIdentifier, appID, capture.strategy)
                    observation = capture.observation
                    read = capture.reader.read
                } catch let reason as MacCorrectionReader.Failure {
                    guard !Task.isCancelled, generation == id else { return }
                    Self.logger.notice(
                        "CorrectionLearning prepare skipped app=\(appID, privacy: .public) reason=\(reason.rawValue, privacy: .public)"
                    )
                } catch {}
            }
        }

        func prepare(observation: CorrectionObservation, read: @escaping () async -> Reading) {
            settleCached(trigger: "nextPaste")
            self.observation = observation
            self.read = read
        }

        func start() {
            if preparation != nil {
                preparation?.cancel()
                preparation = nil
                Self.logger.notice("CorrectionLearning prepare skipped reason=baselineNotReadyAtPaste")
            }
            guard observation != nil else { return }
            if let target = preparedTarget {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else {
                    Self.logger.notice("CorrectionLearning prepare skipped reason=focusChangedBeforePaste")
                    clearActiveObservation()
                    return
                }
                Self.logger.notice(
                    "CorrectionLearning observing app=\(target.app, privacy: .public) strategy=\(target.strategy, privacy: .public)"
                )
            }
            let id = generation
            let deadline = ProcessInfo.processInfo.systemUptime + CorrectionObservation.observationWindow
            task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, self.generation == id else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now <= deadline else {
                        // The polling task is cancelled when settlement removes
                        // the monitor. Run the final read outside that task.
                        Task { @MainActor in
                            guard self.generation == id else { return }
                            await self.finishCurrentObservation(at: now, trigger: "windowTimeout")
                        }
                        return
                    }
                    await self.sample(at: now)
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                }
            }
            // Only completion keys trigger final settlement; typed characters are never retained.
            keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard [36, 76, 48].contains(event.keyCode), !event.modifierFlags.contains(.shift) else { return }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == id else { return }
                    await self.finishCurrentObservation(
                        at: ProcessInfo.processInfo.systemUptime,
                        triggeredByCompletionKey: true,
                        trigger: "completionKey"
                    )
                }
            }
        }

        func sample(at time: TimeInterval) async {
            let id = generation
            guard dictionary.loadIsEnabled(), var activeObservation = observation, let read else {
                clearActiveObservation()
                return
            }

            let current = await read()
            guard generation == id, dictionary.loadIsEnabled() else { return }
            switch current {
            case .differentTarget:
                let hadGap = unreadableSince != nil
                clearActiveObservation()
                guard !hadGap else { return }
                settle(activeObservation, current: nil, completion: false, time: time, trigger: "focusChanged")
            case .unavailable:
                if unreadableSince == nil { unreadableSince = time }
                guard time - (unreadableSince ?? time) >= CorrectionObservation.verificationTimeout else { return }
                clearActiveObservation()
                Self.logger.notice("CorrectionLearning settled action=skip trigger=sample reason=readTimeout")
            case .protectedContent:
                clearActiveObservation()
                Self.logger.notice("CorrectionLearning settled action=skip trigger=sample reason=unreadableTarget")
            case .value(let field):
                unreadableSince = nil
                let result = activeObservation.sample(field, at: time)
                self.observation = activeObservation
                switch result {
                case .waiting:
                    break
                case .evaluate(let pair):
                    Self.logger.notice(
                        "CorrectionLearning settled action=evaluate trigger=sample originalChars=\(pair.original.count, privacy: .public) editedChars=\(pair.edited.count, privacy: .public)"
                    )
                    clearActiveObservation()
                    enqueueEvaluation(for: pair)
                case .finished:
                    Self.logger.notice(
                        "CorrectionLearning settled action=skip trigger=sample reason=\(activeObservation.lastTerminationReason ?? "unknown", privacy: .public)"
                    )
                    clearActiveObservation()
                }
            }
        }

        private func clearActiveObservation() {
            preparation?.cancel()
            preparation = nil
            generation = UUID()
            task?.cancel()
            task = nil
            preparedTarget = nil
            unreadableSince = nil
            observation = nil
            read = nil
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }

        private func enqueueEvaluation(for pair: CorrectionEditPair) {
            let evaluationID = UUID()
            let evaluationTask = Task { @MainActor [weak self] in
                defer { self?.pendingEvaluations.removeValue(forKey: evaluationID) }
                guard let self, self.dictionary.loadIsEnabled() else { return }
                let terms = await self.evaluatePair(pair)
                guard self.dictionary.loadIsEnabled() else { return }
                if terms.isEmpty {
                    Self.logger.notice("CorrectionLearning completed addedTerms=0")
                    return
                }
                self.dictionary.addAutomaticEntries(terms)
                Self.logger.notice("CorrectionLearning completed addedTerms=\(terms.count, privacy: .public)")
            }
            pendingEvaluations[evaluationID] = evaluationTask
        }

    }
#endif
