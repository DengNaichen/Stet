import Foundation
import MCP

nonisolated struct MCPExpectedMeetingTools: Sendable {
    let service: (any ExpectedMeetingServing)?

    private struct RangeInput: Decodable { let from, to: PatchField<String> }
    private struct IDInput: Decodable { let id: PatchField<String> }

    var definitions: [MCPToolDefinition] {
        let date = MCPSchema("string", ["format": "date-time"])
        let meeting = MCPSchema.object(
            [
                "id": .string, "source": .string, "external_id": .string, "scheduled_start_at": .string,
                "scheduled_end_at": .string, "title": .string, "attendees": .init("array"), "meeting_url": .string,
                "notes": .string, "source_modified_at": .string, "status": .string, "recorded_meeting_id": .string,
            ],
            required: ["id", "source", "external_id", "scheduled_start_at", "scheduled_end_at", "attendees", "status"])
        return [
            .init(
                "stet_list_expected_meetings", "List expected Stet meetings",
                "Lists expected meetings in a bounded date range for meeting preparation.",
                input: .object(["from": date, "to": date], required: ["from", "to"]),
                output: .list("meetings", of: meeting), handler: list),
            .init(
                "stet_get_expected_meeting", "Get an expected Stet meeting",
                "Returns one expected meeting by its Stet UUID.",
                input: .object(["id": .string], required: ["id"]), output: meeting, handler: get),
        ]
    }

    private func list(_ input: RangeInput) async throws -> (String, [String: [ExpectedMeeting]]) {
        let meetings = try await requiredService().meetings(
            from: input.from.requiredDate("from"), to: input.to.requiredDate("to"))
        return ("Found \(meetings.count) expected meetings.", ["meetings": meetings])
    }

    private func get(_ input: IDInput) async throws -> (String, ExpectedMeeting) {
        let service = try requiredService()
        let rawID = try input.id.required("id")
        guard let id = UUID(uuidString: rawID), let meeting = await service.meeting(id: id) else {
            throw MCPToolInputError.invalid("No expected meeting found with id \(rawID).")
        }
        return (meeting.title ?? "Untitled meeting", meeting)
    }

    private func requiredService() throws -> any ExpectedMeetingServing {
        guard let service else { throw MCPToolInputError.invalid("Expected meeting access is unavailable.") }
        return service
    }
}
