import Foundation
import HuggingFace

/// Hub caching is used only for HF-compatible endpoints. ModelScope and GitHub
/// are ordinary downloads, with Foundation resume data retained across retries.
nonisolated struct ModelFileTransport: Sendable {
    static var defaultCache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Stet/ModelDownloads", isDirectory: true)
    }

    let cache: URL
    let stallTimeout: Duration
    private let mirrors = ModelMirrorRace()

    struct HubFile: Equatable, Sendable {
        let host: URL
        let repository: String
        let revision: String
        let path: String

        init?(_ url: URL) {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                let hostname = components.host, ["huggingface.co", "hf-mirror.com"].contains(hostname),
                components.query == nil
            else { return nil }
            let pieces = components.percentEncodedPath.split(separator: "/")
                .map { String($0).removingPercentEncoding ?? String($0) }
            guard pieces.count >= 5, pieces[2] == "resolve",
                let host = URL(string: "https://\(hostname)")
            else { return nil }
            self.host = host
            repository = pieces[0] + "/" + pieces[1]
            revision = pieces[3]
            path = pieces[4...].joined(separator: "/")
        }
    }

    func hubDirectory(for url: URL) -> URL {
        cache.appendingPathComponent("hub/\(ModelFileDownloader.digest(url.absoluteString))")
    }

    private func resumeURL(for url: URL) -> URL {
        cache.appendingPathComponent("resume/\(ModelFileDownloader.digest(url.absoluteString)).data")
    }

    func orderedSources(_ sources: [URL]) async -> [URL] {
        guard sources.count > 1 else { return sources }
        // Prefer a local Hub snapshot or a resumable transfer before opening new connections.
        let cached = sources.filter { url in
            guard let file = HubFile(url), let repo = Repo.ID(rawValue: file.repository) else { return false }
            return HubCache(cacheDirectory: hubDirectory(for: url)).cachedFilePath(
                repo: repo, kind: .model, revision: file.revision, filename: file.path) != nil
        }
        if !cached.isEmpty { return cached + sources.filter { !cached.contains($0) } }
        return await mirrors.order(
            sources,
            hasResumeData: {
                FileManager.default.fileExists(atPath: resumeURL(for: $0).path)
            })
    }

    func recordSuccess(_ source: URL, among sources: [URL]) async {
        guard sources.count > 1 else { return }
        await mirrors.recordSuccess(source, among: sources)
    }

    func download(
        _ url: URL, to destination: URL, progress: @escaping ModelFileDownloader.ProgressHandler
    ) async throws {
        try await ModelDownloadLock.withLock(key: "source:\(url.absoluteString)", cache: cache) {
            try await downloadLocked(url, to: destination, progress: progress)
        }
    }

    private func downloadLocked(
        _ url: URL, to destination: URL, progress: @escaping ModelFileDownloader.ProgressHandler
    ) async throws {
        let resume = resumeURL(for: url)
        let hubFile = HubFile(url)
        let hubCache = HubCache(cacheDirectory: hubDirectory(for: url))
        if let file = hubFile, let repo = Repo.ID(rawValue: file.repository) {
            let client = HubClient(host: file.host, bearerToken: nil, cache: hubCache)
            if (try? await client.downloadFile(
                at: file.path, from: repo, to: destination, revision: file.revision, localFilesOnly: true)) != nil
            {
                return
            }
        }
        try Task.checkCancellation()
        do {
            let metadata = try await transfer(url, to: destination, resume: resume, progress: progress)
            try Task.checkCancellation()
            if let file = hubFile, let repo = Repo.ID(rawValue: file.repository), let etag = metadata.etag {
                let pinned = file.revision.count == 40 && file.revision.allSatisfy(\.isHexDigit)
                if let commit = metadata.commit ?? (pinned ? file.revision : nil) {
                    try? await hubCache.storeFile(
                        at: destination, repo: repo, kind: .model, revision: commit, filename: file.path, etag: etag,
                        ref: file.revision == commit ? nil : file.revision)
                }
            }
            try? FileManager.default.removeItem(at: resume)
        } catch {
            if let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                try FileManager.default.createDirectory(
                    at: resume.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: resume, options: .atomic)
            }
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func transfer(
        _ url: URL, to destination: URL, resume: URL, progress: @escaping ModelFileDownloader.ProgressHandler
    ) async throws -> ModelDownloadMetadata {
        if let data = try? Data(contentsOf: resume) {
            do {
                return try await rawDownload(url, to: destination, resumeData: data, progress: progress)
            } catch {
                try Task.checkCancellation()
                let failure = error as NSError
                // Keep newly produced resume data and let a stalled connection fall back to another mirror.
                if failure.userInfo[NSURLSessionDownloadTaskResumeData] != nil { throw error }
                try? FileManager.default.removeItem(at: resume)
                if failure.domain == NSURLErrorDomain, failure.code == URLError.timedOut.rawValue { throw error }
            }
        }
        return try await rawDownload(url, to: destination, resumeData: nil, progress: progress)
    }

    private func rawDownload(
        _ url: URL, to destination: URL, resumeData: Data?, progress: @escaping ModelFileDownloader.ProgressHandler
    ) async throws -> ModelDownloadMetadata {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 1800
        let delegate = ModelDownloadDelegate(url: url, destination: destination, progress: progress)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let watchdog = Task {
            await delegate.watchForStall(after: stallTimeout)
        }
        defer {
            watchdog.cancel()
            session.invalidateAndCancel()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(session: session, resumeData: resumeData, continuation: continuation)
            }
        } onCancel: {
            delegate.interrupt(.cancelled)
        }
    }
}

private nonisolated struct ModelDownloadMetadata: Sendable {
    var etag: String?
    var commit: String?

    mutating func capture(_ response: HTTPURLResponse) {
        etag = etag ?? response.value(forHTTPHeaderField: "X-Linked-Etag") ?? response.value(forHTTPHeaderField: "ETag")
        commit = commit ?? response.value(forHTTPHeaderField: "X-Repo-Commit")
    }
}

/// A session has one delegate and one task. Cancellation owns completion once
/// requested, so a retry cannot read the resume file before its atomic write.
private nonisolated final class ModelDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let url: URL
    private let destination: URL
    private let progress: ModelFileDownloader.ProgressHandler
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<ModelDownloadMetadata, any Error>?
    private var interruption: URLError.Code?
    private var lastWrite = ContinuousClock.now
    private var resumed = false
    private var metadata = ModelDownloadMetadata()
    private var fileResult: Result<ModelDownloadMetadata, any Error>?

    init(url: URL, destination: URL, progress: @escaping ModelFileDownloader.ProgressHandler) {
        self.url = url
        self.destination = destination
        self.progress = progress
    }

    func start(
        session: URLSession, resumeData: Data?,
        continuation: CheckedContinuation<ModelDownloadMetadata, any Error>
    ) {
        lock.withLock {
            guard interruption == nil else {
                continuation.resume(throwing: CancellationError())
                return
            }
            let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
            self.continuation = continuation
            self.task = task
            resumed = resumeData != nil
            lastWrite = .now
            task.resume()
        }
    }

    func watchForStall(after timeout: Duration) async {
        while !Task.isCancelled {
            let deadline = lock.withLock { lastWrite + timeout }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            interrupt(.timedOut, ifIdleFor: timeout)
            if lock.withLock({ interruption != nil || task == nil || fileResult != nil }) { return }
        }
    }

    func interrupt(_ code: URLError.Code, ifIdleFor timeout: Duration? = nil) {
        let download = lock.withLock { () -> URLSessionDownloadTask? in
            guard interruption == nil else { return nil }
            if let timeout {
                guard task != nil, fileResult == nil, ContinuousClock.now >= lastWrite + timeout else { return nil }
            }
            interruption = code
            return task
        }
        download?.cancel { data in
            var info: [String: Any] = [:]
            if let data { info[NSURLSessionDownloadTaskResumeData] = data }
            self.complete(
                .failure(NSError(domain: NSURLErrorDomain, code: code.rawValue, userInfo: info)),
                interrupted: true)
        }
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        lock.withLock { metadata.capture(response) }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let active = lock.withLock {
            guard interruption == nil else { return false }
            if bytesWritten > 0 { lastWrite = .now }
            return true
        }
        if active {
            progress(ModelFileProgress(completed: totalBytesWritten, total: totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.withLock {
            guard interruption == nil else { return }
            fileResult = Result {
                let response = downloadTask.response as? HTTPURLResponse
                guard let response, response.statusCode == 200 || (resumed && response.statusCode == 206) else {
                    throw ModelFileDownloadError.invalidResponse(url, response?.statusCode)
                }
                // Foundation removes its temporary file when this delegate method returns.
                try FileManager.default.moveItem(at: location, to: destination)
                metadata.capture(response)
                return metadata
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result =
            error.map { Result<ModelDownloadMetadata, any Error>.failure($0) }
            ?? lock.withLock { fileResult }
            ?? .failure(URLError(.badServerResponse))
        complete(result)
    }

    private func complete(_ result: Result<ModelDownloadMetadata, any Error>, interrupted: Bool = false) {
        let pending = lock.withLock { () -> CheckedContinuation<ModelDownloadMetadata, any Error>? in
            guard interruption == nil || interrupted else { return nil }
            let pending = continuation
            continuation = nil
            task = nil
            return pending
        }
        pending?.resume(with: result)
    }
}

private actor ModelMirrorRace {
    private struct Preference {
        let origin: String
        let expires: ContinuousClock.Instant
    }

    private var preferences: [Set<String>: Preference] = [:]

    func order(_ sources: [URL], hasResumeData: @Sendable (URL) -> Bool) async -> [URL] {
        guard sources.count > 1 else { return sources }
        let key = Set(sources.map(Self.origin))
        let now = ContinuousClock.now
        preferences = preferences.filter { $0.value.expires > now }
        let preferred = preferences[key]?.origin
        let winner: URL?
        if let cached = sources.first(where: { Self.origin($0) == preferred }) ?? sources.first(where: hasResumeData) {
            winner = cached
        } else {
            winner = await Self.race(sources)
        }
        guard let winner else { return sources }
        return [winner] + sources.filter { $0 != winner }
    }

    func recordSuccess(_ source: URL, among sources: [URL]) {
        preferences[Set(sources.map(Self.origin))] = Preference(
            origin: Self.origin(source), expires: .now + .seconds(120))
    }

    private nonisolated static func origin(_ url: URL) -> String {
        "\(url.scheme ?? "")://\(url.host ?? ""):\(url.port ?? 0)"
    }

    private nonisolated static func race(_ sources: [URL]) async -> URL? {
        await withTaskGroup(of: URL?.self) { probes in
            for source in sources {
                probes.addTask { await probe(source) ? source : nil }
            }
            for await result in probes {
                if let result {
                    probes.cancelAll()
                    return result
                }
            }
            return nil
        }
    }

    private nonisolated static func probe(_ url: URL) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-65535", forHTTPHeaderField: "Range")
        return await withTaskCancellationHandler {
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, [200, 206].contains(http.statusCode) else {
                    return false
                }
                var body = bytes.makeAsyncIterator()
                return try await body.next() != nil
            } catch {
                return false
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }
}
