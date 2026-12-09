#if os(macOS)
    import AppKit
    import Combine
    import Foundation
    import StetASR
    import StetCore

    @MainActor
    final class MacAudioSettingsViewModel: ObservableObject {
        static let speakerEnrollmentConsentCopy =
            "Only enroll a speaker after you have permission. Stet deletes each recording immediately after creating an aggregate voice profile stored only on this Mac."
        static let requiredEnrollmentClipCount = 3

        private let deviceManager: AudioDeviceSelectionManager
        let deviceList: AudioInputDeviceListViewModel
        let microphoneTestViewModel: MicrophoneTestViewModel
        @Published var localTranscriptionEngine: StoredTranscriptionEngine = .default {
            didSet {
                guard hasLoadedState, oldValue != localTranscriptionEngine else { return }
                settingsStore.saveTranscriptionEngine(localTranscriptionEngine)
            }
        }

        @Published private(set) var isParakeetDownloaded = false
        @Published private(set) var isParakeetDownloading = false
        @Published private(set) var parakeetErrorMessage: String?

        @Published private(set) var isFunASRNanoDownloaded = false
        @Published private(set) var isFunASRNanoDownloading = false
        @Published private(set) var isFunASRNanoCancelling = false
        @Published private(set) var funASRNanoProgress: FunASRNanoInstallationProgress?
        @Published private(set) var funASRNanoErrorMessage: String?

        @Published private(set) var appleSpeechAssetState: AppleSpeechAssetStatus = .unavailable

        @Published private(set) var speakerProfiles: [SpeakerProfile] = []
        @Published var enrollmentName = ""
        @Published var enrollmentRole: SpeakerProfileRole = .owner
        @Published var hasSpeakerEnrollmentConsent = false
        @Published private(set) var enrollmentClipCount = 0
        @Published private(set) var isRecordingEnrollment = false
        @Published private(set) var isProcessingEnrollment = false
        @Published private(set) var enrollmentErrorMessage: String?
        @Published private(set) var enrollmentCompletionMessage: String?

        private let settingsStore: DictationSettingsStore
        private var hasLoadedState = false
        private let microphoneTestService: MicrophoneTestService
        private let speakerProfileStore: SpeakerProfileStore
        private let extractEnrollmentEmbedding: @Sendable (URL) async throws -> SpeakerEnrollmentEmbedding
        private var enrollmentEmbeddings: [SpeakerEnrollmentEmbedding] = []

        private let fluidAudioModelManager: FluidAudioModelManager
        private let funASRNanoModelManager: FunASRNanoModelManager
        private var funASRNanoDownloadTask: Task<Void, Never>?
        private var funASRNanoDownloadID: UUID?

        init(
            deviceManager: AudioDeviceSelectionManager = .shared,
            microphoneTestService: MicrophoneTestService = DefaultMicrophoneTestService.shared,
            settingsStore: DictationSettingsStore = DictationSettingsStore(),
            speakerProfileStore: SpeakerProfileStore = .shared,
            extractEnrollmentEmbedding: (@Sendable (URL) async throws -> SpeakerEnrollmentEmbedding)? = nil,
            funASRNanoModelManager: FunASRNanoModelManager = FunASRNanoModelManager()
        ) {
            let defaultEmbeddingService = SpeakerEnrollmentEmbeddingService()
            self.deviceManager = deviceManager
            self.deviceList = AudioInputDeviceListViewModel(deviceManager: deviceManager)
            self.microphoneTestViewModel = MicrophoneTestViewModel(microphoneTestService: microphoneTestService)
            self.microphoneTestService = microphoneTestService
            self.settingsStore = settingsStore
            self.speakerProfileStore = speakerProfileStore
            self.extractEnrollmentEmbedding =
                extractEnrollmentEmbedding ?? { url in
                    try await defaultEmbeddingService.extract(from: url)
                }
            self.fluidAudioModelManager = FluidAudioModelManager()
            self.funASRNanoModelManager = funASRNanoModelManager
        }

        func onAppear() {
            hasLoadedState = false
            deviceManager.refreshDevices()
            AudioDeviceChangeMonitor.shared.startMonitoring()

            isParakeetDownloaded = fluidAudioModelManager.isModelDownloaded()
            refreshFunASRNanoStatus()
            // Keep the persisted choice even when Apple Speech is temporarily unavailable.
            // The pipeline applies a transient Fun-ASR Nano fallback at execution time.
            localTranscriptionEngine = settingsStore.loadTranscriptionEngine()
            hasLoadedState = true
            refreshAppleSpeechAssetState()
        }

        func onDisappear() {
            AudioDeviceChangeMonitor.shared.stopMonitoring()
        }

        var localTranscriptionEngineOptions: [StoredTranscriptionEngine] {
            StoredTranscriptionEngine.allCases
        }

        var canStartSpeakerEnrollment: Bool {
            let nameIsValid = !enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasCapacity: Bool =
                switch enrollmentRole {
                case .owner:
                    !speakerProfiles.contains { $0.role == .owner }
                case .known:
                    speakerProfiles.filter { $0.role == .known }.count < 3 && speakerProfiles.count < 4
                }
            let hasConsent = enrollmentRole == .owner || hasSpeakerEnrollmentConsent
            return nameIsValid && hasCapacity && hasConsent && !isProcessingEnrollment && !isRecordingEnrollment
        }

        func loadSpeakerProfiles() async {
            do {
                speakerProfiles = try await speakerProfileStore.loadProfiles()
                enrollmentErrorMessage = nil
            } catch {
                enrollmentErrorMessage = error.localizedDescription
            }
        }

        func startSpeakerEnrollmentClip() async {
            enrollmentErrorMessage = nil
            enrollmentCompletionMessage = nil
            guard !isRecordingEnrollment, !isProcessingEnrollment else { return }
            guard !enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                enrollmentErrorMessage = "Enter a speaker name before recording."
                return
            }
            guard enrollmentRole == .owner || hasSpeakerEnrollmentConsent else {
                enrollmentErrorMessage = "Confirm that you have permission to enroll this speaker."
                return
            }
            guard canStartSpeakerEnrollment else {
                enrollmentErrorMessage =
                    enrollmentRole == .owner
                    ? "Only one owner profile can be enrolled."
                    : "A maximum of three known speaker profiles can be enrolled."
                return
            }

            do {
                try await microphoneTestService.startRecording()
                isRecordingEnrollment = true
            } catch {
                enrollmentErrorMessage = error.localizedDescription
            }
        }

        func stopSpeakerEnrollmentClip() async {
            guard isRecordingEnrollment else { return }
            isRecordingEnrollment = false
            isProcessingEnrollment = true
            defer { isProcessingEnrollment = false }

            do {
                let recordingURL = try await microphoneTestService.stopRecording()
                defer { try? FileManager.default.removeItem(at: recordingURL) }

                let embedding = try await extractEnrollmentEmbedding(recordingURL)
                guard enrollmentEmbeddings.allSatisfy({ $0.model == embedding.model }) else {
                    throw SpeakerEmbeddingRecognizerError.modelMismatch
                }
                enrollmentEmbeddings.append(embedding)
                enrollmentClipCount = enrollmentEmbeddings.count

                if enrollmentEmbeddings.count == Self.requiredEnrollmentClipCount {
                    try await finishSpeakerEnrollment(using: embedding.model)
                }
            } catch {
                enrollmentErrorMessage = error.localizedDescription
            }
        }

        func deleteSpeakerProfile(id: UUID) async {
            do {
                try await speakerProfileStore.delete(id: id)
                speakerProfiles = try await speakerProfileStore.loadProfiles()
                enrollmentErrorMessage = nil
            } catch {
                enrollmentErrorMessage = error.localizedDescription
            }
        }

        func cancelSpeakerEnrollment() async {
            if isRecordingEnrollment {
                isRecordingEnrollment = false
                if let url = try? await microphoneTestService.stopRecording() {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            enrollmentEmbeddings.removeAll(keepingCapacity: false)
            enrollmentClipCount = 0
            isProcessingEnrollment = false
        }

        func downloadParakeetModel() {
            guard !isParakeetDownloading, !isParakeetDownloaded else { return }
            isParakeetDownloading = true
            parakeetErrorMessage = nil

            Task { [fluidAudioModelManager] in
                do {
                    try await fluidAudioModelManager.downloadModel()
                    self.isParakeetDownloaded = fluidAudioModelManager.isModelDownloaded()
                    self.isParakeetDownloading = false
                } catch {
                    self.parakeetErrorMessage = error.localizedDescription
                    self.isParakeetDownloading = false
                }
            }
        }

        func refreshFunASRNanoStatus() {
            isFunASRNanoDownloaded = funASRNanoModelManager.isModelDownloaded()
        }

        func downloadFunASRNanoModel() {
            guard !isFunASRNanoDownloading, !isFunASRNanoDownloaded else { return }
            let id = UUID()
            funASRNanoDownloadID = id
            funASRNanoProgress = .companion(.languageModel, .init())
            isFunASRNanoDownloading = true
            funASRNanoErrorMessage = nil

            funASRNanoDownloadTask = Task { [weak self, funASRNanoModelManager] in
                defer {
                    self?.refreshFunASRNanoStatus()
                    self?.funASRNanoDownloadID = nil
                    self?.funASRNanoDownloadTask = nil
                    self?.funASRNanoProgress = nil
                    self?.isFunASRNanoDownloading = false
                    self?.isFunASRNanoCancelling = false
                }
                do {
                    try await funASRNanoModelManager.installDefaultModel { [weak self] progress in
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.funASRNanoDownloadID == id, !self.isFunASRNanoCancelling else {
                                return
                            }
                            self.funASRNanoProgress = progress
                        }
                    }
                } catch {
                    if !Task.isCancelled, !(error is CancellationError) {
                        self?.funASRNanoErrorMessage = error.localizedDescription
                    }
                }
            }
        }

        func cancelFunASRNanoDownload() {
            guard let funASRNanoDownloadTask else { return }
            isFunASRNanoCancelling = true
            funASRNanoProgress = nil
            funASRNanoDownloadTask.cancel()
        }

        func downloadAppleSpeechModel() {
            guard appleSpeechAssetState.canDownload else { return }
            appleSpeechAssetState = .downloading
            let languageCode = settingsStore.loadTranscriptionPrimaryLanguage()

            Task {
                do {
                    try await AppleSpeechSupport.installAsset(for: languageCode)
                    appleSpeechAssetState = await AppleSpeechSupport.assetState(for: languageCode)
                } catch {
                    appleSpeechAssetState = .failed(error.localizedDescription)
                }
            }
        }

        func openParakeetFolder() {
            revealInFinder(urlProvider: { self.fluidAudioModelManager.cacheDirectoryURL() })
        }

        func openFunASRNanoFolder() {
            revealInFinder(urlProvider: { try self.funASRNanoModelManager.modelsDirectoryURL() })
        }

        private func revealInFinder(urlProvider: @escaping () throws -> URL) {
            do {
                let providedURL = try urlProvider()
                var isDirectory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: providedURL.path, isDirectory: &isDirectory)
                let url = exists && isDirectory.boolValue ? providedURL : providedURL.deletingLastPathComponent()
                NSWorkspace.shared.open(url)
            } catch {}
        }

        private func refreshAppleSpeechAssetState() {
            let languageCode = settingsStore.loadTranscriptionPrimaryLanguage()
            Task {
                appleSpeechAssetState = await AppleSpeechSupport.assetState(for: languageCode)
            }
        }

        private func finishSpeakerEnrollment(using model: SpeakerEmbeddingModelIdentity) async throws {
            defer {
                enrollmentEmbeddings.removeAll(keepingCapacity: false)
                enrollmentClipCount = 0
            }
            let centroid = try SpeakerEmbeddingRecognizer.normalizedCentroid(
                enrollmentEmbeddings.map(\.normalizedVector)
            )
            let displayName = enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines)
            try await speakerProfileStore.save(
                SpeakerProfile(
                    displayName: displayName,
                    role: enrollmentRole,
                    model: model,
                    normalizedCentroid: centroid,
                    enrollmentSampleCount: enrollmentEmbeddings.count,
                    matchThreshold: SpeakerProfile.defaultMatchThreshold
                )
            )
            speakerProfiles = try await speakerProfileStore.loadProfiles(currentModel: model)
            enrollmentCompletionMessage = String(localized: "\(displayName) is enrolled.")
            enrollmentName = ""
            hasSpeakerEnrollmentConsent = false
        }
    }
#endif
