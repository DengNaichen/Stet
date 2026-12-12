import Foundation
import MCP

nonisolated struct MCPRecordingTools: Sendable {
    let catalog: any MCPMeetingServing

    private struct ListInput: Decodable { let limit: PatchField<Double> }
    private struct TranscriptInput: Decodable { let meeting_id: PatchField<String> }

    var definitions: [MCPToolDefinition] {
        let limit = MCPSchema.object([
            "limit": .init("integer", ["description": "Maximum number of meetings to return. Defaults to 20."])
        ])
        let meetings = MCPSchema.list("meetings", of: Self.summary(transcript: false))
        return [
            .init(
                "stet_list_meetings", "List Stet meetings",
                "Lists all Stet meeting recordings as metadata. Status is recording, processing, ready, organized, or failed. Use stet_get_meeting_transcript to fetch transcript text.",
                input: limit, output: meetings, handler: { try list($0, unorganized: false) }),
            .init(
                "stet_list_unorganized_meetings", "List unorganized Stet meetings",
                "Lists meetings that have finished recording and transcription but have not been organized yet (status ready). This is the inbox for meeting notes.",
                input: limit, output: meetings, handler: { try list($0, unorganized: true) }),
            .init(
                "stet_get_meeting_transcript", "Get a Stet meeting transcript",
                "Returns a saved Stet meeting transcript. Pass meeting_id from a list tool, or omit it to get the most recent ready meeting. Does not run transcription.",
                input: .object(["meeting_id": .string]), output: Self.summary(transcript: true), handler: transcript),
        ]
    }

    private func list(_ input: ListInput, unorganized: Bool) throws -> (String, MCPMeetingListOutput) {
        let limit: Int
        if case .unchanged = input.limit {
            limit = MCPMeetingCatalog.defaultLimit
        } else {
            guard let number = input.limit.value, number >= 1 else { throw MCPMeetingError.invalidLimit }
            limit = try MCPMeetingCatalog.resolvedLimit(Int(min(number, Double(MCPMeetingCatalog.maxLimit))))
        }
        let output =
            unorganized ? try catalog.listUnorganizedMeetings(limit: limit) : try catalog.listMeetings(limit: limit)
        let text =
            output.meetings.isEmpty
            ? "No meetings." : output.meetings.map { "\($0.id)  \($0.status)" }.joined(separator: "\n")
        return (text, output)
    }

    private func transcript(_ input: TranscriptInput) throws -> (String, MCPMeetingSummary) {
        let id = input.meeting_id.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let output = try catalog.meetingTranscript(meetingID: id?.isEmpty == false ? id : nil)
        return (output.transcript ?? "Meeting \(output.id) is \(output.status).", output)
    }

    private static func summary(transcript: Bool) -> MCPSchema {
        let attendee = MCPSchema.object(["name": .string, "email": .string], required: ["name"])
        let metadata = MCPSchema.object(
            [
                "expected_meeting_id": .string, "source": .string, "external_id": .string, "title": .string,
                "scheduled_start_at": .string, "scheduled_end_at": .string, "attendees": .array(attendee),
                "meeting_url": .string,
            ], required: ["attendees"])
        var fields: [String: MCPSchema] = [
            "id": .string, "started_at": .string, "ended_at": .string, "duration_seconds": .number,
            "status": .string, "speaker_count": .integer, "failure_message": .string, "metadata": metadata,
        ]
        if transcript { fields["transcript"] = .string }
        return .object(fields, required: ["id", "started_at", "duration_seconds", "status", "speaker_count"])
    }
}
