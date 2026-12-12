import CryptoKit
import Foundation
import Testing

@testable import Stet

@MainActor
@Suite("Stet MCP Protocol Server")
struct StetMCPProtocolServerTests {
    @Test(arguments: [true, false])
    func cancellationReachesRunningToolQuery(byClient: Bool) async throws {
        let calendar = MCPCalendarStub()
        let gate = CalendarQueryGate()
        calendar.queryGate = gate
        let server = try await start(write: calendar)

        let body = try requestData("tools/call", params: ["name": "calendar_calendars_list", "arguments": [:]])
        let request = Task {
            await server.handleRawRequest(method: "POST", headers: protocolHeaders, body: body)
        }
        #expect(await TestSupport.eventuallyAsync { await gate.started })

        if byClient {
            let cancellation = await server.handleRawRequest(
                method: "POST", headers: protocolHeaders,
                body: try jsonData([
                    "jsonrpc": "2.0", "method": "notifications/cancelled",
                    "params": ["requestId": 2, "reason": "Client no longer needs this query"],
                ])
            )
            #expect(cancellation.statusCode == 202)
            // Check before stop() so server cleanup cannot hide lost client cancellation.
            #expect(await TestSupport.eventuallyAsync { await gate.cancelled })
        }
        await server.stop()
        #expect(await gate.cancelled)
        _ = await request.value
    }

    @Test func listsMeetingTools() async throws {
        let server = try await start()
        defer { Task { await server.stop() } }

        let tools = try await listedTools(server)
        #expect(
            tools.map { $0["name"] as? String } == [
                "stet_list_meetings", "stet_list_unorganized_meetings", "stet_get_meeting_transcript",
                "stet_list_expected_meetings", "stet_get_expected_meeting",
            ])
        #expect(tools.allSatisfy { $0["inputSchema"] != nil && $0["outputSchema"] != nil })
    }

    @Test(arguments: ["stet_list_meetings", "stet_list_unorganized_meetings"])
    func listsRecordings(_ name: String) async throws {
        let server = try await start()
        defer { Task { await server.stop() } }
        let result = try await callTool(
            server, name: name, arguments: name == "stet_list_meetings" ? ["limit": 5] : [:])
        #expect(result["isError"] as? Bool == false)
        let meetings = try #require(try structured(result)["meetings"] as? [JSON])
        #expect(meetings.first?["id"] as? String == "2026-09-12 16-20-01")
        #expect(meetings.first?["status"] as? String == "ready")
        #expect(meetings.first?["started_at"] as? String == "2026-09-12T08:20:01Z")
        #expect(meetings.first?["transcript"] == nil)
    }

    @Test func getsTranscript() async throws {
        let server = try await start()
        defer { Task { await server.stop() } }
        let getResult = try await callTool(
            server, name: "stet_get_meeting_transcript", arguments: ["meeting_id": "2026-09-12 16-20-01"])
        #expect(getResult["isError"] as? Bool == false)
        let content = try #require(getResult["content"] as? [[String: Any]])
        #expect(content.first?["text"] as? String == "hello from the room")
        let structured = try #require(getResult["structuredContent"] as? [String: Any])
        #expect(structured["transcript"] as? String == "hello from the room")
        #expect(structured["id"] as? String == "2026-09-12 16-20-01")
    }

    @Test func listsAndGetsExpectedMeetingsThroughMCP() async throws {
        let start = Date(timeIntervalSince1970: 1_789_156_800)
        let expected = ExpectedMeeting(
            id: UUID(),
            source: "calendar:source-1:calendar-1",
            externalID: "event-1",
            scheduledStartAt: start,
            scheduledEndAt: start.addingTimeInterval(3_600),
            title: "Project sync",
            attendees: [MeetingAttendee(name: "Taylor", email: "taylor@example.com")],
            meetingURL: URL(string: "https://example.com/meeting"),
            notes: "Review status",
            sourceModifiedAt: nil,
            status: .scheduled,
            recordedMeetingID: nil
        )
        let server = StetMCPProtocolServer(
            catalog: MCPStubMeetingCatalog(),
            expectedMeetings: MCPExpectedMeetingStub(meetings: [expected])
        )
        try await server.start()
        defer { Task { await server.stop() } }
        try await initialize(server)

        let list = try await callTool(
            server, name: "stet_list_expected_meetings",
            arguments: ["from": "2026-09-12T00:00:00+08:00", "to": "2026-09-14T00:00:00+08:00"])
        let listStructured = try structured(list)
        let meetings = try #require(listStructured["meetings"] as? [[String: Any]])
        #expect(meetings.first?["title"] as? String == "Project sync")

        let result = try await callTool(
            server, name: "stet_get_expected_meeting", arguments: ["id": expected.id.uuidString])
        let meeting = try structured(result)
        #expect(meeting["external_id"] as? String == "event-1")
        #expect(meeting["scheduled_start_at"] as? String == "2026-09-11T20:00:00Z")
        #expect(meeting["meeting_url"] as? String == "https://example.com/meeting")
        #expect(meeting["source_modified_at"] == nil)
        #expect(NSDictionary(dictionary: meeting).isEqual(to: try #require(meetings.first)))
    }

    @Test(arguments: [
        ("stet_transcribe_audio", "Unknown tool: stet_transcribe_audio"),
        ("stet_list_meetings", "limit must be an integer of at least 1."),
        ("stet_get_meeting_transcript", "No unorganized meeting transcript is available."),
        ("calendar_events_fetch", "Calendar access is unavailable."),
        ("stet_get_expected_meeting", "Expected meeting access is unavailable."),
    ])
    func toolErrors(name: String, message: String) async throws {
        let server = try await start(catalog: MCPStubMeetingCatalog(error: .noReadyMeeting))
        defer { Task { await server.stop() } }
        let result = try await callTool(
            server, name: name, arguments: name == "stet_list_meetings" ? ["limit": 0] : [:])
        #expect(result["isError"] as? Bool == true)
        #expect(errorText(result) == message)
    }

    @Test func initializeIsIdempotentForClientReconnects() async throws {
        let server = StetMCPProtocolServer(catalog: MCPStubMeetingCatalog())
        try await server.start()
        defer { Task { await server.stop() } }

        try await initialize(server, id: 1)
        try await initialize(server, id: 2)

        let tools = try await listedTools(server, id: 3)
        #expect(tools.count == 5)
    }

    @Test func initializeAcceptsStreamableHTTPAcceptHeader() async throws {
        let server = StetMCPProtocolServer(catalog: MCPStubMeetingCatalog())
        try await server.start()
        defer { Task { await server.stop() } }

        try await initialize(
            server,
            headers: [
                "Content-Type": "application/json",
                "Accept": "application/json, text/event-stream",
            ]
        )
    }

    @Test func calendarToolsRespectReadAndWriteCapabilities() async throws {
        let calendar = MCPCalendarStub()
        let readServer = try await start(read: calendar)
        defer { Task { await readServer.stop() } }
        let readNames = try await listedTools(readServer).compactMap { $0["name"] as? String }
        let reads = ["calendar_calendars_list", "calendar_events_fetch", "calendar_events_get", "calendar_free_busy"]
        let writes = ["calendar_events_create", "calendar_events_update", "calendar_events_delete"]
        #expect(Array(readNames.dropFirst(5)) == reads)
        #expect(Set(readNames).isDisjoint(with: writes))
        let denied = try await callTool(readServer, name: "calendar_events_delete", arguments: [:])
        #expect(denied["isError"] as? Bool == true)
        #expect(errorText(denied) == "Calendar modifications are unavailable.")
        let writeServer = try await start(write: calendar)
        defer { Task { await writeServer.stop() } }
        let tools = try await listedTools(writeServer)
        #expect(Array(tools.compactMap { $0["name"] as? String }.dropFirst(5)) == reads + writes)
        // Hash each complete tools/list entry from 61d62f1, including descriptions, annotations and both schemas.
        let baseline = [
            "stet_list_meetings": "IgU7lPHU++TyZ6lNztfVWsU4DG1OjpY7ijGzMBsPGT8=",
            "stet_list_unorganized_meetings": "NpRsFRh2Zyg34cbt+SnzlsQJMavbJz2ph7VSiIDZ27A=",
            "stet_get_meeting_transcript": "pSnfUSuqu3QfxIEz6Du6bWUgmYMGGph22vZkqcTkuP4=",
            "stet_list_expected_meetings": "RPBZ/USNEJ0hY/VylGSbzpewz082NFnevydJFtOf2q0=",
            "stet_get_expected_meeting": "h11Isbu52ebeAChakwaQDrb9Yl1L6peGQPbACjNi2yY=",
            "calendar_calendars_list": "TIkzv3gGIOxaW3GjN81OHDMjB2xzbzBli5TA9KBfGUU=",
            "calendar_events_fetch": "8Runp4KzPFYDQ797KBGR5tEkmzeZbzWGHnbioZKCKb0=",
            "calendar_events_get": "hTIeA2DkKrKLz98bzNXRdqzhfbTpVaIKPQWRH039w2Y=",
            "calendar_free_busy": "ztFfqmMqOPEKqy+IM4Wj1xdxRCub0aKdl1yyzqpWJGI=",
            "calendar_events_create": "6vnbYhA/AZJwAUrtjzNINXgkMCvBjfV9S7iYt2FcMDQ=",
            "calendar_events_update": "PbEU/1Qc+QJ8yrMeuQR95H0kX5qIWDJmx0KozPU0pzA=",
            "calendar_events_delete": "0O6I9mY777shs/dOwg1gnUY4ldtgHnEIfF8b+SjIAnA=",
        ]
        #expect(tools.count == baseline.count)
        for tool in tools {
            let name = try #require(tool["name"] as? String)
            let data = try JSONSerialization.data(withJSONObject: tool, options: [.sortedKeys])
            #expect(Data(SHA256.hash(data: data)).base64EncodedString() == baseline[name], "\(name)")
        }
    }

    @Test func calendarFetchSupportsDateOnlyAndReturnsWireDTO() async throws {
        let calendar = MCPCalendarStub()
        let server = try await start(read: calendar)
        defer { Task { await server.stop() } }

        let result = try await callTool(
            server,
            name: "calendar_events_fetch",
            arguments: [
                "from": "2026-09-12",
                "to": "2026-09-13",
                "calendar_ids": ["calendar-1"],
                "include_all_day": true,
            ]
        )
        #expect(result["isError"] as? Bool == false)
        let query = try #require(calendar.lastQuery)
        #expect(query.calendarIDs == ["calendar-1"])
        #expect(query.endAt.timeIntervalSince(query.startAt) == 2 * 24 * 60 * 60)
        let structured = try #require(result["structuredContent"] as? [String: Any])
        let events = try #require(structured["events"] as? [[String: Any]])
        #expect(events.first?["title"] as? String == "Recurring sync")
        #expect(events.first?["occurrence_start"] as? String != nil)
        #expect(events.first?["original_start_at"] as? String != nil)
        let event = try #require(events.first)
        #expect(event["start_at"] as? String == "2026-09-11T20:00:00Z")
        #expect(event["is_detached"] as? Bool == true)
        #expect(event["list_title"] as? String == "Work")
        #expect((event["alarms"] as? [JSON])?.first?["minutes"] as? Int == 15)
        #expect((event["recurrence_rules"] as? [JSON])?.first?["by_day"] as? [String] == ["MO"])
        let id = try #require(event["id"] as? String)
        let data = try #require(Data(base64Encoded: id))
        let identity = try #require(JSONSerialization.jsonObject(with: data) as? JSON)
        #expect(Set(identity.keys) == ["eventID", "calendarID", "sourceID", "isDetached"])
        #expect(identity["isDetached"] as? Bool == true)
    }

    @Test func calendarWritesPassCreateClearAndRecurringIdentity() async throws {
        let calendar = MCPCalendarStub()
        let server = try await start(write: calendar)
        defer { Task { await server.stop() } }

        let target = try await recurringTarget(server)
        _ = try await callTool(server, name: "calendar_events_get", arguments: target)
        #expect(calendar.updatedIdentity?.occurrence?.isDetached == true)

        _ = try await callTool(
            server,
            name: "calendar_events_create",
            arguments: [
                "calendar_id": "calendar-1",
                "title": "All day",
                "start_at": "2026-09-14",
                "end_at": "2026-09-15",
                "is_all_day": true,
                "availability": "free",
                "url": "https://example.com/event",
                "time_zone": "Asia/Shanghai",
                "alarms": [
                    ["type": "relative", "minutes": 15, "email_address": "me@example.com"],
                    ["type": "absolute", "at": "2026-09-13T08:00:00Z"],
                    [
                        "type": "proximity", "location_title": "Office", "latitude": 31.2,
                        "longitude": 121.5, "proximity": "leave",
                    ],
                ],
                "recurrence": [
                    "frequency": "monthly", "interval": 2, "by_day": ["MO", "-1FR"],
                    "occurrence_count": 8,
                ],
            ]
        )
        #expect(calendar.createdRequest?.isAllDay == true)
        #expect(calendar.createdRequest?.availability == .free)
        #expect(calendar.createdRequest?.endAt.timeIntervalSince(calendar.createdRequest!.startAt) == 86_400)
        #expect(calendar.createdRequest?.timeZoneIdentifier == "Asia/Shanghai")
        #expect(calendar.createdRequest?.alarms.count == 3)
        #expect(calendar.createdRequest?.recurrenceRules.first?.interval == 2)

        var clear = target
        for key in ["location", "url", "notes", "time_zone", "alarms", "recurrence"] { clear[key] = NSNull() }
        clear["span"] = "future_events"
        _ = try await callTool(server, name: "calendar_events_update", arguments: clear)
        #expect(calendar.updatedIdentity?.occurrence?.isDetached == true)
        if case .futureEvents? = calendar.updatedSpan {} else { Issue.record("Expected future_events span") }
        #expect(calendar.updatedRequest?.location == .clear)
        #expect(calendar.updatedRequest?.url == .clear)
        #expect(calendar.updatedRequest?.notes == .clear)

        #expect(calendar.updatedRequest?.timeZoneIdentifier == .clear)
        #expect(calendar.updatedRequest?.alarms == [])
        #expect(calendar.updatedRequest?.recurrenceRules == [])

        var patch = target
        patch["notes"] = "New notes"
        _ = try await callTool(server, name: "calendar_events_update", arguments: patch)
        #expect(calendar.updatedRequest?.location == .unchanged)
        #expect(calendar.updatedRequest?.notes == .set("New notes"))
        #expect(calendar.updatedRequest?.alarms == nil)

        var deletion = target
        deletion["span"] = "this_event"
        deletion["confirm"] = true
        let result = try await callTool(server, name: "calendar_events_delete", arguments: deletion)
        let deleted = try structured(result)
        #expect(deleted["deleted"] as? Bool == true)
        #expect(deleted["calendar_id"] as? String == "calendar-1")
        #expect(deleted["span"] as? String == "this_event")
        #expect(calendar.deletedIdentity?.occurrence != nil)
        if case .thisEvent? = calendar.deletedSpan {} else { Issue.record("Expected this_event span") }
    }

    private func recurringTarget(_ server: StetMCPProtocolServer) async throws -> JSON {
        let fetched = try await callTool(
            server, name: "calendar_events_fetch", arguments: ["from": "2026-09-12", "to": "2026-09-12"])
        let events = try #require(try structured(fetched)["events"] as? [JSON])
        let event = try #require(events.first)
        return [
            "id": try #require(event["id"] as? String),
            "occurrence_start": try #require(event["occurrence_start"] as? String),
            "original_start_at": try #require(event["original_start_at"] as? String),
        ]
    }

    @Test(arguments: [
        ("unsafe", "occurrence_start and original_start_at are required for recurring mutations."),
        ("empty", "At least one event field must be updated."),
        ("notes", "notes must be a string or null."), ("url", "url must be a URL string or null."),
        ("alarms", "alarms must be an array or null."), ("recurrence", "recurrence must be an object or null."),
        ("time_zone", "time_zone must be an IANA time zone identifier or null."),
    ])
    func rejectsInvalidUpdates(field: String, message: String) async throws {
        let calendar = MCPCalendarStub()
        let server = try await start(write: calendar)
        defer { Task { await server.stop() } }
        var arguments = try await recurringTarget(server)
        let invalid: JSON = ["notes": 42, "url": false, "alarms": ["invalid": true], "recurrence": [], "time_zone": 1]
        if field == "unsafe" {
            arguments = ["id": arguments["id"] as Any, "title": "Unsafe"]
        } else {
            arguments[field] = invalid[field]
        }
        let result = try await callTool(server, name: "calendar_events_update", arguments: arguments)
        #expect(result["isError"] as? Bool == true)
        #expect(errorText(result) == message)
        #expect(calendar.updatedRequest == nil)
    }

    @Test(arguments: [
        ("daily", "daily recurrence does not accept BY selectors."),
        ("weekly", "weekly recurrence has invalid selectors."),
        ("monthly", "monthly recurrence has invalid selectors."),
    ])
    func invalidRecurrenceStopsCreation(frequency: String, message: String) async throws {
        let calendar = MCPCalendarStub()
        let server = try await start(write: calendar)
        defer { Task { await server.stop() } }
        let result = try await callTool(
            server, name: "calendar_events_create",
            arguments: [
                "title": "Sync", "start_at": "2026-09-12", "end_at": "2026-09-13",
                "recurrence": ["frequency": frequency, "by_day": ["6MO"]],
            ])
        #expect(result["isError"] as? Bool == true)
        #expect(errorText(result) == message)
        #expect(calendar.createdRequest == nil)
    }

    @Test func freeBusyClipsAndReturnsWindowDetails() async throws {
        let server = try await start(read: MCPCalendarStub())
        defer { Task { await server.stop() } }
        let result = try await callTool(
            server, name: "calendar_free_busy",
            arguments: [
                "from": "2026-09-11T20:15:00.000Z", "to": "2026-09-11T22:00:00Z", "list_names": ["work"],
            ])
        let output = try structured(result)
        let busy = try #require((output["busy"] as? [JSON])?.first)
        #expect(busy["start_at"] as? String == "2026-09-11T20:15:00Z")
        #expect(busy["event_count"] as? Int == 1)
        #expect((busy["events"] as? [JSON])?.first?["calendar_title"] as? String == "Work")
        #expect((output["free"] as? [JSON])?.first?["start_at"] as? String == "2026-09-11T21:00:00Z")
        #expect((output["conflicts"] as? [JSON])?.isEmpty == true)
    }

    private func errorText(_ result: JSON) -> String? {
        (result["content"] as? [JSON])?.first?["text"] as? String
    }

    private let protocolVersion = "2025-11-25"

    private var baseHeaders: [String: String] {
        [
            "Content-Type": "application/json",
            "Accept": "application/json",
        ]
    }

    private var protocolHeaders: [String: String] {
        baseHeaders.merging(["MCP-Protocol-Version": protocolVersion]) { _, new in new }
    }

    private func initialize(
        _ server: StetMCPProtocolServer,
        headers: [String: String]? = nil,
        id: Int = 1
    ) async throws {
        let result = try await request(
            server, "initialize", id: id, headers: headers ?? baseHeaders,
            params: [
                "protocolVersion": protocolVersion, "capabilities": [:],
                "clientInfo": ["name": "StetTests", "version": "1.0"],
            ])
        #expect(result["protocolVersion"] as? String == protocolVersion)
        let serverInfo = try #require(result["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "stet")
    }

    private typealias JSON = [String: Any]

    private func start(
        catalog: MCPStubMeetingCatalog = .init(), read: MCPCalendarStub? = nil, write: MCPCalendarStub? = nil
    ) async throws -> StetMCPProtocolServer {
        let server = StetMCPProtocolServer(catalog: catalog, calendarReadClient: read, calendarWriteClient: write)
        try await server.start()
        try await initialize(server)
        return server
    }

    private func requestData(_ method: String, id: Int = 2, params: JSON) throws -> Data {
        try jsonData(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    private func request(
        _ server: StetMCPProtocolServer, _ method: String, id: Int = 2, headers: [String: String]? = nil,
        params: JSON = [:]
    ) async throws -> JSON {
        let response = await server.handleRawRequest(
            method: "POST", headers: headers ?? protocolHeaders, body: try requestData(method, id: id, params: params))
        #expect(response.statusCode == 200)
        let json = try responseJSON(response)
        #expect(json["error"] == nil)
        return try #require(json["result"] as? JSON)
    }

    private func listedTools(_ server: StetMCPProtocolServer, id: Int = 2) async throws -> [JSON] {
        let result = try await request(server, "tools/list", id: id)
        return try #require(result["tools"] as? [JSON])
    }

    private func callTool(_ server: StetMCPProtocolServer, name: String, arguments: JSON) async throws -> JSON {
        try await request(server, "tools/call", params: ["name": name, "arguments": arguments])
    }

    private func structured(_ result: JSON) throws -> JSON {
        try #require(result["structuredContent"] as? JSON)
    }
}

private struct MCPStubMeetingCatalog: MCPMeetingServing {
    var error: MCPMeetingError?
    var summary = MCPMeetingSummary(
        id: "2026-09-12 16-20-01",
        startedAt: Date(timeIntervalSince1970: 1_789_201_201),
        endedAt: Date(timeIntervalSince1970: 1_789_202_712),
        durationSeconds: 1511,
        status: "ready",
        speakerCount: 2,
        failureMessage: nil,
        metadata: nil
    )

    func listMeetings(limit: Int) throws -> MCPMeetingListOutput {
        if let error { throw error }
        return MCPMeetingListOutput(meetings: Array([summary].prefix(limit)))
    }

    func listUnorganizedMeetings(limit: Int) throws -> MCPMeetingListOutput {
        try listMeetings(limit: limit)
    }

    func meetingTranscript(meetingID: String?) throws -> MCPMeetingSummary {
        if let error { throw error }
        var output = summary
        output.transcript = "hello from the room"
        return output
    }
}

private actor MCPExpectedMeetingStub: ExpectedMeetingServing {
    private var storedMeetings: [ExpectedMeeting]

    init(meetings: [ExpectedMeeting] = []) {
        storedMeetings = meetings
    }

    func sync(
        sourceScope: String,
        windowStart: Date,
        windowEnd: Date,
        inputs: [ExpectedMeetingInput]
    ) -> ExpectedMeetingSyncResult {
        return ExpectedMeetingSyncResult(created: inputs.count, updated: 0, cancelled: 0, meetings: [])
    }

    func meetings(from startAt: Date, to endAt: Date) -> [ExpectedMeeting] {
        storedMeetings.filter { $0.scheduledStartAt >= startAt && $0.scheduledStartAt < endAt }
    }

    func meeting(id: UUID) -> ExpectedMeeting? { storedMeetings.first { $0.id == id } }
    func skip(id: UUID) throws {}
    func markRecorded(id: UUID, meetingID: String) async throws {}
    func markCompleted(id: UUID) throws {}
    func restoreReminders() {}
}

@MainActor
private final class MCPCalendarStub: CalendarWriteClient {
    var queryGate: CalendarQueryGate?

    nonisolated func queryCalendars() async throws -> [CalendarRecord] {
        if let gate = await queryGate { return try await gate.query() }
        return try await calendars()
    }

    private(set) var lastQuery: CalendarEventQuery?
    private(set) var createdRequest: CalendarEventCreateRequest?
    private(set) var updatedIdentity: CalendarEventIdentity?
    private(set) var updatedRequest: CalendarEventUpdateRequest?
    private(set) var updatedSpan: CalendarEventMutationSpan?
    private(set) var deletedIdentity: CalendarEventIdentity?
    private(set) var deletedSpan: CalendarEventMutationSpan?

    private let sampleEvent: CalendarEvent

    init() {
        let start = Date(timeIntervalSince1970: 1_789_156_800)
        sampleEvent = CalendarEvent(
            identity: CalendarEventIdentity(
                eventID: "event-1",
                calendarID: "calendar-1",
                sourceID: "source-1",
                occurrence: CalendarOccurrenceIdentity(
                    occurrenceStart: start,
                    originalStart: start.addingTimeInterval(-7 * 24 * 60 * 60),
                    isDetached: true
                )
            ),
            title: "Recurring sync",
            startAt: start,
            endAt: start.addingTimeInterval(3600),
            isAllDay: false,
            status: .confirmed,
            availability: .busy,
            location: "Room",
            url: URL(string: "https://example.com"),
            notes: "Agenda",
            calendarTitle: "Work",
            timeZoneIdentifier: "Asia/Shanghai",
            modifiedAt: nil,
            alarms: [
                CalendarAlarm(
                    kind: .relative, relativeOffsetMinutes: -15, absoluteAt: nil, proximity: nil,
                    locationTitle: nil, latitude: nil, longitude: nil, radius: nil,
                    action: .display, emailAddress: "me@example.com", soundName: nil)
            ],
            recurrenceRules: [CalendarRecurrenceRule(frequency: .weekly, daysOfTheWeek: [.init(day: .monday)])],
            organizer: nil,
            attendees: []
        )
    }

    func authorizationStatus() -> CalendarAuthorizationStatus { .fullAccess }
    func requestFullAccess() async throws -> Bool { true }
    func defaultCalendarID() throws -> String? { "calendar-1" }
    func calendars() throws -> [CalendarRecord] {
        [
            CalendarRecord(
                id: "calendar-1",
                title: "Work",
                source: CalendarSourceRecord(id: "source-1", title: "Local", type: .local),
                colorHex: "#123456",
                isEditable: true,
                isSubscribed: false
            )
        ]
    }
    func events(matching query: CalendarEventQuery) throws -> [CalendarEvent] {
        lastQuery = query
        return [sampleEvent]
    }
    func event(_ identity: CalendarEventIdentity) throws -> CalendarEvent {
        updatedIdentity = identity
        return sampleEvent
    }
    func freeBusy(matching query: CalendarEventQuery) throws -> [CalendarBusyWindow] {
        lastQuery = query
        return [CalendarBusyWindow(startAt: sampleEvent.startAt, endAt: sampleEvent.endAt, eventIDs: [sampleEvent.id])]
    }
    func changes() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    func create(_ request: CalendarEventCreateRequest) throws -> CalendarEvent {
        createdRequest = request
        return sampleEvent
    }
    func update(
        _ identity: CalendarEventIdentity,
        with request: CalendarEventUpdateRequest,
        span: CalendarEventMutationSpan
    ) throws -> CalendarEvent {
        updatedIdentity = identity
        updatedRequest = request
        updatedSpan = span
        return sampleEvent
    }
    func delete(_ identity: CalendarEventIdentity, span: CalendarEventMutationSpan) throws {
        deletedIdentity = identity
        deletedSpan = span
    }
}

private func jsonData(_ object: [String: Any]) throws -> Data {
    try JSONSerialization.data(withJSONObject: object)
}

private func responseJSON(_ response: StetMCPHTTPResult) throws -> [String: Any] {
    let body = try #require(response.body)
    return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
}

private actor CalendarQueryGate {
    private(set) var started = false
    private(set) var cancelled = false

    func query() async throws -> [CalendarRecord] {
        started = true
        do { try await Task.sleep(for: .seconds(60)) } catch {
            cancelled = Task.isCancelled
            throw error
        }
        return []
    }
}
