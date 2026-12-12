import Foundation
import OSLog
import StetCore

@MainActor
final class QwenRealtimeDictationEngine: MobileASREngineFailureReporting {
    nonisolated struct Configuration: Sendable {
        var endpoint = QwenRealtimeProtocol.beijingEndpoint
        var chunkSampleCount = 3_200
        var finalizeTimeout: Duration = .seconds(15)
        static let `default` = Configuration()
    }

    typealias BufferedFailureHandler = @MainActor (any Error) -> Void

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile",
        category: "QwenRealtimeDictationEngine"
    )

    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>

    private let dictionary: any DictionaryTermsProviding
    private let credentialStore: QwenASRCredentialStore
    private let transport: any QwenRealtimeTransport
    private let configuration: Configuration

    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private final class ActiveSession {
        let id: String
        let startedAt: TimeInterval
        let fifo: AudioSessionFIFO
        var stopRequestedAt: TimeInterval?
        var runTask: Task<Void, Never>?
        var connection: (any QwenRealtimeTransportConnection)?
        var didComplete = false

        init(id: String, startedAt: TimeInterval, fifo: AudioSessionFIFO) {
            self.id = id
            self.startedAt = startedAt
            self.fifo = fifo
        }
    }

    private var activeSession: ActiveSession?
    private var isTornDown = false

    init(
        dictionary: (any DictionaryTermsProviding)? = nil,
        credentialStore: QwenASRCredentialStore = QwenASRCredentialStore(),
        transport: any QwenRealtimeTransport = URLSessionQwenRealtimeTransport(),
        configuration: Configuration = .default
    ) {
        self.dictionary = dictionary ?? DictionaryModel.appGroupReader()
        self.credentialStore = credentialStore
        self.transport = transport
        self.configuration = configuration
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()

    }

    func startBuffered(
        sessionId: String,
        startedAt: TimeInterval,
        fifo: AudioSessionFIFO,
        onReady: (@MainActor () -> Void)? = nil,
        onFailure: BufferedFailureHandler? = nil
    ) {
        guard !isTornDown else { return }
        cancel()

        let session = ActiveSession(id: sessionId, startedAt: startedAt, fifo: fifo)
        activeSession = session
        session.runTask = Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            await self.runSession(session, onReady: onReady, onFailure: onFailure)
        }
    }

    func stop() {
        guard let session = activeSession, session.stopRequestedAt == nil else { return }
        session.stopRequestedAt = ProcessInfo.processInfo.systemUptime
    }

    func cancel() {
        guard let session = activeSession else { return }
        activeSession = nil
        session.runTask?.cancel()
        session.connection?.close()
        session.connection = nil
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        cancel()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    // MARK: - Session Pipeline

    private func runSession(
        _ session: ActiveSession,
        onReady: (@MainActor () -> Void)?,
        onFailure: BufferedFailureHandler?
    ) async {
        let state = ReceiveState()
        let credentialStore = self.credentialStore
        let dictionary = self.dictionary
        do {
            let setup = try await Task.detached(priority: .userInitiated) {
                () throws -> (apiKey: String, corpusText: String?) in
                guard let apiKey = try credentialStore.loadAPIKey() else {
                    throw QwenRealtimeEngineError.missingAPIKey
                }
                let corpus: String? =
                    dictionary.loadIsEnabled()
                    ? QwenRealtimeProtocol.makeCorpusText(from: dictionary.loadRewritePreferredSpellings())
                    : nil
                return (apiKey, corpus)
            }.value

            guard activeSession === session, !Task.isCancelled else { return }

            let connection = try await transport.connect(
                url: configuration.endpoint,
                headers: QwenRealtimeProtocol.headers(apiKey: setup.apiKey)
            )
            guard activeSession === session, !Task.isCancelled else {
                connection.close()
                return
            }
            session.connection = connection

            try await waitForSessionCreated(connection: connection)
            guard activeSession === session, !Task.isCancelled else {
                connection.close()
                return
            }

            let updatePayload = try QwenRealtimeProtocol.sessionUpdateJSON(
                language: nil,
                corpusText: setup.corpusText
            )
            try await connection.send(text: updatePayload)

            onReady?()
            Self.logger.info("event=qwen_realtime_ready session=\(session.id.prefix(8), privacy: .public)")

            let outcome = try await streamAndReceive(
                session: session,
                connection: connection,
                state: state,
                configuration: configuration
            )
            guard activeSession === session, !Task.isCancelled else {
                connection.close()
                return
            }

            let now = ProcessInfo.processInfo.systemUptime
            let audioDuration = Double(outcome.sentSamples) / Double(QwenRealtimeProtocol.sampleRate)
            let wallDuration = max(0, now - (session.stopRequestedAt ?? session.startedAt))
            let rtf = audioDuration > 0 ? wallDuration / audioDuration : 0
            let metrics = ASRMetrics(
                audioDuration: audioDuration,
                cpuDuration: 0,
                wallDuration: wallDuration,
                rtf: rtf
            )
            complete(
                session,
                text: outcome.transcript,
                languageCode: outcome.languageCode,
                metrics: metrics
            )
        } catch is CancellationError {
            session.connection?.close()
        } catch {
            guard activeSession === session, !Task.isCancelled else {
                session.connection?.close()
                return
            }
            if let onFailure {
                activeSession = nil
                session.connection?.close()
                session.connection = nil
                onFailure(error)
            } else {
                fail(session, error: error)
            }
        }
    }

    private func waitForSessionCreated(
        connection: any QwenRealtimeTransportConnection
    ) async throws {
        while !Task.isCancelled {
            let text = try await connection.receive()
            switch QwenRealtimeProtocol.decodeServerEvent(from: text) {
            case .sessionCreated:
                return
            case .error(let code, let message):
                throw URLSessionQwenRealtimeTransport.mappedServerError(code: code, message: message)
            case .failed(let message):
                throw QwenRealtimeEngineError.serverError(message)
            default:
                continue
            }
        }
        throw CancellationError()
    }

    private struct StreamOutcome: Sendable {
        let transcript: String
        let languageCode: String?
        let sentSamples: Int
    }

    private func streamAndReceive(
        session: ActiveSession,
        connection: any QwenRealtimeTransportConnection,
        state: ReceiveState,
        configuration: Configuration
    ) async throws -> StreamOutcome {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [weak self, weak session] in
                while !Task.isCancelled {
                    let raw: String
                    do {
                        raw = try await connection.receive()
                    } catch {
                        if state.hasCompleted {
                            return
                        }
                        throw error
                    }

                    switch QwenRealtimeProtocol.decodeServerEvent(from: raw) {
                    case .partial(let committed, let stash, let language):
                        let combined = committed + stash
                        state.recordPartial(combined, language: language)
                        await MainActor.run { [weak self, weak session] in
                            guard let self, let session, self.activeSession === session else { return }
                            self.resultContinuation.yield(
                                ASRResult(
                                    sessionId: session.id,
                                    text: combined,
                                    isFinal: false,
                                    languageCode: language
                                )
                            )
                        }

                    case .delta(let delta):
                        guard !delta.isEmpty else { continue }
                        let combined = state.appendDelta(delta)
                        await MainActor.run { [weak self, weak session] in
                            guard let self, let session, self.activeSession === session else { return }
                            self.resultContinuation.yield(
                                ASRResult(
                                    sessionId: session.id,
                                    text: combined,
                                    isFinal: false,
                                    languageCode: state.latestLanguage
                                )
                            )
                        }

                    case .completed(let transcript, let language):
                        state.recordCompleted(transcript, language: language)
                        if state.didCommit {
                            state.markFinished()
                            return
                        }

                    case .sessionFinished:
                        state.markFinished()
                        return

                    case .failed(let message):
                        throw QwenRealtimeEngineError.serverError(message)

                    case .error(let code, let message):
                        throw URLSessionQwenRealtimeTransport.mappedServerError(code: code, message: message)

                    case .sessionCreated, .sessionUpdated, .ignored:
                        continue
                    }
                }
            }

            group.addTask {
                while let chunk = try await session.fifo.nextChunk(maxSamples: configuration.chunkSampleCount) {
                    try Task.checkCancellation()
                    guard !chunk.isEmpty else { continue }
                    let appendJSON = try QwenRealtimeProtocol.appendAudioJSON(samples: chunk)
                    try await connection.send(text: appendJSON)
                    state.addSentSamples(chunk.count)
                }

                if state.sentSamples == 0 {
                    state.markFinished()
                    if let finishJSON = try? QwenRealtimeProtocol.finishSessionJSON() {
                        try? await connection.send(text: finishJSON)
                    }
                    connection.close()
                    return
                }

                state.markCommitted()
                try await connection.send(text: try QwenRealtimeProtocol.commitAudioJSON())
                try await connection.send(text: try QwenRealtimeProtocol.finishSessionJSON())

                try await Task.sleep(for: configuration.finalizeTimeout)
                if !state.hasCompleted {
                    throw QwenRealtimeEngineError.finalizeTimedOut
                }
            }

            // Wait until the first child completes (either receiver finishes after commit/sessionFinished,
            // sender finishes with zero samples, or either side throws an error or finalize timeout).
            do {
                try await group.next()
                group.cancelAll()
            } catch {
                group.cancelAll()
                throw error
            }
        }

        let finalResult = state.finalTranscript()
        return StreamOutcome(
            transcript: finalResult.text,
            languageCode: finalResult.language,
            sentSamples: state.sentSamples
        )
    }

    private func complete(
        _ session: ActiveSession,
        text: String,
        languageCode: String?,
        metrics: ASRMetrics
    ) {
        guard activeSession === session, !session.didComplete else { return }
        session.didComplete = true
        activeSession = nil
        session.connection?.close()
        session.connection = nil
        resultContinuation.yield(
            ASRResult(
                sessionId: session.id,
                text: text,
                isFinal: true,
                metrics: metrics,
                languageCode: languageCode
            )
        )
    }

    private func fail(_ session: ActiveSession, error: any Error) {
        guard activeSession === session else { return }
        let message = error.localizedDescription
        Self.logger.error(
            "event=qwen_realtime_failed session=\(session.id.prefix(8), privacy: .public) error=\(message, privacy: .public)"
        )
        cancel()
        failureContinuation.yield(MobileASREngineFailure(sessionId: session.id, message: message))
    }
}

private nonisolated final class ReceiveState: @unchecked Sendable {
    private let lock = NSLock()
    private var completedSegments: [String] = []
    private var latestPartial = ""
    private var language: String?
    private var committed = false
    private var finished = false
    private var totalSentSamples = 0
    var didCommit: Bool {
        lock.withLock { committed }
    }

    var hasCompleted: Bool {
        lock.withLock { finished }
    }

    var latestLanguage: String? {
        lock.withLock { language }
    }

    var sentSamples: Int {
        lock.withLock { totalSentSamples }
    }

    func addSentSamples(_ count: Int) {
        lock.withLock { totalSentSamples += count }
    }

    func markCommitted() {
        lock.withLock { committed = true }
    }

    func markFinished() {
        lock.withLock { finished = true }
    }

    func recordPartial(_ text: String, language: String?) {
        lock.withLock {
            latestPartial = text
            if let language { self.language = language }
        }
    }

    func appendDelta(_ delta: String) -> String {
        lock.withLock {
            latestPartial += delta
            return latestPartial
        }
    }

    func recordCompleted(_ transcript: String, language: String?) {
        lock.withLock {
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                completedSegments.append(trimmed)
            }
            if let language { self.language = language }
        }
    }

    func finalTranscript() -> (text: String, language: String?) {
        lock.withLock {
            if !completedSegments.isEmpty {
                return (completedSegments.joined(separator: " "), language)
            }
            return (latestPartial.trimmingCharacters(in: .whitespacesAndNewlines), language)
        }
    }
}
