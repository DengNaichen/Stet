#if os(macOS)
    import Foundation

    nonisolated enum MCPMeetingStatus: String, Codable, Sendable {
        case recording
        case processing
        case ready
        case organized
        case failed
    }

    nonisolated struct MCPMeetingSummary: Encodable, Equatable, Sendable {
        let id: String
        let startedAt: Date
        let endedAt: Date?
        let durationSeconds: Double
        let status: String
        let speakerCount: Int
        let failureMessage: String?
        let metadata: MeetingMetadata?
        var transcript: String?
    }

    nonisolated struct MCPMeetingListOutput: Encodable, Equatable, Sendable {
        let meetings: [MCPMeetingSummary]
    }

    nonisolated enum MCPMeetingError: LocalizedError, Equatable, Sendable {
        case meetingNotFound(String)
        case noReadyMeeting
        case invalidLimit

        var errorDescription: String? {
            switch self {
            case .meetingNotFound(let id):
                return "No meeting found with id \(id)."
            case .noReadyMeeting:
                return "No unorganized meeting transcript is available."
            case .invalidLimit:
                return "limit must be an integer of at least 1."
            }
        }
    }

    nonisolated protocol MCPMeetingServing: Sendable {
        func listMeetings(limit: Int) throws -> MCPMeetingListOutput
        func listUnorganizedMeetings(limit: Int) throws -> MCPMeetingListOutput
        func meetingTranscript(meetingID: String?) throws -> MCPMeetingSummary
    }

    nonisolated final class MCPLiveMeetingPhaseStore: @unchecked Sendable {
        private let lock = NSLock()
        private var phase: MacMeetingRecordingPhase = .idle

        func update(_ phase: MacMeetingRecordingPhase) {
            lock.lock()
            defer { lock.unlock() }
            self.phase = phase
        }

        func current() -> MacMeetingRecordingPhase {
            lock.lock()
            defer { lock.unlock() }
            return phase
        }
    }

    nonisolated struct MCPMeetingCatalog: MCPMeetingServing {
        static let defaultLimit = 20
        static let maxLimit = 100

        private let store: MeetingRecordingStore
        private let livePhase: @Sendable () -> MacMeetingRecordingPhase
        private let now: @Sendable () -> Date

        init(
            store: MeetingRecordingStore,
            livePhase: @escaping @Sendable () -> MacMeetingRecordingPhase = { .idle },
            now: @escaping @Sendable () -> Date = Date.init
        ) {
            self.store = store
            self.livePhase = livePhase
            self.now = now
        }

        func listMeetings(limit: Int) throws -> MCPMeetingListOutput {
            MCPMeetingListOutput(meetings: try loadMeetings().prefix(limit).map(\.summary))
        }

        func listUnorganizedMeetings(limit: Int) throws -> MCPMeetingListOutput {
            let meetings = try loadMeetings().filter { $0.summary.status == MCPMeetingStatus.ready.rawValue }
            return MCPMeetingListOutput(meetings: meetings.prefix(limit).map(\.summary))
        }

        func meetingTranscript(meetingID: String?) throws -> MCPMeetingSummary {
            let meetings = try loadMeetings()
            let trimmedID = meetingID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let meeting: ResolvedMeeting
            if let trimmedID, !trimmedID.isEmpty {
                guard let found = meetings.first(where: { $0.summary.id == trimmedID }) else {
                    throw MCPMeetingError.meetingNotFound(trimmedID)
                }
                meeting = found
            } else if let found = meetings.first(where: { $0.summary.status == MCPMeetingStatus.ready.rawValue }) {
                meeting = found
            } else {
                throw MCPMeetingError.noReadyMeeting
            }

            var output = meeting.summary
            output.transcript = try store.transcriptText(for: meeting.directory)
            return output
        }

        static func resolvedLimit(_ raw: Int?) throws -> Int {
            guard let raw else { return defaultLimit }
            guard raw >= 1 else { throw MCPMeetingError.invalidLimit }
            return min(raw, maxLimit)
        }

        private func loadMeetings() throws -> [ResolvedMeeting] {
            let overlay = livePhase()
            return try store.sessionDirectories().compactMap { url in
                resolvedMeeting(url: url, overlay: overlay)
            }
            .sorted { $0.summary.startedAt > $1.summary.startedAt }
        }

        private func resolvedMeeting(
            url: URL,
            overlay: MacMeetingRecordingPhase
        ) -> ResolvedMeeting? {
            let id = url.lastPathComponent
            guard let directory = store.sessionDirectory(id: id) else { return nil }
            let record = try? store.record(for: directory)
            let startedAt = record?.startedAt ?? directory.startedAt
            let status = Self.status(id: id, record: record, overlay: overlay)
            let durationSeconds: Double
            if let record {
                durationSeconds = record.durationSeconds
            } else {
                durationSeconds = max(0, now().timeIntervalSince(startedAt))
            }
            let summary = MCPMeetingSummary(
                id: id,
                startedAt: startedAt,
                endedAt: record?.endedAt,
                durationSeconds: durationSeconds,
                status: status.rawValue,
                speakerCount: record?.speakerCount ?? 0,
                failureMessage: record?.failureMessage,
                metadata: record?.metadata
            )
            return ResolvedMeeting(summary: summary, directory: directory)
        }

        private nonisolated static func status(
            id: String,
            record: MeetingSessionRecord?,
            overlay: MacMeetingRecordingPhase
        ) -> MCPMeetingStatus {
            switch overlay {
            case .recording(_, let folderName) where folderName == id:
                return .recording
            case .processing, .separatingSpeakers, .transcribing:
                if record == nil { return .processing }
            default:
                break
            }

            guard let record else { return .processing }
            if record.status == "failed" {
                return .failed
            }
            if record.organizedAt != nil {
                return .organized
            }
            return .ready
        }
    }

    private nonisolated struct ResolvedMeeting {
        let summary: MCPMeetingSummary
        let directory: MeetingSessionDirectory
    }
#endif
