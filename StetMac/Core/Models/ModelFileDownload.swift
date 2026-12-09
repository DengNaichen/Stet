import CryptoKit
import Darwin
import Foundation
import StetCore

/// A file contract; model parsing and directory ownership stay with the caller.
nonisolated struct ModelFileRequest: Hashable, Sendable {
    let sources: [URL]
    let size: Int64?
    let sha256: String?

    init(sources: [URL], size: Int64? = nil, sha256: String? = nil) {
        self.sources = sources
        self.size = size
        self.sha256 = sha256?.lowercased()
    }

    init(official: URL, github: URL? = nil, size: Int64? = nil, sha256: String? = nil) {
        let urls =
            github.map { ModelDownloadMirror.candidates(huggingFace: official, github: $0) }
            ?? ModelDownloadMirror.candidates(for: official)
        // ModelScope's master alias is not an immutable HF commit mapping.
        let revision = official.pathComponents.dropFirst(4).first
        let pinned = revision.map { $0.count == 40 && $0.allSatisfy(\.isHexDigit) } ?? false
        self.init(
            sources: urls.filter { !pinned || $0.host != ModelDownloadMirror.modelScopeOrigin },
            size: size, sha256: sha256)
    }
}

nonisolated struct ModelFileProgress: Equatable, Sendable {
    let completed: Int64
    let total: Int64?

    init(completed: Int64 = 0, total: Int64? = nil) {
        self.completed = max(0, completed)
        self.total = total.flatMap { $0 > 0 ? $0 : nil }
    }

    var fraction: Double? {
        total.map { min(1, Double(completed) / Double($0)) }
    }
}

nonisolated enum ModelFileDownloadError: Error, LocalizedError {
    case missingLocalFile(URL)
    case invalidFile(URL)
    case invalidResponse(URL, Int?)
    case conflictingRequest(URL)
    case noSources

    var errorDescription: String? {
        switch self {
        case .missingLocalFile(let url): "Model file is unavailable locally: \(url.lastPathComponent)."
        case .invalidFile(let url): "Model file failed size or checksum validation: \(url.lastPathComponent)."
        case .invalidResponse(_, let status): "Model download returned an invalid response (\(status ?? 0))."
        case .conflictingRequest(let url): "A different model is already being installed at \(url.lastPathComponent)."
        case .noSources: "No model download source is configured."
        }
    }
}

/// One app-wide boundary for file reuse, transfers, coalescing and atomic installation.
actor ModelFileDownloader {
    typealias ProgressHandler = @Sendable (ModelFileProgress) -> Void
    typealias Transfer = @Sendable (URL, URL, @escaping ProgressHandler) async throws -> Void
    static let shared = ModelFileDownloader()

    private nonisolated struct Waiter {
        let continuation: CheckedContinuation<URL, any Error>
        let progress: ProgressHandler
    }
    private struct Job {
        let id: UUID
        let request: ModelFileRequest
        let task: Task<Void, Never>
        var waiters: [UUID: Waiter]
        var progress: ModelFileProgress
    }
    private var jobs: [URL: Job] = [:]
    private let transport: ModelFileTransport
    private let transfer: Transfer?
    private nonisolated let cache: URL

    init(
        cache: URL = ModelFileTransport.defaultCache, stallTimeout: Duration = .seconds(18), transfer: Transfer? = nil
    ) {
        self.cache = cache
        self.transport = ModelFileTransport(cache: cache, stallTimeout: stallTimeout)
        self.transfer = transfer
    }

    nonisolated func isAvailable(_ request: ModelFileRequest, at destination: URL) -> Bool {
        Self.isValid(destination.standardizedFileURL, request: request, cache: cache)
    }

    func file(
        _ request: ModelFileRequest, at destination: URL, localFilesOnly: Bool = false,
        progress: @escaping ProgressHandler = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        let destination = destination.standardizedFileURL
        if localFilesOnly {
            guard Self.isValid(destination, request: request, cache: cache) else {
                throw ModelFileDownloadError.missingLocalFile(destination)
            }
            progress(Self.completedProgress(at: destination))
            return destination
        }
        // A canceled last subscriber stops the transfer. A new subscriber waits for
        // its cleanup before starting another job at the same destination.
        if let job = jobs[destination], job.waiters.isEmpty {
            await job.task.value
            return try await file(request, at: destination, progress: progress)
        }
        if let job = jobs[destination], job.request != request {
            throw ModelFileDownloadError.conflictingRequest(destination)
        }
        let waiterID = UUID()
        let installed: URL = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let waiter = Waiter(continuation: continuation, progress: progress)
                let initial = ModelFileProgress(total: request.size)
                if let latest = jobs[destination]?.progress {
                    progress(latest)
                    jobs[destination]?.waiters[waiterID] = waiter
                    return
                }
                progress(initial)
                let jobID = UUID()
                let transfer = self.transfer
                let transport = self.transport
                let task = Task.detached(priority: .utility) {
                    let (updates, continuation) = AsyncStream<ModelFileProgress>.makeStream(
                        bufferingPolicy: .bufferingNewest(1))
                    async let result = Self.install(
                        request, at: destination, transport: transport, transfer: transfer, updates: continuation)
                    for await value in updates {
                        await self.broadcast(value, at: destination, jobID: jobID)
                    }
                    await self.finish(result, at: destination, jobID: jobID)
                }
                jobs[destination] = Job(
                    id: jobID, request: request, task: task, waiters: [waiterID: waiter], progress: initial)
            }
        } onCancel: {
            Task { await self.cancel(waiterID, at: destination) }
        }
        try Task.checkCancellation()
        return installed
    }

    private func cancel(_ waiterID: UUID, at destination: URL) async {
        guard let waiter = jobs[destination]?.waiters.removeValue(forKey: waiterID) else { return }
        if let job = jobs[destination], job.waiters.isEmpty {
            job.task.cancel()
            await job.task.value
        }
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func broadcast(_ value: ModelFileProgress, at destination: URL, jobID: UUID) {
        guard let job = jobs[destination], job.id == jobID else { return }
        jobs[destination]?.progress = value
        for waiter in job.waiters.values { waiter.progress(value) }
    }

    private func finish(_ result: Result<URL, any Error>, at destination: URL, jobID: UUID) {
        guard let job = jobs[destination], job.id == jobID else { return }
        jobs[destination] = nil
        let completed = (try? result.get()).map(Self.completedProgress)
        for waiter in job.waiters.values {
            if let completed { waiter.progress(completed) }
            waiter.continuation.resume(with: result)
        }
    }

    private nonisolated static func completedProgress(at url: URL) -> ModelFileProgress {
        let size = (try? URL(fileURLWithPath: url.path).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ModelFileProgress(completed: Int64(size), total: Int64(size))
    }

    private nonisolated struct Receipt: Codable {
        let source: URL?
        let size: Int64
    }

    nonisolated static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func receiptURL(_ destination: URL, cache: URL) -> URL {
        cache.appendingPathComponent("receipts/\(digest(destination.path)).json")
    }

    nonisolated static func isValid(_ url: URL, request: ModelFileRequest, cache: URL) -> Bool {
        // URL resource values may remain cached after replacing a staging file.
        let current = URL(fileURLWithPath: url.path)
        guard let values = try? current.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            values.isRegularFile == true, let size = values.fileSize, size > 0
        else { return false }
        if let expected = request.size, Int64(size) != expected { return false }
        if let data = try? Data(contentsOf: receiptURL(url, cache: cache)),
            let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
            receipt.size != Int64(size)
                || receipt.source
                    != (request.sources.first(where: { $0.host == "huggingface.co" }) ?? request.sources.first)
        {
            return false
        }
        if let expected = request.sha256 {
            guard let actual = try? sha256(of: url), actual == expected else { return false }
        }
        return true
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func install(
        _ request: ModelFileRequest, at destination: URL, transport: ModelFileTransport, transfer: Transfer?,
        updates: AsyncStream<ModelFileProgress>.Continuation
    ) async -> Result<URL, any Error> {
        defer { updates.finish() }
        do {
            let installed = try await ModelDownloadLock.withLock(
                key: "destination:\(destination.path)", cache: transport.cache
            ) {
                try await installLocked(request, at: destination, transport: transport, transfer: transfer) {
                    updates.yield($0)
                }
            }
            return .success(installed)
        } catch {
            return .failure(error)
        }
    }

    private nonisolated static func installLocked(
        _ request: ModelFileRequest, at destination: URL, transport: ModelFileTransport, transfer: Transfer?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        let manager = FileManager.default
        let cache = transport.cache
        if isValid(destination, request: request, cache: cache) { return destination }
        guard !request.sources.isEmpty else { throw ModelFileDownloadError.noSources }
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sources = transfer == nil ? await transport.orderedSources(request.sources) : request.sources
        let download: Transfer =
            transfer ?? { url, staging, progress in
                try await transport.download(url, to: staging, progress: progress)
            }
        var lastError: any Error = ModelFileDownloadError.noSources
        for (index, source) in sources.enumerated() {
            let staging = destination.deletingLastPathComponent().appendingPathComponent(
                ".download-\(UUID().uuidString)")
            defer { try? manager.removeItem(at: staging) }
            do {
                try Task.checkCancellation()
                let hubDirectory = transport.hubDirectory(for: source)
                let hadHubCache = manager.fileExists(atPath: hubDirectory.path)
                let report: ProgressHandler = {
                    progress(ModelFileProgress(completed: $0.completed, total: request.size ?? $0.total))
                }
                if index > 0 { report(ModelFileProgress()) }
                try await download(source, staging, report)
                try Task.checkCancellation()
                if !isValid(staging, request: request, cache: cache), hadHubCache {
                    // Retry once after evicting a corrupt SDK cache entry, before
                    // falling back to another source. Completed models are untouched.
                    try? manager.removeItem(at: hubDirectory)
                    try? manager.removeItem(at: staging)
                    report(ModelFileProgress())
                    try await download(source, staging, report)
                    try Task.checkCancellation()
                }
                guard isValid(staging, request: request, cache: cache) else {
                    try? manager.removeItem(at: hubDirectory)
                    throw ModelFileDownloadError.invalidFile(destination)
                }
                let size = try staging.resourceValues(forKeys: [.fileSizeKey]).fileSize!
                guard rename(staging.path, destination.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                let receipt = receiptURL(destination, cache: cache)
                try manager.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
                // The validated model remains usable even if metadata cannot be cached.
                try? JSONEncoder().encode(
                    Receipt(
                        source: request.sources.first(where: { $0.host == "huggingface.co" }) ?? request.sources.first,
                        size: Int64(size))
                ).write(to: receipt, options: .atomic)
                if transfer == nil { await transport.recordSuccess(source, among: request.sources) }
                return destination
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                lastError = error
            }
        }
        throw lastError
    }
}

nonisolated enum ModelDownloadLock {
    static func withLock<T: Sendable>(
        key: String, cache: URL, operation: @Sendable () async throws -> T
    ) async throws -> T {
        let directory = cache.appendingPathComponent("locks", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(
            directory.appendingPathComponent(ModelFileDownloader.digest(key)).path, O_CREAT | O_RDWR, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { flock(descriptor, LOCK_UN); close(descriptor) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        return try await operation()
    }
}
