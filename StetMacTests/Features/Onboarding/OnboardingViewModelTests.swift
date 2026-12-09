#if os(macOS)

    import Foundation
    import Combine
    import StetCore
    import Testing

    @testable import Stet

    @MainActor
    @Suite("Onboarding View Model", .serialized)
    struct OnboardingViewModelTests {
        @Test func testLanguageSelectionUpdatesRouting() async throws {
            let defaults = TestSupport.makeUserDefaults()
            let secretStore = TestSecretStore()
            let settingsStore = DictationSettingsStore(defaults: defaults, secretStore: secretStore)
            let coordinator = MockOnboardingCoordinator(step: .language)
            let viewModel = OnboardingViewModel(
                coordinator: coordinator,
                settingsStore: settingsStore
            )

            #expect(viewModel.transcriptionPrimaryLanguage == "en")
            #expect(viewModel.transcriptionEngine == .funASRNano)

            viewModel.transcriptionPrimaryLanguage = "is"
            #expect(viewModel.transcriptionEngine == .funASRNano)

            viewModel.transcriptionSecondaryLanguage = "zh-Hans"
            #expect(viewModel.transcriptionEngine == .funASRNano)

            viewModel.transcriptionPrimaryLanguage = "en"
            #expect(viewModel.transcriptionEngine == .funASRNano)
        }

        @Test func testEnginePreparationFlow() async throws {
            let defaults = TestSupport.makeUserDefaults()
            let secretStore = TestSecretStore()
            let settingsStore = DictationSettingsStore(defaults: defaults, secretStore: secretStore)
            let coordinator = MockOnboardingCoordinator(step: .language)
            let modelsDirectory = TestSupport.temporaryDirectoryURL()
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            for asset in FunASRNanoModelAsset.allCases {
                try Data("model".utf8).write(to: modelsDirectory.appendingPathComponent(asset.fileName))
            }

            try FileManager.default.createDirectory(
                at: modelsDirectory.appendingPathComponent(FunASRNanoANEManifest.compiledName),
                withIntermediateDirectories: true)
            try ANEModelReadiness.make(manifestHash: String(repeating: "a", count: 64)).write(in: modelsDirectory)
            let viewModel = OnboardingViewModel(
                coordinator: coordinator,
                settingsStore: settingsStore,
                funASRNanoModelManager: FunASRNanoModelManager(
                    modelsDirectoryProvider: { modelsDirectory }
                )
            )

            #expect(viewModel.engineDownloadState == .idle)

            await viewModel.handleEngineDownloadPrimaryAction()

            #expect(viewModel.engineDownloadState == .ready)
            #expect(settingsStore.loadTranscriptionEngine() == .funASRNano)
        }

        @Test(arguments: [false, true])
        func downloadReportsBytesAndCancelsOnRequestOrLanguageChange(changeLanguage: Bool) async throws {
            let modelsDirectory = TestSupport.temporaryDirectoryURL()
            defer { try? FileManager.default.removeItem(at: modelsDirectory) }
            let tracker = CancellationTracker()
            let downloader = ModelFileDownloader(cache: modelsDirectory.appendingPathComponent("cache")) {
                _, _, progress in
                progress(.init(completed: 2_000_000, total: 8_000_000))
                do {
                    try await Task.sleep(for: .seconds(20))
                } catch is CancellationError {
                    await tracker.record()
                    throw CancellationError()
                }
            }
            let settingsStore = DictationSettingsStore(
                defaults: TestSupport.makeUserDefaults(), secretStore: TestSecretStore())
            settingsStore.saveTranscriptionEngine(.fluidAudio)
            let viewModel = OnboardingViewModel(
                coordinator: MockOnboardingCoordinator(step: .language), settingsStore: settingsStore,
                funASRNanoModelManager: FunASRNanoModelManager(
                    modelsDirectoryProvider: { modelsDirectory }, downloader: downloader))
            let preparation = Task { await viewModel.handleEngineDownloadPrimaryAction() }
            defer { preparation.cancel() }

            try #require(
                await TestSupport.eventuallyAsync {
                    await viewModel.engineDownloadProgress?.fraction == 0.25
                })
            #expect(viewModel.engineDownloadStageTitle == String(localized: "Downloading speech decoder…"))
            let byteLabel = String(format: String(localized: "%d%% (%.1f MB / %.1f MB)"), 25, 2.0, 8.0)
            #expect(viewModel.engineDownloadProgress?.byteLabel == byteLabel)

            if changeLanguage {
                viewModel.transcriptionPrimaryLanguage = "ja"
            } else {
                viewModel.cancelEngineDownload()
            }
            #expect(viewModel.engineDownloadState == .cancelling)
            await preparation.value
            try #require(await TestSupport.eventuallyAsync { await tracker.cancelled })
            #expect(viewModel.engineDownloadState == .idle)
            #expect(viewModel.engineDownloadProgress == nil)
            #expect(settingsStore.loadTranscriptionEngine() == .fluidAudio)
        }

        @Test func downloadShowsEncoderWarmupBeforeReady() async throws {
            let modelsDirectory = TestSupport.temporaryDirectoryURL()
            defer { try? FileManager.default.removeItem(at: modelsDirectory) }
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            for asset in FunASRNanoModelAsset.allCases {
                try Data("model".utf8).write(to: modelsDirectory.appendingPathComponent(asset.fileName))
            }
            let viewModel = OnboardingViewModel(
                coordinator: MockOnboardingCoordinator(step: .language),
                settingsStore: DictationSettingsStore(
                    defaults: TestSupport.makeUserDefaults(), secretStore: TestSecretStore()),
                funASRNanoModelManager: FunASRNanoModelManager(
                    modelsDirectoryProvider: { modelsDirectory },
                    prepareEncoder: { _, progress in
                        progress(.compiling)
                        progress(.preparing(2, 4))
                        try await Task.sleep(for: .seconds(20))
                    }))
            let preparation = Task { await viewModel.handleEngineDownloadPrimaryAction() }
            defer { preparation.cancel() }

            try #require(
                await TestSupport.eventuallyAsync {
                    await viewModel.engineDownloadProgress == .encoder(.preparing(2, 4))
                })
            #expect(viewModel.engineDownloadStageTitle == String(localized: "Warming up acceleration (2 of 4)…"))
            #expect(viewModel.engineDownloadProgress?.fraction == 0.5)
            #expect(viewModel.engineDownloadProgress?.byteLabel == nil)
            #expect(!viewModel.canContinueEngineDownload)
            viewModel.cancelEngineDownload()
            await preparation.value
            #expect(viewModel.engineDownloadState == .idle)
        }
    }

    private actor CancellationTracker {
        private(set) var cancelled = false
        func record() { cancelled = true }
    }

#endif
