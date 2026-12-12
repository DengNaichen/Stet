#if os(macOS)
    import AppKit
    import Combine
    import Foundation
    import StetASR
    import StetCore

    @MainActor
    final class MacAudioSettingsViewModel: ObservableObject {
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

        private let settingsStore: DictationSettingsStore
        private var hasLoadedState = false
        private let fluidAudioModelManager: FluidAudioModelManager
        private let funASRNanoModelManager: FunASRNanoModelManager
        private var funASRNanoDownloadTask: Task<Void, Never>?
        private var funASRNanoDownloadID: UUID?

        init(
            settingsStore: DictationSettingsStore = DictationSettingsStore(),
            funASRNanoModelManager: FunASRNanoModelManager = FunASRNanoModelManager()
        ) {
            self.settingsStore = settingsStore
            self.fluidAudioModelManager = FluidAudioModelManager()
            self.funASRNanoModelManager = funASRNanoModelManager
        }

        func onAppear() {
            hasLoadedState = false

            isParakeetDownloaded = fluidAudioModelManager.isModelDownloaded()
            refreshFunASRNanoStatus()
            // Keep the persisted choice even when Apple Speech is temporarily unavailable.
            // The pipeline applies a transient Fun-ASR Nano fallback at execution time.
            localTranscriptionEngine = settingsStore.loadTranscriptionEngine()
            hasLoadedState = true
            refreshAppleSpeechAssetState()
        }

        var localTranscriptionEngineOptions: [StoredTranscriptionEngine] {
            StoredTranscriptionEngine.allCases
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

    }
#endif
