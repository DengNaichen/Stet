@preconcurrency import AVFoundation
import Foundation
import StetCore
import os
import StetVisuals

actor MacAudioCaptureService: AudioCaptureService, AudioLevelSource {
    private nonisolated let executor = DispatchQueueSerialExecutor(
        label: "Stet.AudioCapture.control"
    )
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    private let audioLevelBridge: AudioLevelBridge
    private let audioFeatureBridge: AudioFeatureBridge
    private let macAudioFileRecorder: MacCaptureAudioFileRecorder

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet", category: "AudioCapture")

    private var recordingFileURL: URL?
    private var isRecording = false

    init() {
        let audioLevelBridge = AudioLevelBridge()
        self.audioLevelBridge = audioLevelBridge
        let audioFeatureBridge = AudioFeatureBridge()
        self.audioFeatureBridge = audioFeatureBridge
        self.macAudioFileRecorder = MacCaptureAudioFileRecorder(
            audioLevelHandler: { level in
                audioLevelBridge.emit(level)
            },
            audioFeatureHandler: { features in
                audioFeatureBridge.emit(features)
            },

            onFirstRecordedBufferWritten: {
                DictationStartupProbe.shared.record(.firstBufferWritten)
            }
        )
    }

    func makeAudioLevelStream() async -> AsyncStream<Double> {
        audioLevelBridge.makeStream()
    }

    func makeAudioFeatureStream() async -> AsyncStream<MacDictationCapsuleVisualSignals> {
        audioFeatureBridge.makeStream()
    }

    func startRecording() async throws {
        DictationRuntimeProbe.shared.markAction("startRecordingRequested")

        guard !isRecording else {
            DictationRuntimeProbe.shared.markCaptureStartError("alreadyRecording")

            throw SpeechServiceError.alreadyRecording
        }

        logger.info("Starting audio capture")
        let startRecordingStartedAt = ProcessInfo.processInfo.systemUptime
        let permissionStartedAt = ProcessInfo.processInfo.systemUptime
        let microphoneGranted = await requestMicrophonePermission()
        let microphonePermissionMs = Self.elapsedMilliseconds(since: permissionStartedAt)
        Self.logStartupTiming(
            "microphonePermissionMs=\(Self.formatMilliseconds(microphonePermissionMs)) granted=\(microphoneGranted)"
        )
        DictationStartupProbe.shared.record(
            .microphonePermissionResolved,
            note:
                "granted=\(microphoneGranted) microphonePermissionMs=\(Self.formatMilliseconds(microphonePermissionMs))"
        )
        guard microphoneGranted else {
            logger.warning("Microphone permission denied before recording start")
            DictationRuntimeProbe.shared.markCaptureStartError("permissionDenied")

            throw SpeechServiceError.microphonePermissionDenied
        }

        try Task.checkCancellation()

        let macRecordingStartedAt = ProcessInfo.processInfo.systemUptime
        let selectedInputDevice = try await startMacRecording()
        let startMacRecordingMs = Self.elapsedMilliseconds(since: macRecordingStartedAt)
        Self.logStartupTiming(
            """
            startMacRecordingMs=\(Self.formatMilliseconds(startMacRecordingMs)) \
            selectedDevice=\(selectedInputDevice?.name ?? "none") \
            transportType=\(selectedInputDevice?.transportType ?? 0)
            """
        )
        logger.info("Audio capture started successfully")
        DictationRuntimeProbe.shared.markCaptureStarted()

        let startRecordingMs = Self.elapsedMilliseconds(since: startRecordingStartedAt)
        DictationStartupProbe.shared.record(
            .audioCaptureStarted,
            note: "startRecordingMs=\(Self.formatMilliseconds(startRecordingMs))"
        )
    }

    func activateRecordingWindow() async throws {
        guard isRecording else {
            throw SpeechServiceError.notRecording
        }

        try macAudioFileRecorder.activateRecordingWindow()
    }

    func stopRecording() async throws -> (url: URL, duration: TimeInterval?) {
        DictationRuntimeProbe.shared.markAudioStopRequested()

        guard isRecording, let recordingFileURL else {
            throw SpeechServiceError.notRecording
        }

        let finalURL = recordingFileURL
        self.recordingFileURL = nil
        let recordingOutcome = await macAudioFileRecorder.stopRecording(writtenFileAt: finalURL)
        self.isRecording = false
        finishCaptureStreams()

        if let captureDiagnosticsSummary = recordingOutcome.captureDiagnosticsSummary {
            if UserDefaults.standard.bool(forKey: MacPreferences.dictationPerfTracingEnabled) {
                logger.warning(
                    """
                    Capture summary. \
                    didWriteAudio=\(recordingOutcome.didWriteAudio) \
                    \(captureDiagnosticsSummary)
                    """
                )
            }
            DictationRuntimeProbe.shared.markAction(
                "frontendCaptureSummary",
                details: captureDiagnosticsSummary
            )

        }

        guard recordingOutcome.didWriteAudio else {
            try? FileManager.default.removeItem(at: finalURL)
            logger.warning("Discarding macOS capture because no audio was recorded after activation.")
            throw SpeechServiceError.emptyTranscription
        }

        let audioDurationSeconds = Self.recordingDurationSeconds(at: finalURL)
        let durationDescription = Self.durationDescription(audioDurationSeconds)
        let recordingFileSizeBytes = Self.recordingFileSizeBytes(at: finalURL)

        logger.info(
            """
            Stopping audio capture. \
            durationSeconds=\(durationDescription), \
            fileSizeBytes=\(recordingFileSizeBytes.map(String.init) ?? "unknown"), \
            recorderType=AVAudioEngine
            """
        )
        DictationRuntimeProbe.shared.markCaptureStopped()

        if (audioDurationSeconds ?? 0) < 0.1 || (recordingFileSizeBytes ?? 0) <= 64 {
            logger.warning("Skipping file because audio frames were insignificant.")
            try? FileManager.default.removeItem(at: finalURL)
            throw SpeechServiceError.emptyTranscription
        }

        return (url: finalURL, duration: audioDurationSeconds)
    }

    func cancelRecording() async {
        logger.info("Cancelling active audio capture")
        DictationRuntimeProbe.shared.markCaptureCancelled()

        macAudioFileRecorder.cancelRecording()
        isRecording = false
        finishCaptureStreams()
        cleanupRecordingFile()
    }

    func prewarm() async {
        macAudioFileRecorder.prewarm()
    }

    private func requestMicrophonePermission() async -> Bool {
        let currentStatus = Self.microphoneAuthorizationStatusDescription
        logger.info("Checking microphone permission. status=\(currentStatus)")

        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }

        return granted
    }

    private func startMacRecording() async throws -> AudioHardwareDevice? {
        guard let outputFormat = TranscriptionUploadAudioFormat.makeMacOutputFormat() else {
            throw SpeechServiceError.failedToStart
        }

        let selectedInputDevice =
            await MainActor.run {
                AudioDeviceSelectionManager.shared.currentRecordingDevice()
            }
            ?? AudioInputDeviceManager.defaultInputDevice()
        let fileURL = makeRecordingFileURL()
        try macAudioFileRecorder.startRecording(
            to: fileURL,
            outputFormat: outputFormat,
            selectedDevice: selectedInputDevice
        )
        recordingFileURL = fileURL
        isRecording = true
        audioLevelBridge.emit(0.08)
        audioFeatureBridge.emit(.zero)

        if let selectedInputDevice {
            logger.info(
                """
                Using macOS dictation input device. \
                name=\(selectedInputDevice.name), \
                transportType=\(selectedInputDevice.transportType)
                """
            )
        }

        return selectedInputDevice
    }

    private func makeRecordingFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("Stet-capture-\(UUID().uuidString)")
            .appendingPathExtension(TranscriptionUploadAudioFormat.macFileExtension)
    }

    private func cleanupRecordingFile() {
        guard let recordingFileURL else { return }
        try? FileManager.default.removeItem(at: recordingFileURL)
        self.recordingFileURL = nil
    }

    private func finishCaptureStreams() {
        DictationRuntimeProbe.shared.markMeteringStopped()

        // The capture service is reused across sessions. Emitting silence keeps
        // the current UI honest without tearing down the stream permanently.
        audioLevelBridge.emit(0)
        audioFeatureBridge.emit(.zero)
    }

    nonisolated private static var microphoneAuthorizationStatusDescription: String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return "granted"
        case .undetermined: return "undetermined"
        case .denied: return "denied"
        @unknown default: return "unknown"
        }
    }

    nonisolated private static func durationDescription(_ durationSeconds: TimeInterval?) -> String {
        guard let durationSeconds else { return "unknown" }
        return String(format: "%.2f", durationSeconds)
    }

    nonisolated private static func recordingDurationSeconds(at fileURL: URL) -> TimeInterval? {
        guard let audioFile = try? AVAudioFile(forReading: fileURL) else { return nil }
        let sampleRate = audioFile.fileFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        return TimeInterval(audioFile.length) / sampleRate
    }

    nonisolated private static func recordingFileSizeBytes(at fileURL: URL) -> Int64? {
        guard let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
            let fileSize = resourceValues.fileSize
        else {
            return nil
        }
        return Int64(fileSize)
    }

    private nonisolated static func logStartupTiming(_ payload: String) {
        guard UserDefaults.standard.bool(forKey: MacPreferences.dictationPerfTracingEnabled) else {
            return
        }

        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet", category: "AudioStartup").info(
            "AudioStartup \(payload)")
    }

    private nonisolated static func elapsedMilliseconds(since start: TimeInterval) -> Double {
        (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    private nonisolated static func formatMilliseconds(_ duration: Double) -> String {
        String(format: "%.1f", duration)
    }
}

extension MacAudioCaptureService: AudioFeatureSource {}
