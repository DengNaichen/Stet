#if os(macOS)
    @preconcurrency import AVFoundation
    import FluidAudio
    import Foundation
    import StetCore
    import os

    nonisolated enum MacMeetingRecordingPhase: Equatable, Sendable {
        case idle
        case starting
        case recording(startedAt: Date, folderName: String)
        case processing
        case separatingSpeakers
        case transcribing

        var isBusy: Bool {
            switch self {
            case .starting, .recording, .processing, .separatingSpeakers, .transcribing: true
            case .idle, .failed: false
            }
        }

        var isProcessing: Bool {
            switch self {
            case .processing, .separatingSpeakers, .transcribing: true
            default: false
            }
        }
        case failed(String)
    }

    actor MacMeetingRecordingRuntime {
        // Completed recordings can use larger chunks without adding live-capture latency.
        nonisolated static var diarizationConfig: SortformerConfig { .efficientV2_1 }

        struct Dependencies: Sendable {
            var store: MeetingRecordingStore
            var makeRecording: @Sendable () -> any MeetingAudioRecording
            var processor: MeetingSessionProcessor
            var now: @Sendable () -> Date
        }

        private let dependencies: Dependencies
        private let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "com.openwhispr.Stet",
            category: "MeetingRecording"
        )
        private var phase: MacMeetingRecordingPhase = .idle
        private var processingTask: Task<Void, Never>?
        private var session: ActiveSession?
        private var pendingExpectedMeeting: ExpectedMeeting?
        private var isStarting = false
        private var isStopping = false
        private var captureFailure: String?
        private var phaseHandler: @MainActor @Sendable (MacMeetingRecordingPhase) -> Void = { _ in }

        private struct ActiveSession {
            var id: UUID
            var directory: MeetingSessionDirectory
            var recording: any MeetingAudioRecording
            var startedAt: Date
            var metadata: MeetingMetadata?
            var separateSpeakers: Bool
        }

        init(dependencies: Dependencies) { self.dependencies = dependencies }

        func setPhaseHandler(_ handler: @escaping @MainActor @Sendable (MacMeetingRecordingPhase) -> Void) {
            phaseHandler = handler
        }

        func currentPhase() -> MacMeetingRecordingPhase { phase }

        func isBusy() -> Bool {
            isStarting || isStopping || phase.isBusy
        }

        func toggle(separateSpeakers: Bool = false) async {
            guard !isStarting, !isStopping else { return }
            switch phase {
            case .recording: await requestStop()
            case .starting, .processing, .separatingSpeakers, .transcribing: break
            case .idle, .failed: await start(separateSpeakers: separateSpeakers)
            }
        }

        func start(separateSpeakers: Bool = false) async {
            guard !isBusy() else { return }
            isStarting = true
            captureFailure = nil
            await setPhase(.starting)
            do {
                let startedAt = dependencies.now()
                let directory = try dependencies.store.makeSessionDirectory(startedAt: startedAt)
                let expectedMeeting = pendingExpectedMeeting
                let metadata = await MainActor.run { expectedMeeting.map(MeetingMetadata.init) }
                let active = ActiveSession(
                    id: UUID(), directory: directory, recording: dependencies.makeRecording(), startedAt: startedAt,
                    metadata: metadata, separateSpeakers: separateSpeakers
                )
                session = active
                pendingExpectedMeeting = nil
                let sessionID = active.id
                try await active.recording.start(in: directory.url) { [weak self] message in
                    Task { await self?.recordingFailed(id: sessionID, message: message) }
                }
                try writeRecord(for: active, status: "recording", duration: 0, recordingStatus: "recording")
                await setPhase(.recording(startedAt: startedAt, folderName: directory.url.lastPathComponent))
                isStarting = false
                if captureFailure != nil { await requestStop() }
            } catch {
                logger.error("Meeting recording start failed: \(error.localizedDescription, privacy: .public)")
                if let active = session {
                    // The recorder also finalizes partial sources on a failed start.
                    _ = try? await active.recording.stop()
                    try? writeRecord(
                        for: active, status: "failed", duration: 0, recordingStatus: "failed",
                        failure: error.localizedDescription
                    )
                }
                session = nil
                pendingExpectedMeeting = nil
                isStarting = false
                await setPhase(.failed("Recording failed: \(error.localizedDescription)"))
            }
        }

        func start(expectedMeeting: ExpectedMeeting, separateSpeakers: Bool = false) async {
            guard !isBusy() else { return }
            pendingExpectedMeeting = expectedMeeting
            await start(separateSpeakers: separateSpeakers)
        }

        func stop() async {
            await requestStop()
            await processingTask?.value
        }

        private func recordingFailed(id: UUID, message: String) async {
            guard session?.id == id else { return }
            captureFailure = message
            if !isStarting { await requestStop() }
        }

        private func requestStop() async {
            guard !isStarting, !isStopping, case .recording = phase, let active = session else { return }
            isStopping = true
            session = nil
            let endedAt = dependencies.now()
            do {
                let audio = try await active.recording.stop()
                let failure = captureFailure ?? audio.failureMessage
                captureFailure = nil
                try writeRecord(
                    for: active, status: failure == nil ? "processing" : "failed", duration: audio.duration,
                    recordingStatus: failure == nil ? "recorded" : "failed", failure: failure, endedAt: endedAt
                )
                if let failure {
                    await setPhase(.failed("Recording failed: \(failure)"))
                } else {
                    await setPhase(.processing)
                    processingTask = Task { await self.process(active, audio: audio, endedAt: endedAt) }
                }
            } catch {
                logger.error("Meeting recording stop failed: \(error.localizedDescription, privacy: .public)")
                try? writeRecord(
                    for: active, status: "failed", duration: endedAt.timeIntervalSince(active.startedAt),
                    recordingStatus: "failed", failure: error.localizedDescription, endedAt: endedAt
                )
                await setPhase(
                    .failed("Could not finish the recording: \(error.localizedDescription). Source audio was kept."))
            }
            isStopping = false
        }

        private func process(_ active: ActiveSession, audio: MeetingAudioRecordingResult, endedAt: Date) async {
            do {
                let directory = active.directory.url
                let preprocessor = MeetingAudioPreprocessor()
                let (prepared, source) = try await Task.detached(priority: .utility) {
                    () -> (PreparedMeetingAudio, String) in
                    if let microphone = try? MacNormalizedAudioSamples.read(
                        from: directory.appendingPathComponent("microphone.wav"), allowConversion: true
                    ), !microphone.isEmpty,
                        let system = try? MacNormalizedAudioSamples.read(
                            from: directory.appendingPathComponent("system.wav"), allowConversion: true
                        ), !system.isEmpty
                    {
                        return (preprocessor.prepare(microphone: microphone, system: system), "tracks")
                    }
                    do {
                        let mixed = try MacNormalizedAudioSamples.read(from: audio.audioURL, allowConversion: true)
                        return (preprocessor.prepare(mixedSamples: mixed), "mixed-fallback")
                    } catch is LinearPCMConversion.ConversionError {
                        throw MeetingRecordingError.failed("The saved recording could not be loaded for processing.")
                    }
                }.value
                let echo = prepared.echoDetection
                let lagMS =
                    echo.isDetected
                    ? 1_000 * Double(echo.lagSamples) / Double(preprocessor.configuration.sampleRate) : 0
                logger.info(
                    "Meeting audio source=\(source, privacy: .public) echo=\(echo.isDetected) lag=\(lagMS, format: .fixed(precision: 1)) ms ASR gain=\(prepared.appliedTranscriptionGainDB, format: .fixed(precision: 1)) dB"
                )
                let turns = try await dependencies.processor.process(
                    diarizationSamples: prepared.diarizationSamples,
                    transcriptionSamples: prepared.transcriptionSamples,
                    separateSpeakers: active.separateSpeakers,
                    progress: { phase in await self.setPhase(phase) }
                )
                let markdown = MeetingTranscriptDocument.markdown(
                    startedAt: active.startedAt, endedAt: endedAt, turns: turns, metadata: active.metadata
                )
                try markdown.write(to: active.directory.transcriptURL, atomically: true, encoding: .utf8)
                try writeRecord(
                    for: active, status: "completed", duration: audio.duration, recordingStatus: "recorded",
                    endedAt: endedAt, speakerCount: Set(turns.map(\.speakerLabel)).count
                )
                await setPhase(.idle)
            } catch {
                logger.error("Meeting processing failed: \(error.localizedDescription, privacy: .public)")
                let note = "Processing failed: \(error.localizedDescription). The recording was saved."
                let markdown = MeetingTranscriptDocument.markdown(
                    startedAt: active.startedAt, endedAt: endedAt, turns: [], metadata: active.metadata, note: note
                )
                try? markdown.write(to: active.directory.transcriptURL, atomically: true, encoding: .utf8)
                try? writeRecord(
                    for: active, status: "failed", duration: audio.duration, recordingStatus: "recorded",
                    failure: error.localizedDescription, endedAt: endedAt
                )
                await setPhase(.failed("Recording saved. Processing failed: \(error.localizedDescription)"))
            }
            processingTask = nil
        }

        private func setPhase(_ phase: MacMeetingRecordingPhase) async {
            self.phase = phase
            await phaseHandler(phase)
        }

        private func writeRecord(
            for active: ActiveSession, status: String, duration: Double, recordingStatus: String,
            failure: String? = nil, endedAt: Date? = nil, speakerCount: Int = 0
        ) throws {
            let record = MeetingSessionRecord(
                startedAt: active.startedAt, endedAt: endedAt, durationSeconds: duration, status: status,
                failureMessage: failure, speakerCount: speakerCount, metadata: active.metadata,
                recordingStatus: recordingStatus
            )
            try record.jsonData().write(to: active.directory.sessionURL, options: .atomic)
        }
    }

    nonisolated protocol MeetingTranscriptionServicing: AudioFileTranscriptionService {
        func acquireContextLease() async throws
        func releaseContextLease() async
    }

    extension FunASRNanoTranscriptionService: MeetingTranscriptionServicing {}

    actor MeetingTranscriptionSession {
        typealias ServiceFactory = @Sendable () throws -> any MeetingTranscriptionServicing

        private let makeService: ServiceFactory
        private var activeService: (any MeetingTranscriptionServicing)?

        init(makeService: @escaping ServiceFactory) {
            self.makeService = makeService
        }

        func prepare() async throws {
            guard activeService == nil else { return }
            let service = try makeService()
            try await service.acquireContextLease()
            if activeService != nil {
                await service.releaseContextLease()
                return
            }
            activeService = service
        }

        func activeOrResolvedService() throws -> any MeetingTranscriptionServicing {
            if let activeService { return activeService }
            return try makeService()
        }

        func finish() async {
            guard let service = activeService else { return }
            activeService = nil
            await service.releaseContextLease()
        }
    }

    extension MacMeetingRecordingRuntime {
        nonisolated static func liveProcessor(
            makeTranscriptionService: @escaping MeetingTranscriptionSession.ServiceFactory = {
                try FunASRNanoTranscriptionService()
            },
            diarize: @escaping @Sendable ([Float]) async throws -> [DiarizedRegion] = { samples in
                let analyzer = try await FluidAudioDiarizer.load(
                    sortformerConfig: diarizationConfig
                )
                _ = try await analyzer.addAcceptedAudio(samples)
                return try await analyzer.finalizeAcceptedAudio()
            },
            identify: @escaping @Sendable ([Float]) async throws -> SpeakerMatch
        ) -> MeetingSessionProcessor {
            let transcription = MeetingTranscriptionSession(makeService: makeTranscriptionService)
            return MeetingSessionProcessor(
                sampleRate: FluidAudioDiarizer.sampleRate,
                prepareTranscription: {
                    try await transcription.prepare()
                },
                finishTranscription: {
                    await transcription.finish()
                },
                diarize: diarize,
                transcribe: { samples in
                    let url = try AudioWavWriter.writePCM16MonoWav(
                        samples: samples,
                        filePrefix: "stet-meeting-turn"
                    )
                    defer { try? FileManager.default.removeItem(at: url) }
                    let service = try await transcription.activeOrResolvedService()
                    return try await service.transcribe(
                        audioFileAt: url,
                        languageCode: nil,
                        prompt: nil,
                        audioDurationSeconds: Double(samples.count)
                            / Double(FluidAudioDiarizer.sampleRate)
                    ).text
                },
                identify: identify
            )
        }

        @MainActor
        static func live() -> MacMeetingRecordingRuntime {
            let identity = SpeakerIdentityService(
                profileStore: .shared,
                modelManager: .shared
            )
            let processor = liveProcessor(
                identify: { try await identity.identify($0) }
            )
            return MacMeetingRecordingRuntime(
                dependencies: Dependencies(
                    store: MeetingRecordingStore(),
                    makeRecording: { MacMeetingAudioRecorder() },
                    processor: processor,
                    now: { Date() }
                )
            )
        }
    }
#endif
