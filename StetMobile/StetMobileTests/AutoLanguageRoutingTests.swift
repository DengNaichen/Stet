import Foundation
import StetCore
import Testing
@testable import StetMobile

struct AutoLanguageRoutingTests {

    // MARK: - 1. Fbank & Prefix Activity Detector

    @Test func speechBrainFbankProducesExpectedShapeAndZeroMeanAfterCMN() {
        let fbank = SpeechBrainFbank()
        // 1.0 second of 440 Hz sine wave at 16 kHz -> (16000 + 400 - 400)/160 + 1 = 101 frames
        let sampleCount = 16_000
        let samples: [Float] = (0..<sampleCount).map { index in
            0.25 * sin(2.0 * Float.pi * 440.0 * Float(index) / 16_000.0)
        }

        let (frameCount, features) = fbank.compute(samples: samples, applySentenceMeanNormalization: true)
        #expect(frameCount == 101)
        #expect(features.count == frameCount * SpeechBrainFbank.nMels)

        // Verify each mel bin has ~0 mean across frames after sentence mean normalization.
        for melIndex in 0..<SpeechBrainFbank.nMels {
            var sum: Float = 0
            for frameIndex in 0..<frameCount {
                sum += features[frameIndex * SpeechBrainFbank.nMels + melIndex]
            }
            let mean = sum / Float(frameCount)
            #expect(abs(mean) < 1e-4)
        }
    }

    @Test func prefixActivityDetectorSkipsLeadingSilenceAndCountsActiveSpeech() {
        let detector = SpeechPrefixActivityDetector()
        let silence = [Float](repeating: 0.0005, count: 16_000)  // 1.0s silence
        let speech: [Float] = (0..<12_800).map { index in  // 0.8s speech
            0.15 * sin(2.0 * Float.pi * 300.0 * Float(index) / 16_000.0)
        }
        let combined = silence + speech

        let (window, activity) = detector.extractLIDWindow(from: combined, maxWindowSamples: 24_000)
        // Onset should be near 1.0s minus 20ms lead-in (15_680 samples).
        #expect(activity.onsetSampleIndex >= 15_000)
        #expect(activity.onsetSampleIndex <= 16_000)
        #expect(activity.activeSpeechSeconds >= 0.70)
        #expect(activity.activeSpeechSeconds <= 0.85)
        #expect(window.count >= 12_800)
        // Original buffer is untouched.
        #expect(combined.count == 28_800)

        // Continuous speech from sample 0 (no silence) must still register as active speech.
        let continuousSpeech = [Float](repeating: 0.15, count: 16_000)
        let continuousActivity = detector.analyze(samples: continuousSpeech)
        #expect(continuousActivity.activeSpeechSeconds >= 0.95)

        // Steady moderate fan noise without speech must register 0 active speech.
        let fanNoise = [Float](repeating: 0.025, count: 16_000)
        let noiseActivity = detector.analyze(samples: fanNoise)
        #expect(noiseActivity.activeSpeechSeconds == 0)
    }

    // MARK: - 2. Dual-Gate Language Routing Policy

    @Test func routingPolicyRejectsLowCandidateMassEvenWhenTwoWayRatioIsHigh() {
        let policy = LanguageRoutingPolicy.default
        // Noise or third language: P_107(en) = 0.009, P_107(zh) = 0.0001 -> naive 2-way P(en) = 98.9%,
        // but total pair mass = 0.0091 < 0.02 -> MUST stay on primary!
        let scores = SpokenLanguageScores(
            logProbabilitiesByCode: ["en": log(0.009), "zh": log(0.0001)],
            fbankMs: 0.2,
            inferenceMs: 5.0
        )

        let early = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: scores,
            activeSpeechSeconds: 1.0,
            isFinalWindow: false
        )
        #expect(early == nil)

        let final = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: scores,
            activeSpeechSeconds: 1.5,
            isFinalWindow: true
        )
        #expect(final?.selectedLanguage == .chineseSimplified)
        #expect(final?.reason == .lowCandidateMassFallback)
    }

    @Test func routingPolicyEnforcesAsymmetricBiasForCodeSwitchingAndAllowsShortEnglishStop() {
        let policy = LanguageRoutingPolicy.default

        // Code-switched Chinese with English words: P(en|pair)=0.78 (< 0.85) -> stays zh-CN.
        let mixedScores = SpokenLanguageScores(
            logProbabilitiesByCode: ["en": log(0.78), "zh": log(0.22)],
            fbankMs: 0.2,
            inferenceMs: 5.0
        )
        let mixedDecision = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: mixedScores,
            activeSpeechSeconds: 1.5,
            isFinalWindow: true
        )
        #expect(mixedDecision?.selectedLanguage == .chineseSimplified)
        #expect(mixedDecision?.reason == .finalPrimary)

        // Pure English 1.0s with extreme confidence -> early locks en-US.
        let strongEnglish = SpokenLanguageScores(
            logProbabilitiesByCode: ["en": log(0.96), "zh": log(0.01)],
            fbankMs: 0.2,
            inferenceMs: 5.0
        )
        let earlyLock = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: strongEnglish,
            activeSpeechSeconds: 1.0,
            isFinalWindow: false
        )
        #expect(earlyLock?.selectedLanguage == .englishUS)
        #expect(earlyLock?.reason == .earlyLockSecondary)

        // Short English command ("Submit", 0.6s) when user stops early -> still routes en-US!
        let shortEnglish = SpokenLanguageScores(
            logProbabilitiesByCode: ["en": log(0.30), "zh": log(0.001)],
            fbankMs: 0.1,
            inferenceMs: 4.0
        )
        let shortDecision = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: shortEnglish,
            activeSpeechSeconds: 0.6,
            isFinalWindow: true
        )
        #expect(shortDecision?.selectedLanguage == .englishUS)
        #expect(shortDecision?.reason == .finalSecondary)

        // Same VoxLingua family (zh-CN + zh-TW) -> immediate bypass.
        let sameFamily = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .chineseTraditional,
            scores: strongEnglish,
            activeSpeechSeconds: 1.5,
            isFinalWindow: true
        )
        #expect(sameFamily?.selectedLanguage == .chineseSimplified)
        #expect(sameFamily?.reason == .sameIdentifierBypass)
    }

    @Test(arguments: ["es", "tr", "ja", "ko"])
    func thirdLanguageTopScoreCannotLockOrRouteToEnglish(thirdLanguage: String) {
        let scores = SpokenLanguageScores(
            logProbabilitiesByCode: [thirdLanguage: log(0.95), "en": log(0.049), "zh": log(0.001)],
            fbankMs: 0,
            inferenceMs: 0
        )
        #expect(scores.detectedLanguageCode == (["ja", "ko"].contains(thirdLanguage) ? thirdLanguage : nil))

        let policy = LanguageRoutingPolicy.default
        let earlyDecision = policy.evaluate(
            primary: .chineseSimplified,
            secondary: .englishUS,
            scores: scores,
            activeSpeechSeconds: 1.0,
            isFinalWindow: false
        )
        let finalDecision = policy.evaluate(
            primary: .chineseTraditional,
            secondary: .englishUS,
            scores: scores,
            activeSpeechSeconds: 1.5,
            isFinalWindow: true
        )
        #expect(earlyDecision == nil)
        #expect(finalDecision?.selectedLanguage == .chineseTraditional)
        #expect(finalDecision?.reason == .outsideRoutingPairFallback)
    }

    // MARK: - 3. Single-Cursor Bounded Audio FIFO

    @Test func fifoPreservesExactSampleOrderDropsLateCallbacksAndEnforcesBacklogCap() async throws {
        let fifo = AudioSessionFIFO(maxUnconsumedSamples: 100, maxPrefixRetainedSamples: 50)
        #expect(fifo.append([0, 1, 2, 3, 4]))
        #expect(fifo.append([5, 6, 7, 8, 9]))
        fifo.sealEnd()
        // Late callback after sealEnd must be rejected.
        #expect(!fifo.append([10, 11]))

        var drained: [Float] = []
        while let chunk = try await fifo.nextChunk(maxSamples: 3) {
            drained.append(contentsOf: chunk)
        }
        #expect(drained == [0, 1, 2, 3, 4, 5, 6, 7, 8, 9])

        // Overflow test.
        let bounded = AudioSessionFIFO(maxUnconsumedSamples: 8, maxPrefixRetainedSamples: 8)
        #expect(bounded.append([1, 2, 3, 4]))
        #expect(!bounded.append([5, 6, 7, 8, 9]))
        do {
            _ = try await bounded.nextChunk(maxSamples: 4)
            Issue.record("Expected backlogExceeded error")
        } catch let error as AudioSessionFIFO.FIFOError {
            #expect(error == .backlogExceeded)
        }
    }

    // MARK: - 4. Settings Store Secondary Language Persistence

    @MainActor
    @Test func secondaryLanguagePersistsAndClearsWhenPrimaryChangesToEnglish() throws {
        let suiteName = "AutoLanguageRoutingSettingsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = SpeechRecognitionSettingsStore(defaults: defaults)
        store.selectedLanguage = .chineseSimplified
        store.secondaryLanguage = .englishUS

        let reloaded = SpeechRecognitionSettingsStore(defaults: defaults)
        #expect(reloaded.selectedLanguage == .chineseSimplified)
        #expect(reloaded.secondaryLanguage == .englishUS)

        // The keyboard reloads changes written by the app to its shared defaults.
        store.selectedLanguage = .englishUS
        reloaded.reloadFromDefaults()
        #expect(reloaded.selectedLanguage == .englishUS)
        #expect(reloaded.secondaryLanguage == nil)

        store.selectedLanguage = .chineseTraditional
        store.secondaryLanguage = .englishUS
        reloaded.reloadFromDefaults()
        #expect(reloaded.selectedLanguage == .chineseTraditional)
        #expect(reloaded.secondaryLanguage == .englishUS)
    }

    // MARK: - 5. Engine Streaming, Routing, Cancel, and Serialized Handoff

    @MainActor
    @Test(arguments: [true, false])
    func singleLanguageModeBypassesLIDAndPreservesAllOrderedSamples(allowsAssetDownload: Bool) async throws {
        let suiteName = "EngineSingleLangTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(finalTextByLocale: ["zh-CN": "你好世界"])
        let lid = FakeLanguageIdentifier(
            scores: SpokenLanguageScores(logProbabilitiesByCode: ["en": 0, "zh": -10], fbankMs: 0.1, inferenceMs: 1.0))

        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            audioCapture: capture,
            allowsAssetDownload: allowsAssetDownload,
            recognitionBackend: backend,
            languageIdentifier: lid,
            routingTargetsResolver: { _ in
                SpeechRecognitionSettingsStore.PreparedRoutingTargets(
                    primary: .init(
                        language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: nil
                )
            }
        )

        var results = engine.resultStream.makeAsyncIterator()
        try await engine.start(sessionId: "s-single")
        // Keyboard single-language startup must surface analyzer errors before recording.
        #expect(backend.createdLocales == (allowsAssetDownload ? [] : ["zh-CN"]))

        // Feed numbered samples 0..<4800 across 3 frames.
        for batch in 0..<3 {
            let base = batch * 1_600
            let samples = (0..<1_600).map { Float(base + $0) }
            capture.emit(samples: samples, level: 0.5)
        }
        engine.stop()

        let final = try #require(await nextFinalResult(&results))
        #expect(final.sessionId == "s-single")
        #expect(final.text == "你好世界")
        #expect(lid.identifyCallCount == 0)
        #expect(backend.createdLocales == ["zh-CN"])
        let fed = backend.sessions[0].fedSamples
        #expect(fed.count == 4_800)
        #expect(fed.first == 0)
        #expect(fed.last == 4_799)
        #expect(engine.routingTelemetry(for: "s-single")?.routingReason == .singleLanguageBypass)
        engine.teardown()
    }

    @MainActor
    @Test(arguments: [false, true])
    func autoLIDRoutesToEnglishAndDeliversBufferedAndLiveSamplesInOrder(initialGuessIsChinese: Bool) async throws {
        let suiteName = "EngineAutoLIDEnglishTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(finalTextByLocale: ["en-US": "hello from auto route"])
        let englishScores = SpokenLanguageScores(
            logProbabilitiesByCode: ["en": log(0.98), "zh": log(0.005)],
            fbankMs: 0.2,
            inferenceMs: 5.0
        )
        let chineseScores = SpokenLanguageScores(
            logProbabilitiesByCode: ["zh": log(0.98), "en": log(0.005)],
            fbankMs: 0.2,
            inferenceMs: 5.0
        )
        let lid = FakeLanguageIdentifier(scores: initialGuessIsChinese ? chineseScores : englishScores)

        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            audioCapture: capture,
            recognitionBackend: backend,
            languageIdentifier: lid,
            configuration: .init(
                routingPolicy: .default,
                maxUnconsumedSamples: 16_000 * 10,
                firstFrameTimeout: .seconds(2),
                lidStopBudget: .milliseconds(300),
                analyzerStartTimeout: .seconds(2),
                volumeThrottleInterval: .milliseconds(10)
            ),
            routingTargetsResolver: { _ in
                SpeechRecognitionSettingsStore.PreparedRoutingTargets(
                    primary: .init(
                        language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: .init(
                        language: .englishUS, locale: Locale(identifier: "en-US"))
                )
            }
        )

        var results = engine.resultStream.makeAsyncIterator()
        try await engine.start(sessionId: "s-en")

        // Tag amplitudes by sample index so the test can also check prefix replay.
        var totalSamples = 0
        func emitSamples(upTo end: Int) {
            let frameSize = 1_600
            for offset in stride(from: totalSamples, to: end, by: frameSize) {
                let samples = (offset..<(offset + frameSize)).map { 0.2 + Float($0) * 1e-6 }
                capture.emit(samples: samples, level: 0.6)
            }
            totalSamples = end
        }

        emitSamples(upTo: 19_200)  // 1.2 seconds
        if initialGuessIsChinese {
            let firstInferenceDeadline = ContinuousClock.now + .seconds(2)
            while lid.identifyCallCount == 0, ContinuousClock.now < firstInferenceDeadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(lid.identifyCallCount > 0)
            lid.setScores(englishScores)
            emitSamples(upTo: 41_600)  // 2.6 seconds
        }

        // Wait until LID runs and backend session is created, then stream 0.2s more live audio.
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.sessions.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.createdLocales == ["en-US"])

        let liveExtra: [Float] = (totalSamples..<(totalSamples + 3_200)).map { 0.2 + Float($0) * 1e-6 }
        capture.emit(samples: liveExtra, level: 0.6)
        engine.stop()

        let final = try #require(await nextFinalResult(&results))
        #expect(final.text == "hello from auto route")
        let fed = backend.sessions[0].fedSamples
        #expect(fed.count == totalSamples + 3_200)
        #expect(abs(fed[0] - 0.2) < 1e-7)
        #expect(abs(fed[fed.count - 1] - (0.2 + Float(totalSamples + 3_199) * 1e-6)) < 1e-5)
        let telemetry = engine.routingTelemetry(for: "s-en")
        #expect(telemetry?.routedLanguageCode == "en-US")
        #expect(telemetry?.detectedLanguageCode == "en")
        #expect(telemetry?.analyzerPrepareMs != nil)
        #expect(telemetry?.analyzerFinalizeMs != nil)
        #expect(telemetry?.routingReason == .earlyLockSecondary)
        engine.teardown()
    }

    @MainActor
    @Test func thirdLanguageGuessWaitsForLaterEnglishAndReplaysAllAudio() async throws {
        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(finalTextByLocale: ["en-US": "later English", "zh-CN": "中文"])
        let lid = FakeLanguageIdentifier(
            scores: SpokenLanguageScores(
                logProbabilitiesByCode: ["tr": log(0.95), "en": log(0.049), "zh": log(0.001)],
                fbankMs: 0.1,
                inferenceMs: 1
            )
        )
        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(),
            audioCapture: capture,
            recognitionBackend: backend,
            languageIdentifier: lid,
            routingTargetsResolver: { _ in
                .init(
                    primary: .init(language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: .init(language: .englishUS, locale: Locale(identifier: "en-US"))
                )
            }
        )
        defer { engine.teardown() }
        var results = engine.resultStream.makeAsyncIterator()
        try await engine.start(sessionId: "third-language")

        // The third-language guess persists past the normal four-second decision point.
        var emitted = 0
        for (index, end) in [19_200, 41_600, 65_600].enumerated() {
            capture.emit(samples: [Float](repeating: 0.25, count: end - emitted), level: 0.6)
            emitted = end
            let deadline = ContinuousClock.now + .seconds(2)
            while lid.identifyCallCount <= index, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(lid.identifyCallCount == index + 1)
        }

        lid.setScores(
            SpokenLanguageScores(
                logProbabilitiesByCode: ["en": log(0.98), "zh": log(0.01)],
                fbankMs: 0.1,
                inferenceMs: 1
            )
        )
        let tailSamples = 9_600
        capture.emit(samples: [Float](repeating: 0.3, count: tailSamples), level: 0.6)
        engine.stop()

        let final = try #require(await nextFinalResult(&results))
        #expect(final.text == "later English")
        #expect(backend.createdLocales == ["en-US"])
        #expect(backend.sessions.first?.fedSamples.count == emitted + tailSamples)
        #expect(lid.lastInferenceSampleCount == 40_000)
        #expect(engine.routingTelemetry(for: "third-language")?.routingReason == .finalSecondary)
    }

    @MainActor
    @Test func shortUtteranceStopStillRoutesToEnglishAndZeroSampleStopCompletesEmpty() async throws {
        let suiteName = "EngineShortStopTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(finalTextByLocale: ["en-US": "Submit", "zh-CN": "中文"])
        let lid = FakeLanguageIdentifier(
            scores: SpokenLanguageScores(
                logProbabilitiesByCode: ["en": log(0.95), "zh": log(0.01)],
                fbankMs: 0.1,
                inferenceMs: 3.0
            )
        )

        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            audioCapture: capture,
            recognitionBackend: backend,
            languageIdentifier: lid,
            routingTargetsResolver: { _ in
                SpeechRecognitionSettingsStore.PreparedRoutingTargets(
                    primary: .init(
                        language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: .init(
                        language: .englishUS, locale: Locale(identifier: "en-US"))
                )
            }
        )

        var results = engine.resultStream.makeAsyncIterator()

        // Case A: Zero-sample immediate stop completes empty without creating SpeechAnalyzer.
        try await engine.start(sessionId: "s-empty")
        engine.stop()
        let emptyFinal = try #require(await nextFinalResult(&results))
        #expect(emptyFinal.sessionId == "s-empty")
        #expect(emptyFinal.text.isEmpty)
        #expect(backend.createdLocales.isEmpty)

        // Case B: 0.6s short English utterance stopped before 1.5s still routes to en-US.
        try await engine.start(sessionId: "s-submit")
        let shortAudio = [Float](repeating: 0.25, count: 9_600)  // 0.6s active speech
        capture.emit(samples: shortAudio, level: 0.7)
        engine.stop()

        let submitFinal = try #require(await nextFinalResult(&results))
        #expect(submitFinal.sessionId == "s-submit")
        #expect(submitFinal.text == "Submit")
        #expect(backend.createdLocales == ["en-US"])
        #expect(engine.routingTelemetry(for: "s-submit")?.routingReason == .finalSecondary)

        // A language outside the configured pair is logged even when routing falls back.
        lid.setScores(
            SpokenLanguageScores(
                logProbabilitiesByCode: ["ja": log(0.9999), "en": log(0.00005), "zh": log(0.00005)],
                fbankMs: 0.1,
                inferenceMs: 3.0
            )
        )
        try await engine.start(sessionId: "s-japanese")
        capture.emit(samples: shortAudio, level: 0.7)
        engine.stop()
        let japaneseFallback = try #require(await nextFinalResult(&results))
        #expect(japaneseFallback.sessionId == "s-japanese")
        #expect(japaneseFallback.text == "中文")
        let japaneseTelemetry = engine.routingTelemetry(for: "s-japanese")
        #expect(japaneseTelemetry?.routingReason == .lowCandidateMassFallback)
        #expect(japaneseTelemetry?.routedLanguageCode == "zh-CN")
        #expect(japaneseTelemetry?.detectedLanguageCode == "ja")

        // A detached inference can outlive the stop budget and must not delay primary recognition.
        lid.simulateSlowInference()
        try await engine.start(sessionId: "s-timeout")
        capture.emit(samples: shortAudio, level: 0.7)
        let stoppedAt = ContinuousClock.now
        engine.stop()

        let fallback = try #require(await nextFinalResult(&results))
        #expect(ContinuousClock.now - stoppedAt < .seconds(2))
        #expect(fallback.sessionId == "s-timeout")
        #expect(fallback.text == "中文")
        #expect(engine.routingTelemetry(for: "s-timeout")?.routingReason == .lidTimeoutFallback)
        #expect(engine.routingTelemetry(for: "s-timeout")?.routedLanguageCode == "zh-CN")
        #expect(engine.routingTelemetry(for: "s-timeout")?.detectedLanguageCode == nil)
        engine.teardown()
    }

    @MainActor
    @Test func cancelDuringActiveSessionEmitsNoFinalAndSerializesAnalyzerHandoffToSessionB() async throws {
        let suiteName = "EngineCancelHandoffTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(
            finalTextByLocale: ["zh-CN": "session B text"],
            suspendFirstCancel: true
        )
        let lid = FakeLanguageIdentifier(
            scores: SpokenLanguageScores(
                logProbabilitiesByCode: ["zh": log(0.99), "en": log(0.001)], fbankMs: 0.1, inferenceMs: 1.0))

        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            audioCapture: capture,
            recognitionBackend: backend,
            languageIdentifier: lid,
            routingTargetsResolver: { _ in
                SpeechRecognitionSettingsStore.PreparedRoutingTargets(
                    primary: .init(
                        language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: nil
                )
            }
        )

        var results = engine.resultStream.makeAsyncIterator()

        // Start Session A and push audio so Session A creates its analyzer.
        try await engine.start(sessionId: "session-A")
        capture.emit(samples: [Float](repeating: 0.2, count: 1_600), level: 0.5)
        let waitA = ContinuousClock.now + .seconds(2)
        while backend.sessions.isEmpty, ContinuousClock.now < waitA {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(backend.sessions.count == 1)
        let sessionA = backend.sessions[0]

        // Cancel Session A (its cancelAndFinishNow is suspended!) and immediately start Session B.
        engine.cancel()
        try await engine.start(sessionId: "session-B")
        capture.emit(samples: [Float](repeating: 0.3, count: 3_200), level: 0.5)

        // Session B must NOT create/start its analyzer while Session A's cancelAndFinishNow is in flight.
        try await Task.sleep(for: .milliseconds(40))
        #expect(backend.sessions.count == 1)

        // Release Session A's teardown -> Session B now starts its analyzer and finishes cleanly.
        sessionA.resumeCancel()
        engine.stop()

        let final = try #require(await nextFinalResult(&results))
        #expect(final.sessionId == "session-B")
        #expect(final.text == "session B text")
        #expect(backend.sessions.count == 2)
        #expect(backend.sessions[1].fedSamples.count == 3_200)
        engine.teardown()
    }

    @MainActor
    @Test func firstFrameWatchdogFailsCleanlyWhenNoAudioArrives() async throws {
        let suiteName = "EngineWatchdogTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let capture = FakeCapture()
        let backend = FakeRecognitionBackend(finalTextByLocale: [:])
        let engine = AppleSpeechDictationEngine(
            settingsStore: SpeechRecognitionSettingsStore(defaults: defaults),
            audioCapture: capture,
            recognitionBackend: backend,
            configuration: .init(
                routingPolicy: .default,
                maxUnconsumedSamples: 16_000,
                firstFrameTimeout: .milliseconds(60),
                lidStopBudget: .milliseconds(100),
                analyzerStartTimeout: .seconds(1),
                volumeThrottleInterval: .milliseconds(20)
            ),
            routingTargetsResolver: { _ in
                SpeechRecognitionSettingsStore.PreparedRoutingTargets(
                    primary: .init(
                        language: .chineseSimplified, locale: Locale(identifier: "zh-CN")),
                    secondary: nil
                )
            }
        )

        var failures = engine.failureStream.makeAsyncIterator()
        try await engine.start(sessionId: "s-silent-mic")
        let failure = await failures.next()
        #expect(failure?.sessionId == "s-silent-mic")
        #expect(backend.sessions.isEmpty)
        engine.teardown()
    }

    // MARK: - Helpers

    private func nextFinalResult(
        _ iterator: inout AsyncStream<ASRResult>.AsyncIterator
    ) async -> ASRResult? {
        while let result = await iterator.next() {
            if result.isFinal { return result }
        }
        return nil
    }
}

// MARK: - Test Doubles

private final class FakeCapture: ASRAudioCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ASRAudioFrameHandler?
    private(set) var stopCount = 0

    func prepare() async throws {}

    func start(handler: @escaping ASRAudioFrameHandler) async throws {
        lock.withLock { self.handler = handler }
    }

    func stop() {
        lock.withLock {
            stopCount += 1
            handler = nil
        }
    }

    func reset() async throws {}
    func teardown() { stop() }

    func emit(samples: [Float], level: Float) {
        let current = lock.withLock { handler }
        current?(.success(ASRAudioFrame(samples: samples, level: level)))
    }
}

private final class FakeLanguageIdentifier: SpokenLanguageIdentifying, @unchecked Sendable {
    private let lock = NSLock()
    private var scores: SpokenLanguageScores
    private var callCount = 0
    var identifyCallCount: Int { lock.withLock { callCount } }
    private var isSlow = false
    private var sampleCount = 0
    var lastInferenceSampleCount: Int { lock.withLock { sampleCount } }
    var isModelAvailable: Bool = true

    init(scores: SpokenLanguageScores) {
        self.scores = scores
    }

    func preload() async {}
    func unload() {}

    func setScores(_ scores: SpokenLanguageScores) {
        lock.withLock { self.scores = scores }
    }

    func simulateSlowInference() {
        lock.withLock { isSlow = true }
    }

    func identify(samples: [Float]) async throws -> SpokenLanguageScores {
        let (shouldDelay, scores) = lock.withLock {
            callCount += 1
            sampleCount = samples.count
            return (isSlow, scores)
        }
        if shouldDelay {
            await Task.detached { try? await Task.sleep(for: .seconds(3)) }.value
        }
        return scores
    }
}

private final class FakeRecognitionBackend: AppleSpeechRecognitionBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let finalTextByLocale: [String: String]
    private let suspendFirstCancel: Bool
    private(set) var createdLocales: [String] = []
    private(set) var sessions: [FakeRecognitionSession] = []

    init(finalTextByLocale: [String: String], suspendFirstCancel: Bool = false) {
        self.finalTextByLocale = finalTextByLocale
        self.suspendFirstCancel = suspendFirstCancel
    }

    func makeSession(locale: Locale) -> any AppleSpeechRecognitionSession {
        lock.withLock {
            let isFirst = sessions.isEmpty
            let id = locale.identifier
            createdLocales.append(id)
            let session = FakeRecognitionSession(
                finalText: finalTextByLocale[id] ?? "",
                suspendCancel: suspendFirstCancel && isFirst
            )
            sessions.append(session)
            return session
        }
    }
}

private final class FakeRecognitionSession: AppleSpeechRecognitionSession, @unchecked Sendable {
    let updates: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>

    private let continuation: AsyncThrowingStream<AppleSpeechPartialUpdate, any Error>.Continuation
    private let finalText: String
    private let suspendCancel: Bool
    private let lock = NSLock()
    private var samples: [Float] = []
    private var cancelContinuation: CheckedContinuation<Void, Never>?

    var fedSamples: [Float] { lock.withLock { samples } }

    init(finalText: String, suspendCancel: Bool) {
        self.finalText = finalText
        self.suspendCancel = suspendCancel
        (updates, continuation) = AsyncThrowingStream.makeStream()
    }

    func start() async throws {}

    func feed(samples newSamples: [Float]) throws {
        lock.withLock { samples.append(contentsOf: newSamples) }
    }

    func finalizeAndFinish() async throws {
        if !finalText.isEmpty {
            continuation.yield(AppleSpeechPartialUpdate(text: finalText, isFinal: true))
        }
        continuation.finish()
    }

    func cancelAndFinishNow() async {
        continuation.finish()
        if suspendCancel {
            await withCheckedContinuation { cont in
                lock.withLock { cancelContinuation = cont }
            }
        }
    }

    func resumeCancel() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            let c = cancelContinuation
            cancelContinuation = nil
            return c
        }
        cont?.resume()
    }
}
