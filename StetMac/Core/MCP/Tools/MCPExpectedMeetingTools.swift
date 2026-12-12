import Foundation
import MCP

struct MCPExpectedMeetingTools: Sendable {
    nonisolated static let listExpectedMeetingsToolName = "stet_list_expected_meetings"
    nonisolated static let getExpectedMeetingToolName = "stet_get_expected_meeting"
    nonisolated static let names: Set<String> = [
        listExpectedMeetingsToolName, getExpectedMeetingToolName,
    ]

    let service: (any ExpectedMeetingServing)?

    nonisolated static var tools: [Tool] { [listTool, getTool] }

    func call(_ parameters: CallTool.Parameters) async -> CallTool.Result {
        guard let service else {
            return MCPToolSupport.error("Expected meeting access is unavailable.")
        }
        do {
            switch parameters.name {
            case Self.listExpectedMeetingsToolName:
                return try await list(parameters.arguments, service: service)
            case Self.getExpectedMeetingToolName:
                return try await get(parameters.arguments, service: service)
            default:
                return MCPToolSupport.error("Unknown tool: \(parameters.name)")
            }
        } catch {
            return MCPToolSupport.error(error.localizedDescription)
        }
    }

    private func list(
        _ rawArguments: [String: Value]?,
        service: any ExpectedMeetingServing
    ) async throws -> CallTool.Result {
        let arguments = rawArguments ?? [:]
        let from = try requiredDate("from", in: arguments)
        let to = try requiredDate("to", in: arguments)
        let meetings = try await service.meetings(from: from, to: to)
        let output = ["meetings": meetings]
        return try MCPToolSupport.result(text: "Found \(meetings.count) expected meetings.", output: output)
    }

    private func get(
        _ rawArguments: [String: Value]?,
        service: any ExpectedMeetingServing
    ) async throws -> CallTool.Result {
        let arguments = rawArguments ?? [:]
        let rawID = try MCPToolSupport.requiredString("id", in: arguments)
        guard let id = UUID(uuidString: rawID), let meeting = await service.meeting(id: id) else {
            throw MCPToolInputError.invalid("No expected meeting found with id \(rawID).")
        }
        return try MCPToolSupport.result(text: meeting.title ?? "Untitled meeting", output: meeting)
    }

    private nonisolated func requiredDate(_ key: String, in values: [String: Value]) throws -> Date {
        guard let date = try MCPToolSupport.date(key, in: values) else {
            throw MCPToolInputError.invalid("\(key) is required.")
        }
        return date
    }

    private nonisolated static var expectedMeetingOutputSchema: Value {
        .object([
            "type": .string("object"),
            "properties": .object([
                "id": .object(["type": .string("string")]),
                "source": .object(["type": .string("string")]),
                "external_id": .object(["type": .string("string")]),
                "scheduled_start_at": .object(["type": .string("string")]),
                "scheduled_end_at": .object(["type": .string("string")]),
                "title": .object(["type": .string("string")]),
                "attendees": .object(["type": .string("array")]),
                "meeting_url": .object(["type": .string("string")]),
                "notes": .object(["type": .string("string")]),
                "source_modified_at": .object(["type": .string("string")]),
                "status": .object(["type": .string("string")]),
                "recorded_meeting_id": .object(["type": .string("string")]),
            ]),
            "required": .array([
                .string("id"), .string("source"), .string("external_id"), .string("scheduled_start_at"),
                .string("scheduled_end_at"), .string("attendees"), .string("status"),
            ]),
            "additionalProperties": .bool(false),
        ])
    }

    private nonisolated static var listTool: Tool {
        Tool(
            name: listExpectedMeetingsToolName,
            title: "List expected Stet meetings",
            description: "Lists expected meetings in a bounded date range for meeting preparation.",
            inputSchema: dateRangeInputSchema,
            annotations: .init(
                title: "List expected Stet meetings", readOnlyHint: true, destructiveHint: false,
                idempotentHint: true, openWorldHint: false
            ),
            outputSchema: .object([
                "type": .string("object"),
                "properties": .object([
                    "meetings": .object(["type": .string("array"), "items": expectedMeetingOutputSchema])
                ]),
                "required": .array([.string("meetings")]),
                "additionalProperties": .bool(false),
            ])
        )
    }

    private nonisolated static var getTool: Tool {
        Tool(
            name: getExpectedMeetingToolName,
            title: "Get an expected Stet meeting",
            description: "Returns one expected meeting by its Stet UUID.",
            inputSchema: .object([
                "type": .string("object"),
                "properties": .object(["id": .object(["type": .string("string")])]),
                "required": .array([.string("id")]),
                "additionalProperties": .bool(false),
            ]),
            annotations: .init(
                title: "Get an expected Stet meeting", readOnlyHint: true, destructiveHint: false,
                idempotentHint: true, openWorldHint: false
            ),
            outputSchema: expectedMeetingOutputSchema
        )
    }

    private nonisolated static var dateRangeInputSchema: Value {
        .object([
            "type": .string("object"),
            "properties": .object([
                "from": .object(["type": .string("string"), "format": .string("date-time")]),
                "to": .object(["type": .string("string"), "format": .string("date-time")]),
            ]),
            "required": .array([.string("from"), .string("to")]),
            "additionalProperties": .bool(false),
        ])
    }
}
