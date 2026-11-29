import Foundation
import StetAI
import StetCore
import SwiftData
import Testing
import UIKit
@testable import StetMobile

struct KeyboardDictationSupportTests {
    @Test func webAudioPCMDecoderConvertsInt16LittleEndianAndScalesRMS() throws {
        let int16Samples: [Int16] = [0, 16_384, -16_384, 32_767, -32_768]
        var bytes = Data(capacity: int16Samples.count * 2)
        for sample in int16Samples {
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }

        let frame = try #require(
            WebAudioPCMDecoder.decodeFrame(base64PCM: bytes.base64EncodedString(), rms: 0.04)
        )

        #expect(frame.samples.count == 5)
        #expect(abs(frame.samples[0] - 0.0) < 0.0001)
        #expect(abs(frame.samples[1] - 0.5) < 0.0001)
        #expect(abs(frame.samples[2] - (-0.5)) < 0.0001)
        #expect(frame.samples[3] > 0.999)
        #expect(abs(frame.samples[4] - (-1.0)) < 0.0001)
        #expect(abs(frame.level - 0.6) < 0.0001)
    }

    @Test func webAudioPCMDecoderRejectsInvalidOrEmptyBase64() {
        #expect(WebAudioPCMDecoder.decodeFrame(base64PCM: "", rms: 0.1) == nil)
        #expect(WebAudioPCMDecoder.decodeFrame(base64PCM: "!!!not-base64!!!", rms: 0.1) == nil)
        #expect(WebAudioPCMDecoder.decodeFrame(base64PCM: Data([0x01]).base64EncodedString(), rms: 0.1) == nil)
    }

    @Test func webAudioPCMDecoderClampsRMSLevelToUnitInterval() throws {
        var sample: Int16 = Int16(1000).littleEndian
        let data = Data(bytes: &sample, count: MemoryLayout<Int16>.size)

        let loud = try #require(WebAudioPCMDecoder.decodeFrame(base64PCM: data.base64EncodedString(), rms: 10.0))
        #expect(loud.level == 1.0)

        let nan = try #require(WebAudioPCMDecoder.decodeFrame(base64PCM: data.base64EncodedString(), rms: .nan))
        #expect(nan.level == 0.0)
    }

    @Test func keyboardRecordQueuePersistsAndDrainsAtomically() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StetKeyboardQueueTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let queue = KeyboardDictationRecordQueue(baseDirectoryURL: dir)
        let first = PendingKeyboardDictationRecord(
            id: "rec-1",
            rawText: "uh hello world",
            llmText: "Hello, world!",
            finalText: "Hello, world!",
            startedAt: Date(timeIntervalSince1970: 1_000),
            completedAt: Date(timeIntervalSince1970: 1_004),
            durationSeconds: 4.0
        )
        let second = PendingKeyboardDictationRecord(
            id: "rec-2",
            rawText: "second note",
            llmText: nil,
            finalText: "second note",
            startedAt: Date(timeIntervalSince1970: 2_000),
            completedAt: Date(timeIntervalSince1970: 2_002),
            durationSeconds: 2.0
        )

        queue.enqueue(first)
        queue.enqueue(second)

        let drained = queue.drainAll()
        #expect(drained == [first, second])
        #expect(queue.drainAll().isEmpty)
    }

    @MainActor
    @Test func syncedActivityRecorderDrainsQueuedKeyboardRecordsIntoHistoryAndStats() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("StetKeyboardDrainTests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let queue = KeyboardDictationRecordQueue(baseDirectoryURL: dir)
        queue.enqueue(
            PendingKeyboardDictationRecord(
                id: "kbd-1",
                rawText: "raw speech",
                llmText: "Polished speech.",
                finalText: "Polished speech.",
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                completedAt: Date(timeIntervalSince1970: 1_700_000_003),
                durationSeconds: 3.0
            )
        )

        let container = try StetCloudDataContainer.makeInMemoryContainer()
        let recorder = SyncedDictationActivityRecorder(
            recordHistory: { rawText, llmText, finalText, bundleID, appName, timestamp in
                let context = ModelContext(container)
                context.insert(
                    HistoryEntry(
                        timestamp: timestamp,
                        rawText: rawText,
                        llmText: llmText,
                        finalText: finalText,
                        targetBundleID: bundleID,
                        targetAppName: appName,
                        status: .completed
                    )
                )
                try? context.save()
            },
            statsModel: DictationStatsModel(modelContainer: container),
            bundleIdentifier: "NaichengDeng.StetMobile",
            appName: "Stet iOS",
            asyncStatsRecording: false
        )

        recorder.drainPendingKeyboardRecords(from: queue)

        let context = ModelContext(container)
        let entries = try context.fetch(FetchDescriptor<HistoryEntry>())
        #expect(entries.count == 1)
        #expect(entries[0].rawText == "raw speech")
        #expect(entries[0].llmText == "Polished speech.")
        #expect(entries[0].finalText == "Polished speech.")

        let sessions = try context.fetch(FetchDescriptor<DictationSessionRecord>())
        #expect(sessions.count == 1)
        #expect(sessions[0].durationSeconds == 3.0)
        #expect(queue.drainAll().isEmpty)
    }

    @MainActor
    @Test func appGroupMigrationCopiesLegacySettingsOnceWithoutOverwritingSharedValues() throws {
        let legacySuite = "StetLegacyDefaults.\(UUID().uuidString)"
        let sharedSuite = "StetSharedDefaults.\(UUID().uuidString)"
        let legacy = try #require(UserDefaults(suiteName: legacySuite))
        let shared = try #require(UserDefaults(suiteName: sharedSuite))
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            shared.removePersistentDomain(forName: sharedSuite)
        }

        let catalog = RewriteModelCatalogSource(.bundled)
        let secrets = SharedKeychainSecretStore.iOS()
        let oldRewrite = RewriteSettingsStore(
            defaults: legacy, keys: .iOS, secretStore: secrets, supportedProviders: [.openAI, .deepSeek],
            catalogSource: catalog)
        let keyboardRewrite = RewriteSettingsStore(
            defaults: shared, keys: .iOS, secretStore: secrets, supportedProviders: [.openAI, .deepSeek],
            catalogSource: catalog)
        legacy.set("ja-JP", forKey: "dictation.speechRecognitionLanguage")
        oldRewrite.isRewriteEnabled = false
        oldRewrite.selectedProvider = .deepSeek
        let modelID = try #require(catalog.snapshot().provider(.deepSeek)?.defaultModelID)
        legacy.set(" \(modelID) ", forKey: RewriteSettingsKeys.legacyIOSModel)
        legacy.set(["Stet", "Raycast"], forKey: "dictionary.entries")
        shared.set("en-US", forKey: "dictation.speechRecognitionLanguage")

        StetMobileAppGroup.migrateLegacyStandardDefaultsIfNeeded(from: legacy, to: shared)

        // Existing shared value must be preserved; missing keys are copied from legacy.
        #expect(shared.string(forKey: "dictation.speechRecognitionLanguage") == "en-US")
        #expect(!keyboardRewrite.isRewriteEnabled)
        #expect(shared.stringArray(forKey: "dictionary.entries") == ["Stet", "Raycast"])

        keyboardRewrite.migrateLegacyModelIfNeeded()
        #expect(keyboardRewrite.selectedProvider == .deepSeek)
        #expect(keyboardRewrite.selection.preferredModelID == modelID)

        let reader = AppGroupDictionaryReader(defaults: shared)
        #expect(reader.loadIsEnabled() == true)
        #expect(reader.loadEntries() == ["Stet", "Raycast"])

        // Subsequent legacy edits do not overwrite shared values after migration marker is set.
        oldRewrite.isRewriteEnabled = true
        StetMobileAppGroup.migrateLegacyStandardDefaultsIfNeeded(from: legacy, to: shared)
        #expect(!keyboardRewrite.isRewriteEnabled)
    }

    @Test func onDemandCaptureDoesNotStartHardwareDuringPrepareAndStopsImmediately() async throws {
        let hardware = FakeOnDemandHardware()
        let capture = OnDemandASRAudioCapture(strategy: .builtInPreferred, hardware: hardware)

        try await capture.prepare()
        #expect(hardware.prepareCount == 0)
        #expect(!hardware.isRunning)

        var received = 0
        try await capture.start { result in
            if case .success = result {
                received += 1
            }
        }
        #expect(hardware.prepareCount == 1)
        #expect(hardware.isRunning)

        hardware.emit(.success(ASRAudioFrame(samples: [0.25], level: 0.5)))
        #expect(received == 1)

        capture.stop()
        #expect(!hardware.isRunning)
        #expect(hardware.teardownCount == 1)

        hardware.emit(.success(ASRAudioFrame(samples: [0.5], level: 0.8)))
        #expect(received == 1)
    }

    @Test func returnKeyPresentationMapsHostReturnKeyTypes() {
        #expect(KeyboardReturnKeyPresentation.title(for: .send) == "send")
        #expect(KeyboardReturnKeyPresentation.title(for: .search) == "search")
        #expect(KeyboardReturnKeyPresentation.title(for: .google) == "search")
        #expect(KeyboardReturnKeyPresentation.title(for: .done) == "done")
        #expect(KeyboardReturnKeyPresentation.title(for: .go) == "go")
        #expect(KeyboardReturnKeyPresentation.title(for: .next) == "next")
        #expect(KeyboardReturnKeyPresentation.title(for: .default) == "return")
        #expect(KeyboardReturnKeyPresentation.title(for: nil) == "return")
    }

    @Test func lastDictationUndoTrackerHandlesDeleteReconcileAndSafeConsume() {
        var tracker = KeyboardLastDictationUndoTracker()
        #expect(!tracker.canUndo)

        tracker.recordInsertion("   ")
        #expect(!tracker.canUndo)

        tracker.recordInsertion("你好😀!")
        #expect(tracker.canUndo)

        tracker.handleManualBackwardDelete()
        #expect(tracker.lastInsertedText == "你好😀")

        // Still matches when host exposes trailing window or full prefix.
        tracker.reconcile(documentContextBeforeInput: "prefix 你好😀")
        #expect(tracker.canUndo)
        tracker.reconcile(documentContextBeforeInput: "好😀")
        #expect(tracker.canUndo)

        // Consumes grapheme count when context still matches.
        #expect(tracker.consumeUndoDeleteCount(documentContextBeforeInput: "prefix 你好😀") == 3)
        #expect(!tracker.canUndo)

        // Invalidates safely when user moves the cursor elsewhere.
        tracker.recordInsertion("hello")
        tracker.reconcile(documentContextBeforeInput: "somewhere else")
        #expect(!tracker.canUndo)

        tracker.recordInsertion("world")
        #expect(tracker.consumeUndoDeleteCount(documentContextBeforeInput: "different") == 0)
        #expect(!tracker.canUndo)
    }

    @Test func cursorTrackpadWaitsForThresholdAndTracksIncrementalSteps() {
        var trackpad = KeyboardCursorTrackpad(activationThreshold: 10, pointsPerCharacter: 12)
        #expect(!trackpad.isActive)

        #expect(trackpad.update(translationX: 9) == 0)
        #expect(!trackpad.isActive)

        #expect(trackpad.update(translationX: 10) == 0)
        #expect(trackpad.isActive)

        #expect(trackpad.update(translationX: 22) == 1)
        #expect(trackpad.update(translationX: 35) == 1)
        #expect(trackpad.update(translationX: 20) == -2)
        #expect(trackpad.update(translationX: -22) == -1)

        trackpad.reset()
        #expect(!trackpad.isActive)
        #expect(trackpad.update(translationX: -22) == -1)
    }

    @Test func wingKeysAndLanguageSwitchAdaptPunctuationWhileKeepingHalfWidthSymbols() {
        #expect(KeyboardWingKeys.leftSymbols == ["/", "@", "#", "-"])
        #expect(KeyboardWingKeys.rightPunctuation(for: .chineseSimplified) == ["，", "。", "？"])
        #expect(KeyboardWingKeys.rightPunctuation(for: .englishUS) == [",", ".", "?"])
        #expect(KeyboardWingKeys.rightPunctuation(for: .japanese) == ["、", "。", "？"])

        #expect(KeyboardLanguageSwitch.shortBadge(for: .chineseSimplified) == "中")
        #expect(KeyboardLanguageSwitch.shortBadge(for: .englishUS) == "EN")
        #expect(KeyboardLanguageSwitch.nextLanguage(after: .chineseSimplified) == .englishUS)
        #expect(KeyboardLanguageSwitch.nextLanguage(after: .englishUS) == .chineseSimplified)
    }
}

nonisolated private final class FakeOnDemandHardware: ASRAudioCaptureHardware, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var handler: ASRAudioFrameHandler?
    private var prepares = 0
    private var teardowns = 0

    var isRunning: Bool { lock.withLock { running } }
    var prepareCount: Int { lock.withLock { prepares } }
    var teardownCount: Int { lock.withLock { teardowns } }

    func prepare(frameHandler: @escaping ASRAudioFrameHandler) async throws -> ASRAudioRouteResolution {
        lock.withLock {
            prepares += 1
            running = true
            handler = frameHandler
        }
        return .preferredInputActive
    }

    func rebuild(frameHandler: @escaping ASRAudioFrameHandler) async throws -> ASRAudioRouteResolution {
        try await prepare(frameHandler: frameHandler)
    }

    func teardown() {
        lock.withLock {
            teardowns += 1
            running = false
            handler = nil
        }
    }

    func emit(_ result: Result<ASRAudioFrame, ASRAudioCaptureError>) {
        let active = lock.withLock { handler }
        active?(result)
    }
}
