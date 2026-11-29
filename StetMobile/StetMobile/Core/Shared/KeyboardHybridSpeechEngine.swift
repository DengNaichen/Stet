import Foundation
import Speech
import StetCore

/// Keyboard-side hybrid speech engine:
/// 1. Attempts iOS 26 `SpeechAnalyzer` (`AppleSpeechDictationEngine`), including per-bundle-ID
///    `AssetInventory.reserve(locale:)` when needed.
/// 2. If `SpeechAnalyzer` / `AssetInventory` is unavailable in the keyboard extension sandbox,
///    transparently falls back to `LegacySFSpeechDictationEngine` (`SFSpeechRecognizer`).
@MainActor
final class KeyboardHybridSpeechEngine: @MainActor ASREngine, MobileASREngineFailureReporting,
    MobileASREngineRoutingReporting
{
    let name = "Apple Speech"
    let resultStream: AsyncStream<ASRResult>
    let failureStream: AsyncStream<MobileASREngineFailure>
    var onVolumeUpdate: ((Float) -> Void)?

    private let settingsStore: SpeechRecognitionSettingsStore
    private let audioCapture: any ASRAudioCapturing
    private let analyzerEngine: AppleSpeechDictationEngine
    private let legacyEngine: LegacySFSpeechDictationEngine
    private let resultContinuation: AsyncStream<ASRResult>.Continuation
    private let failureContinuation: AsyncStream<MobileASREngineFailure>.Continuation

    private enum ActiveBackend {
        case analyzer
        case legacy
    }

    private var activeBackend: ActiveBackend?
    private var forwardTasks: [Task<Void, Never>] = []
    private var isTornDown = false

    init(
        settingsStore: SpeechRecognitionSettingsStore,
        dictionary: any DictionaryTermsProviding = AppGroupDictionaryReader(),
        audioCapture: any ASRAudioCapturing
    ) {
        self.settingsStore = settingsStore
        self.audioCapture = audioCapture
        self.analyzerEngine = AppleSpeechDictationEngine(
            settingsStore: settingsStore,
            dictionary: dictionary,
            audioCapture: audioCapture,
            allowsAssetDownload: false
        )
        self.legacyEngine = LegacySFSpeechDictationEngine(
            settingsStore: settingsStore,
            dictionary: dictionary,
            audioCapture: audioCapture
        )
        (resultStream, resultContinuation) = AsyncStream.makeStream()
        (failureStream, failureContinuation) = AsyncStream.makeStream()

        analyzerEngine.onVolumeUpdate = { [weak self] level in
            self?.onVolumeUpdate?(level)
        }
        legacyEngine.onVolumeUpdate = { [weak self] level in
            self?.onVolumeUpdate?(level)
        }

        startForwardingStreams()
    }

    func prepare() async throws {
        guard !isTornDown else { throw CancellationError() }
        try await audioCapture.prepare()
        await logEnvironmentDiagnostics()
    }

    func start(sessionId: String) async throws {
        guard !isTornDown else { throw CancellationError() }
        cancel()

        let analyzerReady = await tryPrepareAnalyzerAssetInExtension()
        try Task.checkCancellation()
        if analyzerReady {
            do {
                activeBackend = .analyzer
                try await analyzerEngine.start(sessionId: sessionId)
                KeyboardDiagnosticLog.record("hybrid_start backend=SpeechAnalyzer session=\(sessionId.prefix(8))")
                return
            } catch {
                KeyboardDiagnosticLog.record(
                    "hybrid_analyzer_start_failed error=\(error.localizedDescription)"
                )
                analyzerEngine.cancel()
                try Task.checkCancellation()
                activeBackend = nil
            }
        }

        KeyboardDiagnosticLog.record("hybrid_fallback backend=SFSpeechRecognizer session=\(sessionId.prefix(8))")
        activeBackend = .legacy
        do {
            try await legacyEngine.start(sessionId: sessionId)
        } catch {
            activeBackend = nil
            KeyboardDiagnosticLog.record("hybrid_legacy_start_failed error=\(error.localizedDescription)")
            throw error
        }
    }

    func stop() {
        switch activeBackend {
        case .analyzer:
            analyzerEngine.stop()
        case .legacy:
            legacyEngine.stop()
        case nil:
            audioCapture.stop()
        }
    }

    func cancel() {
        switch activeBackend {
        case .analyzer: analyzerEngine.cancel()
        case .legacy: legacyEngine.cancel()
        case nil: break
        }
        activeBackend = nil
    }

    func routingTelemetry(for sessionId: String) -> DictationRoutingTelemetry? {
        analyzerEngine.routingTelemetry(for: sessionId)
    }

    func resetAudio() async throws {
        cancel()
        try await audioCapture.reset()
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        for task in forwardTasks {
            task.cancel()
        }
        forwardTasks.removeAll()
        activeBackend = nil
        analyzerEngine.teardown()
        legacyEngine.teardown()
        resultContinuation.finish()
        failureContinuation.finish()
    }

    // MARK: - Private

    private func startForwardingStreams() {
        let analyzerResults = analyzerEngine.resultStream
        let legacyResults = legacyEngine.resultStream
        let analyzerFailures = analyzerEngine.failureStream
        let legacyFailures = legacyEngine.failureStream

        forwardTasks = [
            Task { @MainActor [weak self] in
                for await result in analyzerResults {
                    guard !Task.isCancelled else { break }
                    if result.isFinal { self?.activeBackend = nil }
                    self?.resultContinuation.yield(result)
                }
            },
            Task { @MainActor [weak self] in
                for await result in legacyResults {
                    guard !Task.isCancelled else { break }
                    if result.isFinal { self?.activeBackend = nil }
                    self?.resultContinuation.yield(result)
                }
            },
            Task { @MainActor [weak self] in
                for await failure in analyzerFailures {
                    guard !Task.isCancelled else { break }
                    self?.activeBackend = nil
                    KeyboardDiagnosticLog.record("analyzer_runtime_failure message=\(failure.message)")
                    self?.failureContinuation.yield(failure)
                }
            },
            Task { @MainActor [weak self] in
                for await failure in legacyFailures {
                    guard !Task.isCancelled else { break }
                    self?.activeBackend = nil
                    KeyboardDiagnosticLog.record("legacy_runtime_failure message=\(failure.message)")
                    self?.failureContinuation.yield(failure)
                }
            },
        ]
    }

    private func tryPrepareAnalyzerAssetInExtension() async -> Bool {
        let language = settingsStore.selectedLanguage
        let backend = settingsStore.selectedBackend
        do {
            let locale = try await settingsStore.resolvedLocale()
            let initialStatus = await Self.moduleStatus(locale: locale, backend: backend)
            let reserved = await AssetInventory.reservedLocales.map(\.identifier)
            KeyboardDiagnosticLog.record(
                "asset_check lang=\(language.rawValue) backend=\(backend.rawValue) status=\(Self.describe(initialStatus)) reserved=\(reserved.joined(separator: ","))"
            )
            if initialStatus == .installed {
                return true
            }
            if initialStatus == .supported {
                do {
                    let didReserve = try await AssetInventory.reserve(locale: locale)
                    let afterReserve = await Self.moduleStatus(locale: locale, backend: backend)
                    KeyboardDiagnosticLog.record(
                        "asset_reserve locale=\(locale.identifier) ok=\(didReserve) after=\(Self.describe(afterReserve))"
                    )
                    if afterReserve == .installed {
                        return true
                    }
                } catch {
                    KeyboardDiagnosticLog.record("asset_reserve_failed error=\(error.localizedDescription)")
                }
            }
            return false
        } catch {
            KeyboardDiagnosticLog.record("asset_resolve_failed error=\(error.localizedDescription)")
            return false
        }
    }

    private func logEnvironmentDiagnostics() async {
        let language = settingsStore.selectedLanguage
        let backend = settingsStore.selectedBackend
        let sfAuth = SFSpeechRecognizer.authorizationStatus().rawValue
        let sfRecognizer = SFSpeechRecognizer(locale: Locale(identifier: language.localeIdentifier))
        let sfAvailable = sfRecognizer?.isAvailable ?? false
        let sfOnDevice = sfRecognizer?.supportsOnDeviceRecognition ?? false
        KeyboardDiagnosticLog.record(
            "env_prepare lang=\(language.rawValue) backend=\(backend.rawValue) sf_auth=\(sfAuth) sf_avail=\(sfAvailable) sf_on_device=\(sfOnDevice)"
        )
    }

    private static func moduleStatus(
        locale: Locale,
        backend: AppleSpeechTranscriberBackend
    ) async -> AssetInventory.Status {
        let modules = AppleSpeechModule(locale: locale, backend: backend, mode: .streaming).modules
        return await AssetInventory.status(forModules: modules)
    }

    private static func describe(_ status: AssetInventory.Status) -> String {
        switch status {
        case .installed: "installed"
        case .supported: "supported"
        case .downloading: "downloading"
        case .unsupported: "unsupported"
        @unknown default: "unknown"
        }
    }
}
