import Foundation
import OSLog
import UIKit
import WebKit

nonisolated enum WebAudioCaptureError: Error, LocalizedError, Sendable, Equatable {
    case notAttached
    case webViewNotReady
    case startTimedOut
    case captureFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAttached:
            "Keyboard audio view is not attached."
        case .webViewNotReady:
            "Keyboard audio engine is not ready yet. Please try again."
        case .startTimedOut:
            "Microphone capture timed out while starting."
        case .captureFailed(let reason):
            "Microphone capture failed: \(reason)"
        }
    }
}

nonisolated enum WebAudioPCMDecoder {
    /// Converts base64-encoded 16 kHz mono Int16 little-endian PCM bytes and an RMS amplitude
    /// into an `ASRAudioFrame` matching the native `AVAudioEngine` pipeline's level scaling.
    static func decodeFrame(base64PCM: String, rms: Float) -> ASRAudioFrame? {
        guard let data = Data(base64Encoded: base64PCM), data.count >= 2 else {
            return nil
        }

        let sampleCount = data.count / MemoryLayout<Int16>.size
        var samples = [Float]()
        samples.reserveCapacity(sampleCount)

        data.withUnsafeBytes { rawBuffer in
            let int16Buffer = rawBuffer.bindMemory(to: Int16.self)
            for index in 0..<sampleCount {
                let sample = Int16(littleEndian: int16Buffer[index])
                samples.append(Float(sample) / 32_768.0)
            }
        }

        guard !samples.isEmpty else { return nil }
        let normalizedLevel = rms.isFinite ? min(max(rms * 15.0, 0), 1) : 0
        return ASRAudioFrame(samples: samples, level: normalizedLevel)
    }
}

/// Captures microphone audio directly inside an iOS custom keyboard extension by hosting an
/// invisible 1×1 `WKWebView` that runs `navigator.mediaDevices.getUserMedia` in WebKit's own
/// WebContent/GPU processes.
///
/// The `AudioContext` is created lazily on `start(handler:)` and closed on `stop()`, so merely
/// displaying the keyboard never grabs audio focus or switches Bluetooth routes.
nonisolated final class WebAudioCapture: NSObject, ASRAudioCapturing, @unchecked Sendable {
    static let sampleRate: Double = ASRAudioFrame.sampleRate

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile.StetKeyboard",
        category: "WebAudioCapture"
    )
    private static let messageHandlerName = "capture"
    private static let secureContextBaseURL = URL(string: "https://keyboard-dictation.invalid/")!

    private let gateLock = NSLock()
    private var frameHandler: ASRAudioFrameHandler?

    @MainActor private var webView: WKWebView?
    @MainActor private var isAttached = false
    @MainActor private var isPageReady = false
    @MainActor private var isCapturing = false
    @MainActor private var heartbeatTimer: Timer?
    @MainActor private var readyWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    @MainActor private var startWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    @MainActor
    func attach(to parentView: UIView) {
        if let existing = webView {
            if existing.superview !== parentView {
                parentView.addSubview(existing)
                parentView.sendSubviewToBack(existing)
            }
            isAttached = true
            return
        }

        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(WeakCaptureMessageHandler(self), name: Self.messageHandlerName)

        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
        view.uiDelegate = self
        view.navigationDelegate = self
        // Keep the web view in the window with non-zero alpha so WebKit does not throttle capture.
        view.alpha = 0.01
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true

        parentView.addSubview(view)
        parentView.sendSubviewToBack(view)

        webView = view
        isAttached = true
        isPageReady = false
        loadCapturePage(in: view)
    }

    func prepare() async throws {
        try await waitForPageReady(timeoutSeconds: 5.0)
    }

    func start(handler: @escaping ASRAudioFrameHandler) async throws {
        try gateLock.withLock {
            guard frameHandler == nil else {
                throw ASRAudioCaptureError.consumerAlreadyActive
            }
            frameHandler = handler
        }

        do {
            try await waitForPageReady(timeoutSeconds: 5.0)
            try await startWebCapture(timeoutSeconds: 6.0)
        } catch {
            clearFrameHandler()
            Task { @MainActor [weak self] in
                self?.stopWebCaptureOnMain()
            }
            throw error
        }
    }

    func stop() {
        clearFrameHandler()
        Task { @MainActor [weak self] in
            self?.stopWebCaptureOnMain()
        }
    }

    func reset() async throws {
        clearFrameHandler()
        await MainActor.run {
            self.stopWebCaptureOnMain()
            self.isPageReady = false
            if let webView = self.webView {
                self.loadCapturePage(in: webView)
            }
        }
        try await waitForPageReady(timeoutSeconds: 5.0)
    }

    func teardown() {
        clearFrameHandler()
        Task { @MainActor [weak self] in
            self?.teardownOnMain()
        }
    }

    // MARK: - Private Synchronization

    private func clearFrameHandler() {
        gateLock.withLock {
            frameHandler = nil
        }
    }

    private func deliver(_ result: Result<ASRAudioFrame, ASRAudioCaptureError>) {
        let handler = gateLock.withLock { frameHandler }
        handler?(result)
    }

    @MainActor
    private func loadCapturePage(in webView: WKWebView) {
        webView.loadHTMLString(Self.captureHTML, baseURL: Self.secureContextBaseURL)
    }

    private func waitForPageReady(timeoutSeconds: Double) async throws {
        let alreadyReady = await MainActor.run { () -> Bool in
            guard isAttached, webView != nil else { return false }
            return isPageReady
        }
        if alreadyReady { return }

        let attached = await MainActor.run { isAttached && webView != nil }
        guard attached else {
            throw WebAudioCaptureError.notAttached
        }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                Task { @MainActor [weak self] in
                    guard let self else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if self.isPageReady {
                        continuation.resume()
                        return
                    }
                    self.readyWaiters[waiterID] = continuation
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(timeoutSeconds))
                        self?.failReadyWaiter(id: waiterID, error: WebAudioCaptureError.webViewNotReady)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failReadyWaiter(id: waiterID, error: CancellationError())
            }
        }
    }

    private func startWebCapture(timeoutSeconds: Double) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                Task { @MainActor [weak self] in
                    guard let self, let webView = self.webView, self.isPageReady else {
                        continuation.resume(throwing: WebAudioCaptureError.webViewNotReady)
                        return
                    }
                    self.isCapturing = true
                    self.startWaiters[waiterID] = continuation
                    self.startHeartbeatTimer()

                    webView.evaluateJavaScript("startCapture(); 0") { [weak self] _, error in
                        guard let error else { return }
                        Task { @MainActor [weak self] in
                            self?.handleStartFailureOnMain(
                                reason: error.localizedDescription
                            )
                        }
                    }

                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(timeoutSeconds))
                        self?.failStartWaiter(id: waiterID, error: WebAudioCaptureError.startTimedOut)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failStartWaiter(id: waiterID, error: CancellationError())
                self?.stopWebCaptureOnMain()
            }
        }
    }

    @MainActor
    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isCapturing else { return }
                self.webView?.evaluateJavaScript("captureHeartbeat(); 0", completionHandler: nil)
            }
        }
    }

    @MainActor
    private func stopHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    @MainActor
    private func stopWebCaptureOnMain() {
        stopHeartbeatTimer()
        let wasCapturing = isCapturing
        isCapturing = false
        failAllStartWaiters(error: CancellationError())
        if wasCapturing {
            webView?.evaluateJavaScript("stopCapture(); 0", completionHandler: nil)
        }
    }

    @MainActor
    private func teardownOnMain() {
        stopWebCaptureOnMain()
        failAllReadyWaiters(error: CancellationError())
        if let webView {
            webView.stopLoading()
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            webView.removeFromSuperview()
        }
        webView = nil
        isAttached = false
        isPageReady = false
    }

    @MainActor
    private func failReadyWaiter(id: UUID, error: any Error) {
        guard let continuation = readyWaiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    @MainActor
    private func failAllReadyWaiters(error: any Error) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    @MainActor
    private func resolveAllReadyWaiters() {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    @MainActor
    private func failStartWaiter(id: UUID, error: any Error) {
        guard let continuation = startWaiters.removeValue(forKey: id) else { return }
        continuation.resume(throwing: error)
    }

    @MainActor
    private func failAllStartWaiters(error: any Error) {
        let waiters = startWaiters.values
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }

    @MainActor
    private func resolveAllStartWaiters() {
        let waiters = startWaiters.values
        startWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    @MainActor
    private func handleStartFailureOnMain(reason: String) {
        stopHeartbeatTimer()
        isCapturing = false
        let error = WebAudioCaptureError.captureFailed(reason)
        if !startWaiters.isEmpty {
            failAllStartWaiters(error: error)
        } else {
            deliver(.failure(.audioUnavailable))
            clearFrameHandler()
        }
    }

    @MainActor
    fileprivate func handleScriptMessage(_ body: Any) {
        guard let message = body as? [String: Any], let type = message["type"] as? String else {
            return
        }

        switch type {
        case "ready":
            isPageReady = true
            Self.logger.debug("event=web_audio_page_ready")
            KeyboardDiagnosticLog.record("web_audio_page_ready")
            resolveAllReadyWaiters()

        case "started":
            let rate = (message["sampleRate"] as? NSNumber)?.doubleValue ?? 0
            Self.logger.info("event=web_audio_capture_started native_sample_rate=\(rate, privacy: .public)")
            KeyboardDiagnosticLog.record("web_audio_started native_rate=\(Int(rate))")
            resolveAllStartWaiters()

        case "audio":
            guard isCapturing,
                let base64 = message["data"] as? String
            else { return }
            let rms = (message["rms"] as? NSNumber)?.floatValue ?? 0
            if let frame = WebAudioPCMDecoder.decodeFrame(base64PCM: base64, rms: rms) {
                deliver(.success(frame))
            }

        case "interrupted", "failed":
            let reason = message["reason"] as? String ?? "unknown"
            Self.logger.error(
                "event=web_audio_capture_\(type, privacy: .public) reason=\(reason, privacy: .public)"
            )
            KeyboardDiagnosticLog.record("web_audio_\(type) reason=\(reason)")
            handleStartFailureOnMain(reason: reason)

        default:
            break
        }
    }

    // MARK: - Inline Capture Page

    private static let captureHTML = """
        <!doctype html><html><body><script>
        const targetRate = \(Int(sampleRate));
        const post = message => window.webkit.messageHandlers.\(messageHandlerName).postMessage(message);
        const encode = samples => {
          const bytes = new Uint8Array(samples.buffer, 0, samples.length * 2);
          let binary = '';
          for (let i = 0; i < bytes.length; i += 0x8000) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          }
          return btoa(binary);
        };
        let lastHeartbeat = performance.now();
        window.captureHeartbeat = () => { lastHeartbeat = performance.now(); };
        let activeCleanup = () => {};
        window.stopCapture = () => { activeCleanup(); };
        window.addEventListener('pagehide', () => { activeCleanup(); });
        window.startCapture = async () => {
          activeCleanup();
          let stopping = false, stream, context, source, processor, sink, watchdog;
          const audioSession = navigator.audioSession;
          const previousType = audioSession?.type ?? 'auto';
          const cleanup = () => {
            if (stopping) return;
            stopping = true;
            clearInterval(watchdog);
            if (processor) { processor.onaudioprocess = null; try { processor.disconnect(); } catch (_) {} }
            if (source) { try { source.disconnect(); } catch (_) {} }
            if (sink) { try { sink.disconnect(); } catch (_) {} }
            if (stream) { stream.getTracks().forEach(track => { track.onended = null; track.stop(); }); }
            if (context) { context.onstatechange = null; context.close().catch(() => {}); }
            if (audioSession) {
              audioSession.onstatechange = null;
              try { audioSession.type = previousType; } catch (_) {}
            }
            if (activeCleanup === cleanup) { activeCleanup = () => {}; }
          };
          const interrupted = reason => {
            if (stopping) return;
            cleanup();
            post({ type: 'interrupted', reason });
          };
          activeCleanup = cleanup;
          try {
            try { if (audioSession) audioSession.type = 'play-and-record'; } catch (_) {}
            stream = await navigator.mediaDevices.getUserMedia({
              audio: { echoCancellation: true, noiseSuppression: true, autoGainControl: true },
            });
            if (stopping) { stream.getTracks().forEach(track => track.stop()); return; }
            const track = stream.getAudioTracks()[0];
            if (!track) { throw new Error('No audio track returned by getUserMedia'); }
            track.onended = () => interrupted('track-ended');
            context = new AudioContext({ latencyHint: 'interactive' });
            await context.resume();
            if (stopping) { cleanup(); return; }
            processor = context.createScriptProcessor(1024, 1, 1);
            sink = context.createGain();
            sink.gain.value = 0;
            processor.connect(sink);
            sink.connect(context.destination);
            source = context.createMediaStreamSource(stream);
            source.connect(processor);
            context.onstatechange = () => { if (context.state !== 'running') interrupted('context-' + context.state); };
            if (audioSession) {
              audioSession.onstatechange = () => {
                if (audioSession.state === 'interrupted') interrupted('audio-session-interrupted');
              };
            }
            lastHeartbeat = performance.now();
            watchdog = setInterval(() => {
              if (performance.now() - lastHeartbeat > 3000) interrupted('native-heartbeat-expired');
            }, 500);
            const step = context.sampleRate / targetRate;
            let position = 0, sum = 0, count = 0;
            processor.onaudioprocess = event => {
              if (stopping) return;
              const input = event.inputBuffer.getChannelData(0);
              const output = new Int16Array(Math.ceil(input.length / step) + 1);
              let written = 0, energy = 0;
              for (let i = 0; i < input.length; i++) {
                const sample = input[i];
                energy += sample * sample;
                sum += sample;
                count += 1;
                position += 1;
                if (position >= step) {
                  position -= step;
                  output[written++] = Math.max(-1, Math.min(1, sum / count)) * 32767;
                  sum = 0;
                  count = 0;
                }
              }
              if (written > 0) {
                post({
                  type: 'audio',
                  data: encode(output.subarray(0, written)),
                  rms: Math.sqrt(energy / input.length),
                });
              }
            };
            post({ type: 'started', sampleRate: context.sampleRate });
          } catch (error) {
            if (stopping) return;
            cleanup();
            post({ type: 'failed', reason: (error?.name ?? 'Error') + ': ' + (error?.message ?? String(error)) });
          }
        };
        post({ type: 'ready' });
        </script></body></html>
        """
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    @MainActor
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone ? .grant : .deny)
    }

    @MainActor
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.logger.error("event=web_content_process_terminated")
        KeyboardDiagnosticLog.record("web_audio_process_terminated")
        isPageReady = false
        handleStartFailureOnMain(reason: "web content process terminated")
        loadCapturePage(in: webView)
    }
}

private final class WeakCaptureMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WebAudioCapture?

    init(_ target: WebAudioCapture) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            target?.handleScriptMessage(message.body)
        }
    }
}
