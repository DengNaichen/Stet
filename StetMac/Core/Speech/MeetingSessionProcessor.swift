#if os(macOS)
    import Accelerate
    import Foundation
    import StetCore

    nonisolated struct MeetingTurnPostProcessingConfiguration: Equatable, Sendable {
        var sameSpeakerMergeGapSeconds = 1.0
        var maximumTranscriptionWindowSeconds = 20.0
        var silenceSplitMinimumWindowSeconds = 12.0
        var maximumAbsorbableOverlapSeconds = 0.8
        var maximumAbsorbableBridgeSeconds = 0.5
        var minimumIsolatedTurnSeconds = 0.35
        var transcriptionPaddingSeconds = 0.15

        static let raw = Self(
            sameSpeakerMergeGapSeconds: 0.30,
            silenceSplitMinimumWindowSeconds: 20,
            maximumAbsorbableOverlapSeconds: 0,
            maximumAbsorbableBridgeSeconds: 0,
            minimumIsolatedTurnSeconds: 0,
            transcriptionPaddingSeconds: 0
        )
    }

    nonisolated struct PlannedMeetingTurn: Equatable, Sendable {
        let speakerTrack: Int?
        let startSample: Int
        let endSample: Int
        let activityConfidence: Double
        let isOverlap: Bool
        var audioStartSample: Int
        var audioEndSample: Int

        init(
            speakerTrack: Int?, startSample: Int, endSample: Int, activityConfidence: Double, isOverlap: Bool,
            audioStartSample: Int? = nil, audioEndSample: Int? = nil
        ) {
            self.speakerTrack = speakerTrack
            self.startSample = startSample
            self.endSample = endSample
            self.activityConfidence = activityConfidence
            self.isOverlap = isOverlap
            self.audioStartSample = audioStartSample ?? startSample
            self.audioEndSample = audioEndSample ?? endSample
        }
    }

    nonisolated struct MeetingTurnPostProcessor: Sendable {
        var sampleRate: Int
        var configuration = MeetingTurnPostProcessingConfiguration()

        func plan(
            regions: [DiarizedRegion], sampleCount: Int, samples: [Float]? = nil
        ) -> [PlannedMeetingTurn] {
            guard sampleRate > 0, sampleCount > 0 else { return [] }

            var valid = regions.compactMap { region -> DiarizedRegion? in
                guard region.activityConfidence.isFinite else { return nil }
                var clipped = region
                clipped.startSample = max(0, min(region.startSample, sampleCount))
                clipped.endSample = min(region.endSample, sampleCount)
                return clipped.endSample > clipped.startSample ? clipped : nil
            }.sorted { ($0.startSample, $0.endSample) < ($1.startSample, $1.endSample) }

            absorbShortOverlaps(in: &valid)
            absorbShortBridges(in: &valid)
            var merged = mergeSameSpeakerRegions(valid)
            let minimum = sampleOffset(seconds: configuration.minimumIsolatedTurnSeconds)
            if merged.count > 1, minimum > 0 {
                let kept = merged.filter { $0.endSample - $0.startSample >= minimum }
                if !kept.isEmpty { merged = kept }
            }

            var windows = splitIntoWindows(merged, sampleCount: sampleCount, samples: samples)
            applyPadding(to: &windows, sampleCount: sampleCount)
            return windows
        }

        private func absorbShortOverlaps(in regions: inout [DiarizedRegion]) {
            let maximum = sampleOffset(seconds: configuration.maximumAbsorbableOverlapSeconds)
            guard maximum > 0, regions.count > 1 else { return }
            let maximumGap = sampleOffset(seconds: 0.35)

            for index in regions.indices {
                let current = regions[index]
                guard current.isOverlap, current.endSample - current.startSample <= maximum else { continue }
                let before = index > 0 ? regions[index - 1] : nil
                let after = index + 1 < regions.count ? regions[index + 1] : nil
                let previousTrack = before.flatMap {
                    !$0.isOverlap && current.startSample - $0.endSample <= maximumGap ? $0.speakerTrack : nil
                }
                let nextTrack = after.flatMap {
                    !$0.isOverlap && $0.startSample - current.endSample <= maximumGap ? $0.speakerTrack : nil
                }
                if let previousTrack, let nextTrack, previousTrack != nextTrack { continue }
                guard let track = previousTrack ?? nextTrack else { continue }
                regions[index].speakerTrack = track
                regions[index].isOverlap = false
            }
        }

        private func absorbShortBridges(in regions: inout [DiarizedRegion]) {
            let maximum = sampleOffset(seconds: configuration.maximumAbsorbableBridgeSeconds)
            guard maximum > 0, regions.count >= 3 else { return }
            let maximumGap = sampleOffset(seconds: 0.5)

            for index in 1..<(regions.count - 1) {
                let before = regions[index - 1]
                let current = regions[index]
                let after = regions[index + 1]
                guard !before.isOverlap, !after.isOverlap, let track = before.speakerTrack, track == after.speakerTrack,
                    current.isOverlap || current.speakerTrack != track,
                    current.endSample - current.startSample <= maximum,
                    current.startSample - before.endSample <= maximumGap,
                    after.startSample - current.endSample <= maximumGap
                else { continue }
                regions[index].speakerTrack = track
                regions[index].isOverlap = false
            }
        }

        private func mergeSameSpeakerRegions(_ regions: [DiarizedRegion]) -> [DiarizedRegion] {
            let mergeGap = sampleOffset(seconds: configuration.sameSpeakerMergeGapSeconds)
            var merged: [DiarizedRegion] = []
            for region in regions {
                if let last = merged.last,
                    !last.isOverlap, !region.isOverlap, let track = last.speakerTrack, track == region.speakerTrack,
                    region.startSample >= last.endSample, region.startSample - last.endSample <= mergeGap
                {
                    merged[merged.count - 1].endSample = region.endSample
                    merged[merged.count - 1].activityConfidence = max(
                        last.activityConfidence, region.activityConfidence)
                } else {
                    merged.append(region)
                }
            }
            return merged
        }

        private func splitIntoWindows(
            _ regions: [DiarizedRegion], sampleCount: Int, samples: [Float]?
        ) -> [PlannedMeetingTurn] {
            let maximum = max(
                1, sampleOffset(seconds: configuration.maximumTranscriptionWindowSeconds, fallback: sampleCount))
            let minimumSearch = max(
                1, sampleOffset(seconds: configuration.silenceSplitMinimumWindowSeconds, fallback: maximum))

            var windows: [PlannedMeetingTurn] = []
            for region in regions {
                var start = region.startSample
                while start < region.endSample {
                    let remaining = region.endSample - start
                    var end = start + min(remaining, maximum)
                    if remaining > maximum, minimumSearch < maximum, let samples, samples.count >= sampleCount {
                        let search: ClosedRange<Int>
                        if Double(remaining) <= Double(maximum) * 1.35 {
                            // Keep the last two windows substantial when a split near the cap would leave a short tail.
                            let lower = start + max(1, Int(Double(remaining) * 0.35))
                            let upper = start + min(maximum, max(1, Int(Double(remaining) * 0.70)))
                            search = lower...upper
                        } else {
                            search = (start + minimumSearch)...end
                        }
                        end = findSilenceValley(in: samples, search: search)
                    }
                    windows.append(
                        PlannedMeetingTurn(
                            speakerTrack: region.speakerTrack,
                            startSample: start,
                            endSample: end,
                            activityConfidence: region.activityConfidence,
                            isOverlap: region.isOverlap
                        )
                    )
                    start = end
                }
            }
            return windows.sorted { ($0.startSample, $0.endSample) < ($1.startSample, $1.endSample) }
        }

        private func findSilenceValley(in samples: [Float], search: ClosedRange<Int>) -> Int {
            let hop = max(1, sampleOffset(seconds: 0.01))
            guard search.upperBound - search.lowerBound > 2 * hop else { return search.upperBound }
            let halfWindow = max(1, sampleOffset(seconds: 0.08))

            return samples.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return search.upperBound }
                var bestPosition = search.upperBound
                var lowestPower = Float.greatestFiniteMagnitude
                for position in stride(from: search.lowerBound, through: search.upperBound, by: hop) {
                    let start = max(0, position - halfWindow)
                    let end = position + min(samples.count - position, halfWindow)
                    var power: Float = 0
                    vDSP_measqv(base + start, 1, &power, vDSP_Length(end - start))
                    if power < lowestPower {
                        lowestPower = power
                        bestPosition = position
                    }
                }
                return bestPosition
            }
        }

        private func applyPadding(to windows: inout [PlannedMeetingTurn], sampleCount: Int) {
            let padding = sampleOffset(seconds: configuration.transcriptionPaddingSeconds)
            guard padding > 0 else { return }

            var previousEnd = 0
            for index in windows.indices {
                let start = windows[index].startSample
                let end = windows[index].endSample
                let nextStart = index + 1 < windows.count ? windows[index + 1].startSample : sampleCount
                let leftGap = max(0, start - previousEnd)
                let rightGap = previousEnd > end ? 0 : max(0, nextStart - end)
                let leftPadding = index == 0 ? leftGap : leftGap - leftGap / 2
                let rightPadding = index + 1 == windows.count ? rightGap : rightGap / 2
                windows[index].audioStartSample = start - min(padding, leftPadding)
                windows[index].audioEndSample = end + min(padding, rightPadding)
                previousEnd = max(previousEnd, end)
            }
        }

        private func sampleOffset(seconds: Double, fallback: Int = 0) -> Int {
            guard seconds.isFinite, seconds >= 0 else { return fallback }
            return Int(exactly: (seconds * Double(sampleRate)).rounded()) ?? fallback
        }
    }

    nonisolated struct MeetingSessionProcessor: Sendable {
        var sampleRate: Int
        var turnPostProcessingConfiguration = MeetingTurnPostProcessingConfiguration()
        var prepareTranscription: @Sendable () async throws -> Void = {}
        var finishTranscription: @Sendable () async -> Void = {}
        var diarize: @Sendable ([Float]) async throws -> [DiarizedRegion]
        var transcribe: @Sendable ([Float]) async throws -> String
        var identify: @Sendable ([Float]) async throws -> SpeakerMatch

        func process(
            samples: [Float], separateSpeakers: Bool = true,
            progress: @Sendable (MacMeetingRecordingPhase) async -> Void = { _ in }
        ) async throws -> [MeetingTranscriptTurn] {
            try await process(
                diarizationSamples: samples, transcriptionSamples: samples,
                separateSpeakers: separateSpeakers, progress: progress
            )
        }

        func process(
            diarizationSamples: [Float], transcriptionSamples: [Float], separateSpeakers: Bool = true,
            progress: @Sendable (MacMeetingRecordingPhase) async -> Void = { _ in }
        ) async throws -> [MeetingTranscriptTurn] {
            guard !diarizationSamples.isEmpty else { return [] }

            try await prepareTranscription()
            do {
                let turns = try await processPrepared(
                    diarizationSamples: diarizationSamples, transcriptionSamples: transcriptionSamples,
                    separateSpeakers: separateSpeakers, progress: progress
                )
                await finishTranscription()
                return turns
            } catch {
                await finishTranscription()
                throw error
            }
        }

        private func processPrepared(
            diarizationSamples: [Float], transcriptionSamples: [Float], separateSpeakers: Bool,
            progress: @Sendable (MacMeetingRecordingPhase) async -> Void
        ) async throws -> [MeetingTranscriptTurn] {
            try Task.checkCancellation()
            if separateSpeakers { await progress(.separatingSpeakers) }
            let regions = separateSpeakers ? try await diarize(diarizationSamples) : []
            await progress(.transcribing)
            let planner = MeetingTurnPostProcessor(
                sampleRate: sampleRate,
                configuration: turnPostProcessingConfiguration
            )
            let fallbackRegion = DiarizedRegion(
                speakerTrack: nil,
                startSample: 0,
                endSample: diarizationSamples.count,
                activityConfidence: 1,
                isOverlap: false
            )
            let plannedTurns = planner.plan(
                regions: regions.isEmpty ? [fallbackRegion] : regions,
                sampleCount: diarizationSamples.count,
                samples: diarizationSamples
            )

            var identitiesByTrack: [Int: CapturedSpeakerIdentity] = [:]
            var turns: [MeetingTranscriptTurn] = []
            for region in plannedTurns {
                try Task.checkCancellation()
                let identity: CapturedSpeakerIdentity
                if region.isOverlap {
                    identity = .unresolved
                } else if let track = region.speakerTrack {
                    if let cached = identitiesByTrack[track] {
                        identity = cached
                    } else {
                        let speakerAudio = Self.slice(
                            diarizationSamples, start: region.startSample, end: region.endSample
                        )
                        let match = try await identifyRecoveringNonCancellation(speakerAudio)
                        identity = match.identity == .unresolved ? .other : match.identity
                        identitiesByTrack[track] = identity
                    }
                } else {
                    identity = .unresolved
                }

                let transcriptionAudio = Self.slice(
                    transcriptionSamples, start: region.audioStartSample, end: region.audioEndSample
                )
                let text = try await transcribeRecoveringNonCancellation(transcriptionAudio)
                if regions.isEmpty && text.isEmpty { continue }

                turns.append(
                    MeetingTranscriptTurn(
                        startSeconds: Double(region.startSample) / Double(sampleRate),
                        endSeconds: Double(region.endSample) / Double(sampleRate),
                        speakerLabel: regions.isEmpty
                            ? "Speaker 1"
                            : MeetingTranscriptDocument.speakerLabel(
                                identity: identity,
                                track: region.speakerTrack
                            ),
                        text: text,
                        isOverlap: region.isOverlap
                    )
                )
            }
            return turns
        }

        private func transcribeRecoveringNonCancellation(_ samples: [Float]) async throws -> String {
            do {
                return try await transcribe(samples)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return ""
            }
        }

        private func identifyRecoveringNonCancellation(_ samples: [Float]) async throws -> SpeakerMatch {
            do {
                let match = try await identify(samples)
                return match.identity == .unresolved
                    ? SpeakerMatch(identity: .other, similarity: match.similarity)
                    : match
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return SpeakerMatch(identity: .other, similarity: nil)
            }
        }

        nonisolated static func slice(_ samples: [Float], start: Int, end: Int) -> [Float] {
            let lower = max(0, min(start, samples.count))
            let upper = max(lower, min(end, samples.count))
            return Array(samples[lower..<upper])
        }
    }
#endif
