import Foundation

nonisolated protocol QwenRealtimeTransportConnection: AnyObject, Sendable {
    func send(text: String) async throws
    func receive() async throws -> String
    func close()
}

nonisolated protocol QwenRealtimeTransport: Sendable {
    func connect(url: URL, headers: [String: String]) async throws -> any QwenRealtimeTransportConnection
}

nonisolated enum QwenRealtimeEngineError: LocalizedError, Equatable, Sendable {
    case missingAPIKey
    case invalidAPIKey
    case quotaOrBalanceExceeded(String)
    case connectionTimedOut
    case finalizeTimedOut
    case connectionClosedUnexpectedly
    case protocolSerializationFailed
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey:
            "DashScope API key is not set. Add it in Stet Settings."
        case .invalidAPIKey:
            "Invalid DashScope API key. Check your key in Stet Settings."
        case .quotaOrBalanceExceeded(let message):
            message
        case .connectionTimedOut:
            "Qwen3 ASR connection timed out. Check your network and try again."
        case .finalizeTimedOut:
            "Qwen3 ASR timed out waiting for the final transcript."
        case .connectionClosedUnexpectedly:
            "Qwen3 ASR connection closed unexpectedly."
        case .protocolSerializationFailed:
            "Failed to encode Qwen3 ASR request."
        case .serverError(let message):
            message
        }
    }
}

nonisolated final class URLSessionQwenRealtimeTransport: QwenRealtimeTransport, @unchecked Sendable {
    private let connectTimeout: Duration

    init(connectTimeout: Duration = .seconds(4)) {
        self.connectTimeout = connectTimeout
    }

    func connect(url: URL, headers: [String: String]) async throws -> any QwenRealtimeTransportConnection {
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let delegate = HandshakeDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: request)
        task.maximumMessageSize = 4 * 1_024 * 1_024
        task.resume()

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await delegate.waitForOpen()
                }
                group.addTask { [connectTimeout] in
                    try await Task.sleep(for: connectTimeout)
                    throw QwenRealtimeEngineError.connectionTimedOut
                }
                try await group.next()
                group.cancelAll()
            }
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            throw Self.mappedConnectionError(error, response: task.response)
        }

        return URLSessionQwenRealtimeConnection(session: session, task: task)
    }

    static func validateAPIKey(
        _ apiKey: String,
        endpoint: URL = QwenRealtimeProtocol.beijingEndpoint,
        transport: any QwenRealtimeTransport = URLSessionQwenRealtimeTransport(connectTimeout: .seconds(10)),
        timeout: Duration = .seconds(10)
    ) async throws {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QwenRealtimeEngineError.missingAPIKey
        }

        let connection = try await transport.connect(
            url: endpoint,
            headers: QwenRealtimeProtocol.headers(apiKey: trimmed)
        )
        defer { connection.close() }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while !Task.isCancelled {
                    let text = try await connection.receive()
                    switch QwenRealtimeProtocol.decodeServerEvent(from: text) {
                    case .sessionCreated, .sessionUpdated:
                        if let finishJSON = try? QwenRealtimeProtocol.finishSessionJSON() {
                            try? await connection.send(text: finishJSON)
                        }
                        return
                    case .error(let code, let message):
                        throw Self.mappedServerError(code: code, message: message)
                    case .failed(let message):
                        throw QwenRealtimeEngineError.serverError(message)
                    default:
                        continue
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw QwenRealtimeEngineError.connectionTimedOut
            }
            try await group.next()
            group.cancelAll()
        }
    }

    static func mappedServerError(code: String?, message: String) -> QwenRealtimeEngineError {
        let lowerCode = code?.lowercased() ?? ""
        let lowerMessage = message.lowercased()
        if lowerCode.contains("arrearage") || lowerCode.contains("quota") || lowerCode.contains("balance")
            || lowerCode.contains("throttl") || lowerCode.contains("insufficient")
            || lowerMessage.contains("arrearage") || lowerMessage.contains("insufficient")
            || lowerMessage.contains("quota") || lowerMessage.contains("overdue")
            || lowerMessage.contains("balance") || lowerMessage.contains("rate limit")
        {
            return .quotaOrBalanceExceeded(message)
        }
        if lowerCode.contains("auth") || lowerCode.contains("invalid_api_key")
            || lowerMessage.contains("invalid api") || lowerMessage.contains("unauthorized")
            || lowerMessage.contains("authentication")
        {
            return .invalidAPIKey
        }
        return .serverError(message)
    }

    private static func mappedConnectionError(_ error: any Error, response: URLResponse?) -> any Error {
        if let engineError = error as? QwenRealtimeEngineError {
            return engineError
        }
        if error is CancellationError {
            return error
        }
        if let httpResponse = response as? HTTPURLResponse {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                return QwenRealtimeEngineError.invalidAPIKey
            }
            if httpResponse.statusCode == 402 || httpResponse.statusCode == 429 {
                return QwenRealtimeEngineError.quotaOrBalanceExceeded(
                    "DashScope quota or balance exceeded (HTTP \(httpResponse.statusCode))."
                )
            }
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized") {
            return QwenRealtimeEngineError.invalidAPIKey
        }
        return error
    }
}

private nonisolated final class URLSessionQwenRealtimeConnection: QwenRealtimeTransportConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var isClosed = false

    init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    deinit {
        close()
    }

    func send(text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            return String(data: data, encoding: .utf8) ?? ""
        @unknown default:
            return ""
        }
    }

    func close() {
        let shouldClose = lock.withLock { () -> Bool in
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}

private nonisolated final class HandshakeDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Result<Void, any Error>?
    private var waiter: CheckedContinuation<Void, any Error>?

    func waitForOpen() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Void, any Error>? = lock.withLock {
                    if let outcome {
                        return outcome
                    }
                    waiter = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.resolve(.failure(CancellationError()))
        }
    }

    func urlSession(
        _: URLSession,
        webSocketTask _: URLSessionWebSocketTask,
        didOpenWithProtocol _: String?
    ) {
        resolve(.success(()))
    }

    func urlSession(
        _: URLSession,
        webSocketTask _: URLSessionWebSocketTask,
        didCloseWith _: URLSessionWebSocketTask.CloseCode,
        reason _: Data?
    ) {
        resolve(.failure(QwenRealtimeEngineError.connectionClosedUnexpectedly))
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            resolve(.failure(error))
        } else if let httpResponse = task.response as? HTTPURLResponse,
            httpResponse.statusCode == 401 || httpResponse.statusCode == 403
        {
            resolve(.failure(QwenRealtimeEngineError.invalidAPIKey))
        } else {
            resolve(.failure(QwenRealtimeEngineError.connectionClosedUnexpectedly))
        }
    }

    private func resolve(_ result: Result<Void, any Error>) {
        let pending: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard outcome == nil else { return nil }
            outcome = result
            let current = waiter
            waiter = nil
            return current
        }
        pending?.resume(with: result)
    }
}
