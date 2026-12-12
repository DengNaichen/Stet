#if os(macOS)
    import Foundation
    import StetASR

    /// Recording and profile policy is independent of device and model settings.
    @MainActor
    final class SpeakerEnrollmentSession {
        static let speakerEnrollmentConsentCopy =
            "Only enroll a speaker after you have permission. Stet deletes each recording immediately after creating an aggregate voice profile stored only on this Mac."
        static let requiredEnrollmentClipCount = 3

        private(set) var speakerProfiles: [SpeakerProfile] = []
        var enrollmentName = ""
        var enrollmentRole: SpeakerProfileRole = .owner
        var hasSpeakerEnrollmentConsent = false
        private(set) var isRecordingEnrollment = false
        private(set) var isProcessingEnrollment = false
        private(set) var enrollmentErrorMessage: String?

        private let microphoneTestService: MicrophoneTestService
        private let speakerProfileStore: SpeakerProfileStore
        private let extractEnrollmentEmbedding: @Sendable (URL) async throws -> SpeakerEnrollmentEmbedding
        private var enrollmentEmbeddings: [SpeakerEnrollmentEmbedding] = []

        init(
            microphoneTestService: MicrophoneTestService,
            speakerProfileStore: SpeakerProfileStore,
            extractEnrollmentEmbedding: @escaping @Sendable (URL) async throws -> SpeakerEnrollmentEmbedding
        ) {
            self.microphoneTestService = microphoneTestService
            self.speakerProfileStore = speakerProfileStore
            self.extractEnrollmentEmbedding = extractEnrollmentEmbedding
        }

        private var validationError: String? {
            if enrollmentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "Enter a speaker name before recording."
            }
            switch enrollmentRole {
            case .owner:
                return speakerProfiles.contains { $0.role == .owner } ? "Only one owner profile can be enrolled." : nil
            case .known:
                guard hasSpeakerEnrollmentConsent else {
                    return "Confirm that you have permission to enroll this speaker."
                }
                guard speakerProfiles.count < 4, speakerProfiles.filter({ $0.role == .known }).count < 3 else {
                    return "A maximum of three known speaker profiles can be enrolled."
                }
                return nil
            }
        }

        var canStartSpeakerEnrollment: Bool {
            !isRecordingEnrollment && !isProcessingEnrollment && validationError == nil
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
            enrollmentErrorMessage = validationError
            guard canStartSpeakerEnrollment else { return }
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
                await loadSpeakerProfiles()
            } catch {
                enrollmentErrorMessage = error.localizedDescription
            }
        }

        private func finishSpeakerEnrollment(using model: SpeakerEmbeddingModelIdentity) async throws {
            defer { enrollmentEmbeddings.removeAll() }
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
            enrollmentName = ""
            hasSpeakerEnrollmentConsent = false
        }
    }
#endif
