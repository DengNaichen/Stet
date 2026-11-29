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
/// The `AudioContext` is created on demand and closed on stop, so merely
/// displaying the keyboard never grabs audio focus or switches Bluetooth routes.
@MainActor
final class WebAudioCapture: NSObject, KeyboardAudioCapturing {
    static let sampleRate: Double = ASRAudioFrame.sampleRate

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "NaichengDeng.StetMobile.StetKeyboard",
        category: "WebAudioCapture"
    )
    private static let messageHandlerName = "capture"
    private static let secureContextBaseURL = URL(string: "https://keyboard-dictation.invalid/")!

    private final class Capture {
        let generation: UUID
        let handler: KeyboardAudioHandler
        var startWaiter: CheckedContinuation<Void, any Error>?
        var didRequestStart = false

        init(generation: UUID, handler: @escaping KeyboardAudioHandler) {
            self.generation = generation
            self.handler = handler
        }
    }

    private var webView: WKWebView?
    private var pageID = UUID()
    private var isPageReady = false
    private var activeCapture: Capture?
    private var heartbeatTimer: Timer?
    private var readyWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]

    func attach(to parentView: UIView) {
        if let existing = webView {
            if existing.superview !== parentView {
                parentView.addSubview(existing)
                parentView.sendSubviewToBack(existing)
            }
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
        loadCapturePage(in: view)
    }

    func prepare() async throws {
        try await waitForPageReady(id: UUID())
    }

    private func waitForPageReady(id waiterID: UUID) async throws {
        try Task.checkCancellation()
        guard webView != nil else { throw WebAudioCaptureError.notAttached }
        if isPageReady { return }

        let timeout = Task { [weak self] in
            try await Task.sleep(for: .seconds(5))
            self?.readyWaiters.removeValue(forKey: waiterID)?.resume(throwing: WebAudioCaptureError.webViewNotReady)
        }
        defer { timeout.cancel() }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readyWaiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.readyWaiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
            }
        }
    }

    func start(generation: UUID, handler: @escaping KeyboardAudioHandler) async throws {
        try Task.checkCancellation()
        guard activeCapture == nil else { throw ASRAudioCaptureError.consumerAlreadyActive }
        let capture = Capture(generation: generation, handler: handler)
        activeCapture = capture

        do {
            try await waitForPageReady(id: generation)
            try Task.checkCancellation()
            guard activeCapture === capture else { throw CancellationError() }
            guard let webView else { throw WebAudioCaptureError.notAttached }

            let timeout = Task { [weak self, weak capture] in
                try await Task.sleep(for: .seconds(6))
                guard capture?.startWaiter != nil else { return }
                self?.finishCapture(generation: generation, error: WebAudioCaptureError.startTimedOut)
            }
            defer { timeout.cancel() }

            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    capture.startWaiter = continuation
                    capture.didRequestStart = true
                    startHeartbeat(generation: generation)
                    let script = "startCapture('\(generation.uuidString)', '\(pageID.uuidString)'); 0"
                    webView.evaluateJavaScript(script) { [weak self] _, error in
                        guard let error else { return }
                        self?.finishCapture(
                            generation: generation,
                            error: WebAudioCaptureError.captureFailed(error.localizedDescription)
                        )
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.stop(generation: generation)
                }
            }
            try Task.checkCancellation()
            guard activeCapture === capture else { throw CancellationError() }
        } catch {
            stop(generation: generation)
            throw error
        }
    }

    func stop(generation: UUID) {
        finishCapture(generation: generation, error: CancellationError())
    }

    func reset() async throws {
        if let activeCapture { stop(generation: activeCapture.generation) }
        if let webView { loadCapturePage(in: webView) }
        try await prepare()
    }

    func teardown() {
        if let activeCapture { stop(generation: activeCapture.generation) }
        resolveReadyWaiters(with: .failure(CancellationError()))
        if let webView {
            webView.stopLoading()
            webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            webView.removeFromSuperview()
        }
        webView = nil
        pageID = UUID()
        isPageReady = false
    }

    private func loadCapturePage(in webView: WKWebView) {
        isPageReady = false
        pageID = UUID()
        webView.loadHTMLString(Self.captureHTML(pageID: pageID), baseURL: Self.secureContextBaseURL)
    }

    private func startHeartbeat(generation: UUID) {
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.activeCapture?.generation == generation else { return }
                self.webView?.evaluateJavaScript(
                    "captureHeartbeat('\(generation.uuidString)'); 0", completionHandler: nil)
            }
        }
    }

    private func finishCapture(generation: UUID, error: any Error) {
        guard let capture = activeCapture, capture.generation == generation else { return }
        activeCapture = nil
        readyWaiters.removeValue(forKey: generation)?.resume(throwing: error)
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        if capture.didRequestStart {
            webView?.evaluateJavaScript("stopCapture('\(generation.uuidString)'); 0", completionHandler: nil)
        }
        if let waiter = capture.startWaiter {
            capture.startWaiter = nil
            waiter.resume(throwing: error)
        } else if !(error is CancellationError) {
            capture.handler(.failure(error))
        }
    }

    private func resolveReadyWaiters(with result: Result<Void, any Error>) {
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(with: result)
        }
    }

    fileprivate func handleScriptMessage(_ body: Any) {
        guard let message = body as? [String: Any],
            message["pageID"] as? String == pageID.uuidString,
            let type = message["type"] as? String
        else { return }

        if type == "ready" {
            isPageReady = true
            resolveReadyWaiters(with: .success(()))
            KeyboardDiagnosticLog.record("web_audio_page_ready")
            return
        }
        guard let capture = activeCapture, capture.didRequestStart,
            message["generation"] as? String == capture.generation.uuidString
        else { return }

        switch type {
        case "started":
            guard let waiter = capture.startWaiter else { return }
            capture.startWaiter = nil
            waiter.resume()
            let rate = (message["sampleRate"] as? NSNumber)?.intValue ?? 0
            KeyboardDiagnosticLog.record(
                "web_audio_started generation=\(capture.generation.uuidString.prefix(8)) native_rate=\(rate)")

        case "audio":
            guard let base64 = message["data"] as? String else { return }
            let rms = (message["rms"] as? NSNumber)?.floatValue ?? 0
            if let frame = WebAudioPCMDecoder.decodeFrame(base64PCM: base64, rms: rms) {
                capture.handler(.success(frame))
            }

        case "interrupted", "failed":
            let reason = message["reason"] as? String ?? "unknown"
            finishCapture(generation: capture.generation, error: WebAudioCaptureError.captureFailed(reason))
            KeyboardDiagnosticLog.record("web_audio_\(type) reason=\(reason)")

        default:
            break
        }
    }

    // MARK: - Inline Capture Page

    private static func captureHTML(pageID: UUID) -> String {
        """
        <!doctype html><html><body><script>
        const targetRate = \(Int(sampleRate));
        const pageID = '\(pageID.uuidString)';
        const post = message => window.webkit.messageHandlers.\(messageHandlerName).postMessage({
          ...message, pageID,
        });
        const encode = samples => {
          const bytes = new Uint8Array(samples.buffer, 0, samples.length * 2);
          let binary = '';
          for (let i = 0; i < bytes.length; i += 0x8000) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
          }
          return btoa(binary);
        };
        let lastHeartbeat = performance.now();
        let active;
        window.captureHeartbeat = generation => {
          if (active?.generation === generation) lastHeartbeat = performance.now();
        };
        window.stopCapture = generation => {
          if (active?.generation === generation) active.cleanup();
        };
        window.addEventListener('pagehide', () => { active?.cleanup(); });
        window.startCapture = async (generation, requestedPage) => {
          if (requestedPage !== pageID) return;
          active?.cleanup();
          const send = message => post({ ...message, generation });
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
            if (active?.generation === generation) active = undefined;
          };
          const interrupted = reason => {
            if (stopping) return;
            cleanup();
            send({ type: 'interrupted', reason });
          };
          active = { generation, cleanup };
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
            if (stopping) return;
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
                send({
                  type: 'audio',
                  data: encode(output.subarray(0, written)),
                  rms: Math.sqrt(energy / input.length),
                });
              }
            };
            send({ type: 'started', sampleRate: context.sampleRate });
          } catch (error) {
            if (stopping) return;
            cleanup();
            send({ type: 'failed', reason: (error?.name ?? 'Error') + ': ' + (error?.message ?? String(error)) });
          }
        };
        post({ type: 'ready' });
        </script></body></html>
        """
    }
}

extension WebAudioCapture: WKUIDelegate, WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(type == .microphone && activeCapture?.didRequestStart == true ? .grant : .deny)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Self.logger.error("event=web_content_process_terminated")
        KeyboardDiagnosticLog.record("web_audio_process_terminated")
        guard self.webView === webView else { return }
        if let capture = activeCapture {
            finishCapture(
                generation: capture.generation,
                error: WebAudioCaptureError.captureFailed("web content process terminated")
            )
        }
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
