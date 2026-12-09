import Foundation
import Network
import Testing

@testable import Stet

@Suite(.timeLimit(.minutes(1)))
struct ModelFileTransportTests {
    private let body = Data(repeating: 0x61, count: 512 * 1024)

    @Test func delegateReportsIncrementalBytesWithNoSizeInTheRequest() async throws {
        let body = body
        let server = try await ModelHTTPServer.start { _, connection in
            try await ModelHTTPServer.send(body, on: connection, chunkDelay: .milliseconds(80))
        }
        let root = TestSupport.temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloader = ModelFileDownloader(cache: root.appendingPathComponent("cache"), stallTimeout: .seconds(1))
        let destination = root.appendingPathComponent("model")
        let updates = MutexLog<ModelFileProgress>()

        _ = try await downloader.file(.init(sources: [server.url("/model")]), at: destination) { updates.append($0) }

        let total = Int64(body.count)
        let intermediate = updates.values.filter { $0.completed > 0 && $0.completed < total }
        #expect(Set(intermediate.map(\.completed)).count > 1)
        #expect(intermediate.allSatisfy { $0.total == total })
        #expect(updates.values.last == ModelFileProgress(completed: total, total: total))
        #expect(try Data(contentsOf: destination) == body)
    }

    @Test func cancellationPersistsResumeDataAndRetryUsesIt() async throws {
        let body = body
        let requests = MutexLog<ModelHTTPServer.Request>()
        let server = try await ModelHTTPServer.start { request, connection in
            requests.append(request)
            if let offset = request.rangeOffset, offset > 0, offset < body.count {
                try await ModelHTTPServer.send(body, on: connection, offset: offset)
            } else {
                try await ModelHTTPServer.send(body, on: connection, stallAt: body.count / 2)
            }
        }
        let root = TestSupport.temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let downloader = ModelFileDownloader(cache: cache, stallTimeout: .seconds(4))
        let source = server.url("/resumable")
        let request = ModelFileRequest(sources: [source], size: Int64(body.count))
        let destination = root.appendingPathComponent("model")
        let updates = MutexLog<ModelFileProgress>()
        let download = Task {
            try await downloader.file(request, at: destination) { updates.append($0) }
        }
        defer { download.cancel() }
        try #require(await TestSupport.eventuallyAsync { updates.values.contains { $0.completed >= 128 * 1024 } })

        download.cancel()
        await #expect(throws: CancellationError.self) { try await download.value }
        let resume = cache.appendingPathComponent("resume/\(ModelFileDownloader.digest(source.absoluteString)).data")
        try #require(await TestSupport.eventuallyAsync { FileManager.default.fileExists(atPath: resume.path) })
        #expect(try !Data(contentsOf: resume).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        _ = try await downloader.file(request, at: destination)
        #expect(requests.values.count == 2)
        #expect((requests.values.last?.rangeOffset ?? 0) > 0)
        #expect(try Data(contentsOf: destination) == body)
        #expect(!FileManager.default.fileExists(atPath: resume.path))
    }

    @Test func rangeRaceFollowsRedirectsAndReusesTheWinnerForTheNextFile() async throws {
        let body = body
        let slowRequests = MutexLog<ModelHTTPServer.Request>()
        let slowClosed = MutexLog<Bool>()
        let fastRequests = MutexLog<ModelHTTPServer.Request>()
        let slow = try await ModelHTTPServer.start { request, connection in
            slowRequests.append(request)
            // Return headers but hold the body until the client cancels.
            try await ModelHTTPServer.send(body, on: connection, stallAt: 0)
            slowClosed.append(true)
        }
        let fast = try await ModelHTTPServer.start { request, connection in
            fastRequests.append(request)
            if request.path == "/one" {
                _ = await TestSupport.eventuallyAsync { !slowRequests.values.isEmpty }
                try await ModelHTTPServer.write(
                    Data("HTTP/1.1 302 Found\r\nLocation: /cdn\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                    to: connection)
            } else {
                // This server ignores Range and returns 200. The probe still needs only one body byte.
                try await ModelHTTPServer.send(body, on: connection, chunkDelay: .milliseconds(40))
            }
        }
        let root = TestSupport.temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let downloader = ModelFileDownloader(cache: root.appendingPathComponent("cache"))
        for name in ["one", "two"] {
            let destination = root.appendingPathComponent(name)
            let sources = [slow.url("/" + name), fast.url("/" + name)]
            _ = try await downloader.file(.init(sources: sources, size: Int64(body.count)), at: destination)
            #expect(try Data(contentsOf: destination) == body)
        }
        #expect(slowRequests.values.map(\.range) == ["bytes=0-65535"])
        #expect(await TestSupport.eventuallyAsync { slowClosed.values == [true] })
        #expect(fastRequests.values.filter { $0.path == "/one" }.map(\.range) == ["bytes=0-65535", nil])
        #expect(fastRequests.values.filter { $0.path == "/cdn" }.map(\.range) == ["bytes=0-65535", nil])
        #expect(fastRequests.values.filter { $0.path == "/two" }.map(\.range) == [nil])
    }

    @Test func stalledWinnerSavesPartialTransferAndFallsBack() async throws {
        let body = body
        let winnerRequests = MutexLog<ModelHTTPServer.Request>()
        let fallbackRequests = MutexLog<ModelHTTPServer.Request>()
        let winner = try await ModelHTTPServer.start { request, connection in
            winnerRequests.append(request)
            if request.range == "bytes=0-65535" {
                try await ModelHTTPServer.send(body, on: connection, limit: 65_536)
            } else {
                try await ModelHTTPServer.send(body, on: connection, stallAt: 128 * 1024)
            }
        }
        let fallback = try await ModelHTTPServer.start { request, connection in
            fallbackRequests.append(request)
            if request.range == "bytes=0-65535" {
                try await ModelHTTPServer.send(body, on: connection, stallAt: 0)
            } else {
                try await ModelHTTPServer.send(body, on: connection)
            }
        }
        let root = TestSupport.temporaryDirectoryURL()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let downloader = ModelFileDownloader(cache: cache, stallTimeout: .milliseconds(650))
        let primary = winner.url("/model")
        let destination = root.appendingPathComponent("model")
        let updates = MutexLog<ModelFileProgress>()
        let request = ModelFileRequest(sources: [primary, fallback.url("/model")], size: Int64(body.count))
        _ = try await downloader.file(request, at: destination) { updates.append($0) }

        #expect(winnerRequests.values.map(\.range) == ["bytes=0-65535", nil])
        #expect(fallbackRequests.values.last?.range == nil)
        #expect(updates.values.contains { $0.completed > 0 && $0.completed <= 128 * 1024 })
        #expect(try Data(contentsOf: destination) == body)
        let resume = cache.appendingPathComponent("resume/\(ModelFileDownloader.digest(primary.absoluteString)).data")
        #expect(try !Data(contentsOf: resume).isEmpty)
    }
}

private nonisolated final class ModelHTTPServer: Sendable {
    struct Request: Sendable {
        let path: String
        let range: String?
        var rangeOffset: Int? { range.flatMap { Int($0.dropFirst("bytes=".count).prefix { $0.isNumber }) } }
    }

    private let listener: NWListener
    private init(listener: NWListener) { self.listener = listener }
    deinit { listener.cancel() }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)\(path)")! }

    static func start(
        _ handle: @escaping @Sendable (Request, NWConnection) async throws -> Void
    ) async throws -> ModelHTTPServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "ModelHTTPServer")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            Task {
                defer { connection.cancel() }
                do {
                    let request = try await readRequest(from: connection)
                    try await handle(request, connection)
                } catch {
                    // A client can close its connection while this fixture sends a response.
                }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: ModelHTTPServer(listener: listener))
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func readRequest(from connection: NWConnection) async throws -> Request {
        var data = Data()
        while let bytes = try await read(from: connection) {
            data.append(bytes)
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\r\n")
            guard lines.suffix(2) == ["", ""] else { continue }
            guard let path = lines.first?.split(separator: " ").dropFirst().first else { break }
            let range = lines.first { $0.lowercased().hasPrefix("range: ") }.map { String($0.dropFirst(7)) }
            return Request(path: String(path), range: range)
        }
        throw URLError(.badServerResponse)
    }

    private static func read(from connection: NWConnection) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data) }
            }
        }
    }

    static func write(_ bytes: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(
                content: bytes,
                completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
        }
    }

    static func send(
        _ body: Data, on connection: NWConnection, offset: Int = 0, limit: Int? = nil,
        chunkDelay: Duration = .zero, stallAt: Int? = nil
    ) async throws {
        let end = limit ?? body.count
        let partial = limit != nil || offset > 0
        var headers = [
            partial ? "HTTP/1.1 206 Partial Content" : "HTTP/1.1 200 OK",
            "Content-Length: \(end - offset)", "Accept-Ranges: bytes", "ETag: \"loopback-model\"",
            "Last-Modified: Wed, 21 Oct 2015 07:28:00 GMT", "Connection: close",
        ]
        if partial { headers.append("Content-Range: bytes \(offset)-\(end - 1)/\(body.count)") }
        try await write(Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8), to: connection)
        let stop = stallAt ?? end
        for start in stride(from: offset, to: stop, by: 65_536) {
            try await Task.sleep(for: chunkDelay)
            try await write(body[start..<min(start + 65_536, stop)], to: connection)
        }
        if stallAt != nil {
            // Leave the response incomplete until URLSession closes the socket.
            while try await read(from: connection) != nil {}
        }
    }
}

private nonisolated final class MutexLog<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []
    var values: [Value] { lock.withLock { storage } }
    func append(_ value: Value) { lock.withLock { storage.append(value) } }
}
