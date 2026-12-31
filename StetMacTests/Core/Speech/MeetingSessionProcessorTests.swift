#if os(macOS)
    import Foundation
    import StetCore
    import Testing

    @testable import Stet

    @Suite("Meeting Session Processor")
    struct MeetingSessionProcessorTests {
        @Test func ordinaryTranscriptionSkipsDiarizationAndSpeakerIdentity() async throws {
            let processor = MeetingSessionProcessor(
                sampleRate: 100,
                diarize: { _ in
                    Issue.record("Unexpected diarization"); return []
                },
                transcribe: { _ in "ordinary meeting" },
                identify: { _ in
                    Issue.record("Unexpected speaker identity"); return SpeakerMatch(identity: .other, similarity: nil)
                }
            )
            let turns = try await processor.process(samples: [0.1], separateSpeakers: false)
            #expect(turns.map(\.text) == ["ordinary meeting"])
        }

        @Test func emptySamplesProduceNoTurns() async throws {
            let processor = MeetingSessionProcessor(
                sampleRate: 16_000,
                diarize: { _ in [] },
                transcribe: { _ in "should not run" },
                identify: { _ in SpeakerMatch(identity: .self, similarity: 1) }
            )

            let turns = try await processor.process(samples: [])
            #expect(turns.isEmpty)
        }

        @Test func missingRegionsFallBackToASingleSpeakerTurn() async throws {
            let processor = MeetingSessionProcessor(
                sampleRate: 16_000,
                diarize: { _ in [] },
                transcribe: { _ in "solo" },
                identify: { _ in SpeakerMatch(identity: .other, similarity: nil) }
            )

            let turns = try await processor.process(samples: [0, 0, 0, 0])
            #expect(turns.count == 1)
            #expect(turns[0].speakerLabel == "Speaker 1")
            #expect(turns[0].text == "solo")
            #expect(!turns[0].isOverlap)
        }

        @Test func overlapIsUnresolvedAndIdentityIsCachedPerTrack() async throws {
            let identifyCount = CallCounter()
            let processor = MeetingSessionProcessor(
                sampleRate: 16_000,
                turnPostProcessingConfiguration: .raw,
                diarize: { _ in
                    [
                        DiarizedRegion(
                            speakerTrack: 0,
                            startSample: 0,
                            endSample: 2,
                            activityConfidence: 1,
                            isOverlap: false
                        ),
                        DiarizedRegion(
                            speakerTrack: 0,
                            startSample: 2,
                            endSample: 4,
                            activityConfidence: 1,
                            isOverlap: false
                        ),
                        DiarizedRegion(
                            speakerTrack: nil,
                            startSample: 4,
                            endSample: 6,
                            activityConfidence: 1,
                            isOverlap: true
                        ),
                        DiarizedRegion(
                            speakerTrack: 1,
                            startSample: 6,
                            endSample: 8,
                            activityConfidence: 1,
                            isOverlap: false
                        ),
                        Self.region(0, 8, 10),
                    ]
                },
                transcribe: { _ in "text" },
                identify: { _ in
                    let count = identifyCount.increment()
                    if count == 1 {
                        return SpeakerMatch(identity: .self, similarity: 0.9)
                    }
                    return SpeakerMatch(identity: .other, similarity: 0.2)
                }
            )

            let turns = try await processor.process(samples: Array(repeating: 0.1, count: 10))
            #expect(identifyCount.value == 2)
            #expect(turns.map(\.speakerLabel) == ["Me", "Unresolved", "Speaker 2", "Me"])
            #expect(turns[1].isOverlap)
            #expect(turns.allSatisfy { $0.text == "text" })
        }

        @Test func transcriptionLifecycleFinishesAfterSuccessAndFailure() async throws {
            let successPrepare = CallCounter()
            let successFinish = CallCounter()
            let success = MeetingSessionProcessor(
                sampleRate: 100,
                prepareTranscription: { successPrepare.increment() },
                finishTranscription: { successFinish.increment() },
                diarize: { _ in [] },
                transcribe: { _ in "ok" },
                identify: { _ in SpeakerMatch(identity: .other, similarity: nil) }
            )
            _ = try await success.process(samples: [0.1])
            #expect(successPrepare.value == 1)
            #expect(successFinish.value == 1)

            let failurePrepare = CallCounter()
            let failureFinish = CallCounter()
            let failure = MeetingSessionProcessor(
                sampleRate: 100,
                prepareTranscription: { failurePrepare.increment() },
                finishTranscription: { failureFinish.increment() },
                diarize: { _ in throw TestFailure.expected },
                transcribe: { _ in "unused" },
                identify: { _ in SpeakerMatch(identity: .other, similarity: nil) }
            )
            await #expect(throws: TestFailure.expected) {
                _ = try await failure.process(samples: [0.1])
            }
            #expect(failurePrepare.value == 1)
            #expect(failureFinish.value == 1)
        }

        @Test func mergesSameSpeakerAcrossShortSilenceBeforeTranscription() async throws {
            let transcriptionCount = CallCounter()
            let processor = MeetingSessionProcessor(
                sampleRate: 100,
                diarize: { _ in
                    [
                        DiarizedRegion(
                            speakerTrack: 0,
                            startSample: 0,
                            endSample: 100,
                            activityConfidence: 0.8,
                            isOverlap: false
                        ),
                        DiarizedRegion(
                            speakerTrack: 0,
                            startSample: 125,
                            endSample: 200,
                            activityConfidence: 0.9,
                            isOverlap: false
                        ),
                    ]
                },
                transcribe: { samples in
                    transcriptionCount.increment()
                    #expect(samples.count == 200)
                    return "one turn"
                },
                identify: { _ in SpeakerMatch(identity: .self, similarity: 0.9) }
            )

            let turns = try await processor.process(samples: Array(repeating: 0.1, count: 200))

            #expect(transcriptionCount.value == 1)
            #expect(turns.count == 1)
            #expect(turns[0].startSeconds == 0)
            #expect(turns[0].endSeconds == 2)
        }

        @Test func preservesSpeakerChangesShortTurnsAndOverlap() {
            let regions = [
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: 0,
                    endSample: 100,
                    activityConfidence: 1,
                    isOverlap: false
                ),
                DiarizedRegion(
                    speakerTrack: 1,
                    startSample: 100,
                    endSample: 110,
                    activityConfidence: 1,
                    isOverlap: false
                ),
                DiarizedRegion(
                    speakerTrack: nil,
                    startSample: 110,
                    endSample: 120,
                    activityConfidence: 1,
                    isOverlap: true
                ),
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: 120,
                    endSample: 200,
                    activityConfidence: 1,
                    isOverlap: false
                ),
            ]

            let planned = MeetingTurnPostProcessor(sampleRate: 100, configuration: .raw)
                .plan(regions: regions, sampleCount: 200)

            #expect(planned.count == 4)
            #expect(planned.map(\.speakerTrack) == [0, 1, nil, 0])
            #expect(planned.map(\.isOverlap) == [false, false, true, false])
            #expect(planned[1].endSample - planned[1].startSample == 10)
        }

        @Test func mergeThresholdIsInclusiveAndLongerGapRemainsSeparate() {
            let regions = [
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: 0,
                    endSample: 100,
                    activityConfidence: 1,
                    isOverlap: false
                ),
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: 200,
                    endSample: 300,
                    activityConfidence: 1,
                    isOverlap: false
                ),
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: 401,
                    endSample: 500,
                    activityConfidence: 1,
                    isOverlap: false
                ),
            ]

            let planned = MeetingTurnPostProcessor(sampleRate: 100)
                .plan(regions: regions, sampleCount: 500)

            #expect(planned.count == 2)
            #expect(planned[0].startSample == 0)
            #expect(planned[0].endSample == 300)
            #expect(planned[1].startSample == 401)
        }

        @Test func clipsInvalidRegionsAndCapsTranscriptionWindows() {
            let regions = [
                DiarizedRegion(
                    speakerTrack: 0,
                    startSample: -20,
                    endSample: 250,
                    activityConfidence: 0.7,
                    isOverlap: false
                ),
                DiarizedRegion(
                    speakerTrack: 1,
                    startSample: 250,
                    endSample: 500,
                    activityConfidence: .nan,
                    isOverlap: false
                ),
            ]
            var configuration = MeetingTurnPostProcessingConfiguration.raw
            configuration.maximumTranscriptionWindowSeconds = 1

            let planned = MeetingTurnPostProcessor(
                sampleRate: 100,
                configuration: configuration
            ).plan(regions: regions, sampleCount: 220)

            #expect(planned.map(\.startSample) == [0, 100, 200])
            #expect(planned.map(\.endSample) == [100, 200, 220])
        }

        @Test func absorbsShortOverlapBetweenMatchingSpeakers() {
            let regions = [Self.region(0, 0, 100), Self.region(nil, 130, 210, overlap: true), Self.region(0, 245, 340)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 340)

            #expect(planned.map(\.speakerTrack) == [0])
            #expect(planned.map(\.isOverlap) == [false])
            #expect(planned.map(\.endSample) == [340])
        }

        @Test func absorbsOverlapAdjacentToOnlyOneSpeaker() {
            let overlap = Self.region(nil, 100, 180, overlap: true)
            let regions = [Self.region(0, 0, 100), overlap, Self.region(1, 216, 310)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 310)

            #expect(planned.map(\.speakerTrack) == [0, 1])
            #expect(planned.map(\.endSample) == [180, 310])
        }

        @Test func keepsOverlapAdjacentToDifferentSpeakers() {
            let overlap = Self.region(nil, 100, 180, overlap: true)
            let regions = [Self.region(0, 0, 100), overlap, Self.region(1, 215, 310)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 310)

            #expect(planned.map(\.speakerTrack) == [0, nil, 1])
            #expect(planned.map(\.isOverlap) == [false, true, false])
        }

        @Test(arguments: [false, true])
        func absorbsShortPingPongBridge(bridgeIsOverlap: Bool) {
            let regions = [
                Self.region(0, 0, 100), Self.region(1, 150, 200, overlap: bridgeIsOverlap), Self.region(0, 250, 380),
            ]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 380)

            #expect(planned.map(\.speakerTrack) == [0])
            #expect(planned.map(\.endSample) == [380])
        }

        @Test func filtersIsolatedShortTurnsButKeepsASoleTurn() {
            let short = Self.region(1, 150, 184)
            let regions = [Self.region(0, 0, 100), short, Self.region(2, 300, 335)]
            let planner = MeetingTurnPostProcessor(sampleRate: 100)

            #expect(planner.plan(regions: regions, sampleCount: 400).map(\.speakerTrack) == [0, 2])
            #expect(planner.plan(regions: [short], sampleCount: 400).map(\.speakerTrack) == [1])
        }

        @Test func transcribesBothTurnsWhenEveryTurnIsShorterThanTheMinimum() async throws {
            let transcriptions = CallCounter()
            let processor = MeetingSessionProcessor(
                sampleRate: 100,
                diarize: { _ in [Self.region(0, 0, 30), Self.region(1, 30, 60)] },
                transcribe: { samples in
                    #expect(samples.count == 30)
                    transcriptions.increment()
                    return "text"
                },
                identify: { _ in SpeakerMatch(identity: .other, similarity: nil) }
            )

            let turns = try await processor.process(samples: Array(repeating: 0.1, count: 60))

            #expect(transcriptions.value == 2)
            #expect(turns.map(\.speakerLabel) == ["Speaker 1", "Speaker 2"])
            #expect(turns.map(\.text) == ["text", "text"])
        }

        @Test func mergesBeforeApplyingTheHardWindowCap() {
            let regions = [Self.region(0, 0, 1_950), Self.region(0, 2_000, 2_700)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 2_700)

            #expect(planned.map(\.startSample) == [0, 2_000])
            #expect(planned.map(\.endSample) == [2_000, 2_700])
        }

        @Test(arguments: [2_400, 3_200])
        func longTurnsSplitAtTheSilenceValley(sampleCount: Int) throws {
            let samples = Self.samplesWithSilence(count: sampleCount)
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(
                regions: [Self.region(0, 0, sampleCount)], sampleCount: sampleCount, samples: samples
            )

            #expect(planned.count == 2)
            let first = try #require(planned.first)
            #expect((1_498...1_503).contains(first.endSample))
            #expect(planned.last?.audioStartSample == first.endSample)
            #expect(planned.last?.endSample == sampleCount)
        }

        @Test func padsOnlyIntoAvailableGapsUpToTheMidpoint() {
            let regions = [Self.region(0, 20, 100), Self.region(1, 121, 200), Self.region(2, 200, 290)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 300)

            #expect(planned.map(\.startSample) == [20, 121, 200])
            #expect(planned.map(\.endSample) == [100, 200, 290])
            #expect(planned.map(\.audioStartSample) == [5, 110, 200])
            #expect(planned.map(\.audioEndSample) == [110, 200, 300])
        }

        @Test func paddingKeepsOriginalBoundsWhenRegionsOverlap() {
            let regions = [Self.region(0, 0, 150), Self.region(1, 100, 200)]
            let planned = MeetingTurnPostProcessor(sampleRate: 100).plan(regions: regions, sampleCount: 210)

            #expect(planned.map(\.audioStartSample) == [0, 100])
            #expect(planned.map(\.audioEndSample) == [150, 210])
        }

        @Test func routesUngainedUnpaddedAudioToIdentityAndPaddedGainedAudioToASR() async throws {
            let diarizationSamples = (0..<225).map { Float($0) / 1_000 }
            let transcriptionSamples = diarizationSamples.map { $0 + 0.25 }
            let identityCount = CallCounter()
            let transcriptionCount = CallCounter()
            let processor = MeetingSessionProcessor(
                sampleRate: 100,
                diarize: { received in
                    #expect(received == diarizationSamples)
                    return [Self.region(0, 20, 100), Self.region(1, 120, 200)]
                },
                transcribe: { received in
                    let range = transcriptionCount.increment() == 1 ? 5..<110 : 110..<215
                    #expect(received == Array(transcriptionSamples[range]))
                    return "text"
                },
                identify: { received in
                    let range = identityCount.increment() == 1 ? 20..<100 : 120..<200
                    #expect(received == Array(diarizationSamples[range]))
                    return SpeakerMatch(identity: .other, similarity: nil)
                }
            )

            let turns = try await processor.process(
                diarizationSamples: diarizationSamples, transcriptionSamples: transcriptionSamples
            )

            #expect(identityCount.value == 2)
            #expect(transcriptionCount.value == 2)
            #expect(turns.map(\.startSeconds) == [0.2, 1.2])
            #expect(turns.map(\.endSeconds) == [1, 2])
        }

        @Test func ordinaryMeetingFindsSilenceInTheUngainedAudio() async throws {
            let diarizationSamples = Self.samplesWithSilence(count: 2_400)
            let transcriptionSamples = [Float](repeating: 0.4, count: diarizationSamples.count)
            let transcriptions = CallCounter()
            let processor = MeetingSessionProcessor(
                sampleRate: 100,
                diarize: { _ in
                    Issue.record("Unexpected diarization")
                    return []
                },
                transcribe: { received in
                    #expect(received.allSatisfy { $0 == 0.4 })
                    if transcriptions.increment() == 1 {
                        #expect((1_498...1_503).contains(received.count))
                    }
                    return "text"
                },
                identify: { _ in
                    Issue.record("Unexpected speaker identity")
                    return SpeakerMatch(identity: .other, similarity: nil)
                }
            )

            let turns = try await processor.process(
                diarizationSamples: diarizationSamples, transcriptionSamples: transcriptionSamples,
                separateSpeakers: false
            )

            #expect(transcriptions.value == 2)
            #expect(turns.map(\.speakerLabel) == ["Speaker 1", "Speaker 1"])
            #expect(turns.last?.endSeconds == 24)
        }

        private static func region(_ track: Int?, _ start: Int, _ end: Int, overlap: Bool = false) -> DiarizedRegion {
            DiarizedRegion(
                speakerTrack: track, startSample: start, endSample: end, activityConfidence: 1, isOverlap: overlap
            )
        }

        private static func samplesWithSilence(count: Int) -> [Float] {
            var samples = [Float](repeating: 0.1, count: count)
            samples.replaceSubrange(1_490..<1_511, with: repeatElement(0, count: 21))
            return samples
        }

    }

    private enum TestFailure: Error {
        case expected
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int {
            lock.withLock { count }
        }

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }
#endif
