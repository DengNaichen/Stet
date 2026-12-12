import Foundation
import MCP

nonisolated struct MCPCalendarTools: Sendable {
    let readClient: any CalendarReadClient
    let writeClient: (any CalendarWriteClient)?

    static func definitions(read: (any CalendarReadClient)?, write: (any CalendarWriteClient)?) -> [MCPToolDefinition] {
        let reader = (read ?? write).map { Self(readClient: $0, writeClient: write) }
        let writer = write == nil ? nil : reader
        let readError = "Calendar access is unavailable."
        let writeError = reader == nil ? readError : "Calendar modifications are unavailable."
        return [
            .init(
                "calendar_calendars_list", "List calendars",
                "Lists calendars with opaque IDs and editability metadata.",
                input: .object(), output: .list("calendars", of: .anyObject), unavailable: readError,
                handler: reader?.listCalendars),
            .init(
                "calendar_events_fetch", "Fetch calendar events",
                "Fetches calendar events with date range, calendar, and event filters.",
                input: querySchema(freeBusy: false), output: .list("events", of: eventSchema),
                unavailable: readError, handler: reader?.fetchEvents),
            .init(
                "calendar_events_get", "Get calendar event",
                "Gets one event by opaque ID and optional recurring occurrence.",
                input: .object(identityProperties, required: ["id"]), output: eventSchema, unavailable: readError,
                handler: reader?.getEvent),
            .init(
                "calendar_free_busy", "Get calendar free/busy", "Returns merged busy windows for a date range.",
                input: querySchema(freeBusy: true), output: freeBusyOutputSchema, unavailable: readError,
                handler: reader?.freeBusy),
            .init(
                "calendar_events_create", "Create calendar event", "Creates a calendar event.",
                input: mutationSchema(update: false), output: eventSchema, effect: .create,
                unavailable: writeError, handler: writer?.createEvent),
            .init(
                "calendar_events_update", "Update calendar event",
                "Updates one event or this and future recurring occurrences. Null clears location, URL, or notes.",
                input: mutationSchema(update: true), output: eventSchema, effect: .update,
                unavailable: writeError, handler: writer?.updateEvent),
            .init(
                "calendar_events_delete", "Delete calendar event",
                "Deletes one event or this and future recurring occurrences.",
                input: deleteSchema, output: deletion, effect: .delete, unavailable: writeError,
                handler: writer?.deleteEvent),
        ]
    }

    private struct Empty: Decodable {}
    private struct Query: Decodable {
        let from, to, query, status, availability: PatchField<String>
        let calendar_ids, list_names: PatchField<[PatchField<String>]>
        let include_all_day, include_tentative, has_alarms, is_recurring: PatchField<Bool>
    }

    private func listCalendars(_: Empty) async throws -> (String, [String: [CalendarOutput]]) {
        let calendars = try await readClient.queryCalendars().map(CalendarOutput.init)
        return ("Found \(calendars.count) calendars.", ["calendars": calendars])
    }

    private func eventQuery(_ input: Query) async throws -> CalendarEventQuery {
        let start = try input.from.date("from")
        let end = try input.to.date("to")
        let dayOnly = input.to.value?.count == 10
        let from = start ?? (dayOnly ? end : nil) ?? Date()
        let days = input.from.value?.count == 10 ? 1 : 7
        let to =
            if dayOnly, let end {
                Calendar.current.date(byAdding: .day, value: 1, to: end)!
            } else {
                end ?? Calendar.current.date(byAdding: .day, value: days, to: from)!
            }
        var ids = try input.calendar_ids.elements("calendar_ids", "strings")
        let names = try input.list_names.elements("list_names", "strings")
        let calendars = try await readClient.queryCalendars()
        ids += try names.map { try calendarID(named: $0, in: calendars) }
        return CalendarEventQuery(startAt: from, endAt: to, calendarIDs: Set(ids.isEmpty ? calendars.map(\.id) : ids))
    }

    private func fetchEvents(_ input: Query) async throws -> (String, [String: [EventOutput]]) {
        let query = try await eventQuery(input)
        let includeAllDay = try input.include_all_day.bool("include_all_day") ?? true
        let status: CalendarEventStatus? = try input.status.choice("status")
        let availability: CalendarEventAvailability? = try input.availability.choice("availability")
        let hasAlarms = try input.has_alarms.bool("has_alarms")
        let recurring = try input.is_recurring.bool("is_recurring")
        let search = input.query.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let events = try await readClient.queryEvents(matching: query).filter { event in
            (includeAllDay || !event.isAllDay)
                && (status == nil || event.status == status)
                && (availability == nil || event.availability == availability)
                && (hasAlarms == nil || event.hasAlarms == hasAlarms)
                && (recurring == nil || event.isRecurring == recurring)
                && (search.isEmpty || matches(event, search: search))
        }
        return ("Found \(events.count) calendar events.", ["events": events.map(EventOutput.init)])
    }

    private func getEvent(_ input: Identity) async throws -> (String, EventOutput) {
        let event = try await readClient.queryEvent(input.identity())
        return (event.title ?? "Untitled event", EventOutput(event))
    }

    private func freeBusy(_ input: Query) async throws -> (String, FreeBusyOutput) {
        let includeAllDay = try input.include_all_day.bool("include_all_day") ?? true
        let includeTentative = try input.include_tentative.bool("include_tentative") ?? true
        let query = try await eventQuery(input)
        guard query.endAt.timeIntervalSince(query.startAt) <= 31 * 86_400 else {
            throw MCPToolInputError.invalid("Free/busy ranges cannot exceed 31 days.")
        }
        let candidates = try await readClient.queryEvents(matching: query).filter {
            $0.blocksTime
                && (includeAllDay || !$0.isAllDay)
                && (includeTentative || ($0.status != .tentative && $0.availability != .tentative))
        }
        guard candidates.count <= 250 else {
            throw MCPToolInputError.invalid("Free/busy matched too many events; narrow the range or calendars.")
        }
        let windows = CalendarBusyWindow.merge(candidates, query: query)
        let eventByID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
        let busy = windows.map { window in
            BusyWindowOutput(
                start: window.startAt, end: window.endAt, events: window.eventIDs.compactMap { eventByID[$0] })
        }
        let free = freeWindows(query: query, busy: windows)
        let conflicts = conflictWindows(events: candidates, query: query)
        let output = FreeBusyOutput(
            from: query.startAt, to: query.endAt,
            busy: busy, free: free, conflicts: conflicts)
        return ("Found \(windows.count) busy windows.", output)
    }

    private struct Identity: Decodable {
        let id, occurrence_start, original_start_at, span: PatchField<String>
        let confirm: PatchField<Bool>

        func identity() throws -> CalendarEventIdentity {
            let encoded = try id.required("id")
            guard let data = Data(base64Encoded: encoded),
                let base = try? JSONDecoder().decode(EventIdentityWire.self, from: data)
            else { throw MCPToolInputError.invalid("id is not a valid calendar event ID.") }
            let start = try occurrence_start.date("occurrence_start")
            let original = try original_start_at.date("original_start_at")
            let occurrence: CalendarOccurrenceIdentity?
            switch (start, original) {
            case (let start?, let original?):
                occurrence = .init(occurrenceStart: start, originalStart: original, isDetached: base.isDetached)
            case (nil, nil): occurrence = nil
            default:
                throw MCPToolInputError.invalid("occurrence_start and original_start_at must be provided together.")
            }
            return CalendarEventIdentity(
                eventID: base.eventID, calendarID: base.calendarID, sourceID: base.sourceID, occurrence: occurrence)
        }

        @MainActor
        func mutation(_ client: any CalendarWriteClient) throws -> (
            CalendarEventIdentity, CalendarEvent, CalendarEventMutationSpan
        ) {
            let identity = try identity()
            let existing = try client.event(identity)
            let mutationSpan: CalendarEventMutationSpan
            switch span.value ?? "this_event" {
            case "this_event": mutationSpan = .thisEvent
            case "future_events": mutationSpan = .futureEvents
            default: throw MCPToolInputError.invalid("span must be this_event or future_events.")
            }
            if existing.isRecurring, identity.occurrence == nil {
                throw MCPToolInputError.invalid(
                    "occurrence_start and original_start_at are required for recurring mutations.")
            }
            if mutationSpan == .futureEvents, !existing.isRecurring {
                throw MCPToolInputError.invalid("future_events requires a recurring event.")
            }
            return (identity, existing, mutationSpan)
        }
    }

    private struct EventFields: Decodable {
        let calendar_id, list_name, title, start_at, end_at, availability: PatchField<String>
        let location, notes, url, time_zone: PatchField<String>
        let is_all_day: PatchField<Bool>
        let alarms: PatchField<[PatchField<Alarm>]>
        let recurrence: PatchField<Recurrence>

        func eventAvailability() throws -> CalendarEventAvailability? {
            let result: CalendarEventAvailability? = try availability.choice("availability")
            guard result != .unknown else {
                throw MCPToolInputError.invalid("availability must be busy, free, tentative, or unavailable.")
            }
            return result
        }
    }

    private struct Update: Decodable {
        let target: Identity
        let fields: EventFields
        let hasFields: Bool

        init(from decoder: Decoder) throws {
            target = try Identity(from: decoder)
            fields = try EventFields(from: decoder)
            // Unknown keys also count here. The live client checks the actual changes separately.
            let keys = try decoder.container(keyedBy: ArgumentKey.self).allKeys
            hasFields = keys.contains {
                !["id", "occurrence_start", "original_start_at", "span"].contains($0.stringValue)
            }
        }

        private struct ArgumentKey: CodingKey {
            let stringValue: String
            var intValue: Int? { nil }
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { return nil }
        }
    }

    @MainActor
    private func createEvent(_ input: EventFields) throws -> (String, EventOutput) {
        let client = try requiredWriteClient()
        let zoneID = try input.time_zone.update("time_zone", "an IANA time zone identifier") { $0 }.resolved(nil)
        let zone = try timeZone(zoneID)
        let start = try input.start_at.requiredDate("start_at", timeZone: zone)
        let end = try input.end_at.requiredDate("end_at", timeZone: zone)
        let calendarID = try writeCalendar(input) ?? defaultCalendar()
        let allDay = try input.is_all_day.bool("is_all_day") ?? false
        try validateRange(start: start, end: end, isAllDay: allDay)
        let rules = try input.recurrence.optional("recurrence", "an object")?.rules() ?? []
        let availability = try input.eventAvailability() ?? .busy
        let event = try client.create(
            .init(
                calendarID: calendarID, title: input.title.required("title"), startAt: start, endAt: end,
                isAllDay: allDay, availability: availability, location: input.location.value,
                url: input.url.update("url", "a URL string", parseURL).resolved(nil), notes: input.notes.value,
                timeZoneIdentifier: zoneID, alarms: parseAlarms(input.alarms.optional("alarms", "an array") ?? []),
                recurrenceRules: rules))
        return ("Created calendar event.", EventOutput(event))
    }

    @MainActor
    private func updateEvent(_ update: Update) throws -> (String, EventOutput) {
        let client = try requiredWriteClient()
        let (identity, existing, span) = try update.target.mutation(client)
        guard update.hasFields else { throw MCPToolInputError.invalid("At least one event field must be updated.") }
        let input = update.fields
        let calendarID = try writeCalendar(input)
        let rules = try input.recurrence.update("recurrence", "an object") { try $0.rules() }
        let availability = try input.eventAvailability()
        let zoneID = try input.time_zone.update("time_zone", "an IANA time zone identifier") { $0 }
        let zone = try timeZone(zoneID.resolved(existing.timeZoneIdentifier))
        let request = try CalendarEventUpdateRequest(
            title: input.title.value, startAt: input.start_at.date("start_at", timeZone: zone),
            endAt: input.end_at.date("end_at", timeZone: zone), calendarID: calendarID,
            isAllDay: input.is_all_day.bool("is_all_day"), availability: availability,
            location: input.location.update("location", "a string") { $0 },
            url: input.url.update("url", "a URL string", parseURL),
            notes: input.notes.update("notes", "a string") { $0 },
            timeZoneIdentifier: zoneID,
            alarms: input.alarms.update("alarms", "an array", parseAlarms).replacement,
            recurrenceRules: rules.replacement)
        try validateRange(
            start: request.startAt ?? existing.startAt, end: request.endAt ?? existing.endAt,
            isAllDay: request.isAllDay ?? existing.isAllDay)
        let event = try client.update(identity, with: request, span: span)
        return ("Updated calendar event.", EventOutput(event))
    }

    @MainActor
    private func deleteEvent(_ input: Identity) throws -> (String, DeleteOutput) {
        let client = try requiredWriteClient()
        guard try input.confirm.bool("confirm") == true else {
            throw MCPToolInputError.invalid("confirm must be true to delete an event.")
        }
        let (identity, existing, span) = try input.mutation(client)
        try client.delete(identity, span: span)
        return (
            "Deleted calendar event.",
            DeleteOutput(
                deleted: true, id: Self.calendarOpaqueID(existing),
                occurrenceStart: identity.occurrence?.occurrenceStart,
                originalStartAt: identity.occurrence?.originalStart,
                span: span == .thisEvent ? "this_event" : "future_events", title: existing.title ?? "",
                calendarID: existing.identity.calendarID, calendarTitle: existing.calendarTitle)
        )
    }

    private func requiredWriteClient() throws -> any CalendarWriteClient {
        try Task.checkCancellation()
        guard let writeClient else { throw MCPToolInputError.invalid("Calendar modifications are unavailable.") }
        return writeClient
    }

    private func timeZone(_ identifier: String?) throws -> TimeZone {
        guard let identifier else { return .current }
        guard let zone = TimeZone(identifier: identifier) else {
            throw MCPToolInputError.invalid("time_zone must be an IANA time zone identifier.")
        }
        return zone
    }

    private func parseURL(_ raw: String) throws -> URL {
        guard let url = URL(string: raw), url.scheme != nil else {
            throw MCPToolInputError.invalid("url must be a valid URL.")
        }
        return url
    }

    private func calendarID(named name: String, in calendars: [CalendarRecord]) throws -> String {
        let matches = calendars.filter { $0.title.caseInsensitiveCompare(name) == .orderedSame }
        guard let match = matches.first else { throw CalendarClientError.calendarNotFound(name) }
        guard matches.count == 1 else {
            throw CalendarClientError.ambiguousCalendarTitle(name, matches.map(\.id).sorted())
        }
        return match.id
    }

    @MainActor
    private func defaultCalendar() throws -> String {
        guard let id = try readClient.defaultCalendarID(),
            try readClient.calendars().contains(where: { $0.id == id && $0.isEditable })
        else { throw CalendarClientError.defaultCalendarUnavailable }
        return id
    }

    @MainActor
    private func writeCalendar(_ input: EventFields) throws -> String? {
        let id = input.calendar_id.value
        guard let name = input.list_name.value else { return id }
        guard id == nil else { throw MCPToolInputError.invalid("Provide calendar_id or list_name, not both.") }
        return try calendarID(named: name, in: readClient.calendars())
    }

    private func validateRange(start: Date, end: Date, isAllDay: Bool) throws {
        guard isAllDay ? Calendar.current.startOfDay(for: end) > Calendar.current.startOfDay(for: start) : end >= start
        else {
            throw MCPToolInputError.invalid(
                isAllDay
                    ? "All-day end_at is exclusive and must be a calendar day after start_at."
                    : "end_at must not be earlier than start_at.")
        }
    }

    private struct Alarm: Decodable {
        let type, email_address, at, proximity, location_title: PatchField<String>
        let minutes: PatchField<Int>
        // The MCP SDK distinguishes integer and floating-point coordinates.
        let latitude, longitude, radius: Value?
    }

    private func parseAlarms(_ alarms: [PatchField<Alarm>]) throws -> [CalendarAlarmInput] {
        guard alarms.count <= 20 else { throw MCPToolInputError.invalid("alarms cannot contain more than 20 alarms.") }
        return try alarms.enumerated().map { index, field in
            let key = "alarms[\(index)]"
            guard let alarm = field.value else { throw MCPToolInputError.invalid("\(key) must be an object.") }
            let email = alarm.email_address.value
            switch try alarm.type.required("type") {
            case "relative":
                guard let minutes = alarm.minutes.value,
                    (0...CalendarAlarmInput.maximumRelativeMinutes).contains(minutes)
                else { throw MCPToolInputError.invalid("\(key).minutes is invalid.") }
                return .relative(minutes: minutes, emailAddress: email)
            case "absolute":
                return .absolute(at: try alarm.at.requiredDate("at"), emailAddress: email)
            case "proximity":
                guard let latitude = alarm.latitude?.doubleValue, (-90...90).contains(latitude),
                    let longitude = alarm.longitude?.doubleValue, (-180...180).contains(longitude)
                else { throw MCPToolInputError.invalid("\(key) has invalid coordinates.") }
                let radius = alarm.radius?.doubleValue ?? 200
                guard radius > 0 else { throw MCPToolInputError.invalid("\(key).radius must be positive.") }
                guard let proximity = CalendarAlarmProximity(rawValue: alarm.proximity.value ?? "enter") else {
                    throw MCPToolInputError.invalid("\(key).proximity is invalid.")
                }
                return .proximity(
                    proximity: proximity, locationTitle: try alarm.location_title.required("location_title"),
                    latitude: latitude, longitude: longitude, radius: radius, emailAddress: email)
            default: throw MCPToolInputError.invalid("\(key).type is invalid.")
            }
        }
    }

    private struct Recurrence: Decodable {
        let frequency, end_at: PatchField<String>
        let interval, occurrence_count: PatchField<Int>
        let by_day: PatchField<[PatchField<String>]>
        let by_month_day, by_month, by_week_no, by_year_day, by_set_pos: PatchField<[PatchField<Int>]>

        func rules() throws -> [CalendarRecurrenceRule] {
            guard let frequency = CalendarRecurrenceFrequency(rawValue: try frequency.required("frequency")) else {
                throw MCPToolInputError.invalid("recurrence.frequency is invalid.")
            }
            let date = try end_at.date("end_at")
            let count = occurrence_count.value
            guard date == nil || count == nil else {
                throw MCPToolInputError.invalid("recurrence end_at and occurrence_count are mutually exclusive.")
            }
            let rule = try CalendarRecurrenceRule(
                frequency: frequency, interval: interval.value ?? 1,
                daysOfTheWeek: weekdays(), daysOfTheMonth: by_month_day.elements("by_month_day", "integers"),
                monthsOfTheYear: by_month.elements("by_month", "integers"),
                weeksOfTheYear: by_week_no.elements("by_week_no", "integers"),
                daysOfTheYear: by_year_day.elements("by_year_day", "integers"),
                setPositions: by_set_pos.elements("by_set_pos", "integers"),
                end: date.map(CalendarRecurrenceEnd.endDate) ?? count.map(CalendarRecurrenceEnd.occurrenceCount))
            try rule.validate()
            return [rule]
        }

        private func weekdays() throws -> [CalendarRecurrenceWeekday] {
            try by_day.elements("by_day", "strings").map { token in
                let upper = token.uppercased()
                let prefix = upper.dropLast(2)
                guard let day = weekdayCodes.first(where: { $0.value == upper.suffix(2) })?.key,
                    prefix.isEmpty || Int(prefix).map({ $0 != 0 && (-53...53).contains($0) }) == true
                else { throw MCPToolInputError.invalid("Invalid RFC 5545 weekday '\(token)'.") }
                return CalendarRecurrenceWeekday(day: day, weekNumber: Int(prefix) ?? 0)
            }
        }
    }

    private static let weekdayCodes: [CalendarWeekday: String] = [
        .sunday: "SU", .monday: "MO", .tuesday: "TU", .wednesday: "WE", .thursday: "TH", .friday: "FR", .saturday: "SA",
    ]

    private func matches(_ event: CalendarEvent, search: String) -> Bool {
        [event.title, event.location, event.notes].compactMap { $0 }.contains {
            $0.localizedCaseInsensitiveContains(search)
        }
    }

    private func freeWindows(query: CalendarEventQuery, busy: [CalendarBusyWindow]) -> [TimeWindowOutput] {
        var cursor = query.startAt
        var output: [TimeWindowOutput] = []
        for window in busy {
            if window.startAt > cursor { output.append(TimeWindowOutput(startAt: cursor, endAt: window.startAt)) }
            cursor = max(cursor, window.endAt)
        }
        if cursor < query.endAt { output.append(TimeWindowOutput(startAt: cursor, endAt: query.endAt)) }
        return output
    }

    private func conflictWindows(events: [CalendarEvent], query: CalendarEventQuery) -> [BusyWindowOutput] {
        let boundaries = Set(events.flatMap { [max($0.startAt, query.startAt), min($0.endAt, query.endAt)] }).sorted()
        guard boundaries.count > 1 else { return [] }
        var result: [BusyWindowOutput] = []
        for pair in zip(boundaries, boundaries.dropFirst()) where pair.1 > pair.0 {
            let active = events.filter { $0.startAt < pair.1 && $0.endAt > pair.0 }
            if active.count >= 2 { result.append(BusyWindowOutput(start: pair.0, end: pair.1, events: active)) }
        }
        return result
    }

    private struct EventIdentityWire: Codable, Sendable {
        static let encoder = JSONEncoder()
        let eventID: String
        let calendarID: String
        let sourceID: String
        let isDetached: Bool
    }

    private struct FreeBusyOutput: Encodable, Sendable {
        let from: Date
        let to: Date
        let busy: [BusyWindowOutput]
        let free: [TimeWindowOutput]
        let conflicts: [BusyWindowOutput]
    }
    private struct DeleteOutput: Encodable, Sendable {
        let deleted: Bool
        let id: String
        let occurrenceStart: Date?
        let originalStartAt: Date?
        let span: String
        let title: String
        let calendarID: String
        let calendarTitle: String
    }

    private struct CalendarOutput: Encodable, Sendable {
        let id: String
        let title: String
        let sourceID: String
        let sourceTitle: String
        let sourceType: String
        let colorHex: String?
        let isEditable: Bool
        let isSubscribed: Bool

        init(_ calendar: CalendarRecord) {
            id = calendar.id
            title = calendar.title
            sourceID = calendar.source.id
            sourceTitle = calendar.source.title
            sourceType = calendar.source.type.rawValue
            colorHex = calendar.colorHex
            isEditable = calendar.isEditable
            isSubscribed = calendar.isSubscribed
        }
    }

    private struct EventOutput: Encodable, Sendable {
        let id: String
        let externalID: String?
        let calendarID: String
        let calendarTitle: String
        let title: String?
        let startAt: Date
        let endAt: Date
        let isAllDay: Bool
        let status: String
        let availability: String
        let location: String?
        let url: String?
        let notes: String?
        let structuredLocation: CalendarStructuredLocation?
        let timeZone: String?
        let createdAt: Date?
        let modifiedAt: Date?
        let alarms: [AlarmOutput]
        let recurrenceRules: [RecurrenceOutput]
        let hasAlarms: Bool
        let isRecurring: Bool
        let listTitle: String
        let startDate: String?
        let endDate: String?
        let occurrenceStart: Date?
        let originalStartAt: Date?
        let isDetached: Bool?
        let organizer: CalendarParticipant?
        let attendees: [CalendarParticipant]

        init(_ event: CalendarEvent) {
            id = calendarOpaqueID(event)
            externalID = event.externalID
            calendarID = event.identity.calendarID
            calendarTitle = event.calendarTitle
            title = event.title
            isAllDay = event.isAllDay
            startAt = event.startAt
            endAt = event.endAt
            status = event.status.rawValue
            availability = event.availability.rawValue
            location = event.location
            url = event.url?.absoluteString
            notes = event.notes
            structuredLocation = event.structuredLocation
            timeZone = event.timeZoneIdentifier
            createdAt = event.createdAt
            modifiedAt = event.modifiedAt
            alarms = event.alarms.map(AlarmOutput.init)
            recurrenceRules = event.recurrenceRules.map(RecurrenceOutput.init)
            hasAlarms = event.hasAlarms
            isRecurring = event.isRecurring
            listTitle = event.calendarTitle
            let eventTimeZone = event.timeZoneIdentifier.flatMap(TimeZone.init(identifier:)) ?? .current
            startDate = event.isAllDay ? MCPDateCoding.dateOnly(event.startAt, timeZone: eventTimeZone) : nil
            endDate = event.isAllDay ? MCPDateCoding.dateOnly(event.endAt, timeZone: eventTimeZone) : nil
            occurrenceStart = event.identity.occurrence?.occurrenceStart
            originalStartAt = event.identity.occurrence?.originalStart
            isDetached = event.identity.occurrence?.isDetached
            organizer = event.organizer
            attendees = event.attendees
        }
    }

    private struct AlarmOutput: Encodable, Sendable {
        let type: String
        let minutes: Int?
        let at: Date?
        let proximity: String?
        let locationTitle: String?
        let latitude: Double?
        let longitude: Double?
        let radius: Double?
        let action: String
        let emailAddress: String?
        let soundName: String?

        init(_ alarm: CalendarAlarm) {
            type = alarm.kind.rawValue
            minutes = alarm.relativeOffsetMinutes.map { Int((-1 * $0).rounded()) }
            at = alarm.absoluteAt
            proximity = alarm.proximity?.rawValue
            locationTitle = alarm.locationTitle
            latitude = alarm.latitude
            longitude = alarm.longitude
            radius = alarm.radius
            action = alarm.action.rawValue
            emailAddress = alarm.emailAddress
            soundName = alarm.soundName
        }
    }

    private struct RecurrenceOutput: Encodable, Sendable {
        let frequency: String
        let interval: Int
        let byDay: [String]
        let byMonthDay: [Int]
        let byMonth: [Int]
        let byWeekNo: [Int]
        let byYearDay: [Int]
        let bySetPos: [Int]
        let firstDayOfWeek: String?
        let endAt: Date?
        let occurrenceCount: Int?

        init(_ rule: CalendarRecurrenceRule) {
            frequency = rule.frequency.rawValue
            interval = rule.interval
            byDay = rule.daysOfTheWeek.map { ($0.weekNumber == 0 ? "" : String($0.weekNumber)) + weekdayCodes[$0.day]! }
            byMonthDay = rule.daysOfTheMonth
            byMonth = rule.monthsOfTheYear
            byWeekNo = rule.weeksOfTheYear
            byYearDay = rule.daysOfTheYear
            bySetPos = rule.setPositions
            firstDayOfWeek = rule.firstDayOfTheWeek?.rawValue
            if case .endDate(let date)? = rule.end { endAt = date } else { endAt = nil }
            if case .occurrenceCount(let count)? = rule.end { occurrenceCount = count } else { occurrenceCount = nil }
        }
    }

    private struct BusyWindowOutput: Encodable, Sendable {
        let startAt: Date
        let endAt: Date
        let eventCount: Int
        let events: [BusyEventOutput]

        init(start: Date, end: Date, events: [CalendarEvent]) {
            startAt = start
            endAt = end
            self.events = events.map(BusyEventOutput.init)
            eventCount = self.events.count
        }
    }

    private struct TimeWindowOutput: Encodable, Sendable {
        let startAt: Date
        let endAt: Date
    }

    private struct BusyEventOutput: Encodable, Sendable {
        let id: String
        let occurrenceStart: Date?
        let originalStartAt: Date?
        let title: String
        let startAt: Date
        let endAt: Date
        let isAllDay: Bool
        let availability: String
        let calendarID: String
        let calendarTitle: String
        init(_ event: CalendarEvent) {
            id = calendarOpaqueID(event)
            occurrenceStart = event.identity.occurrence?.occurrenceStart
            originalStartAt = event.identity.occurrence?.originalStart
            title = event.title ?? ""
            startAt = event.startAt
            endAt = event.endAt
            isAllDay = event.isAllDay
            availability = event.availability.rawValue
            calendarID = event.identity.calendarID
            calendarTitle = event.calendarTitle
        }
    }

    private static func calendarOpaqueID(_ event: CalendarEvent) -> String {
        let wire = EventIdentityWire(
            eventID: event.identity.eventID, calendarID: event.identity.calendarID,
            sourceID: event.identity.sourceID, isDetached: event.identity.occurrence?.isDetached ?? false)
        return (try? EventIdentityWire.encoder.encode(wire).base64EncodedString()) ?? event.identity.stableID
    }
}

private nonisolated extension PatchField {
    func update<U>(_ key: String, _ expected: String, _ transform: (T) throws -> U) throws -> CalendarFieldUpdate<U> {
        switch self {
        case .unchanged: return .unchanged
        case .clear: return .clear
        case .set(let value): return .set(try transform(value))
        case .invalid: throw MCPToolInputError.invalid("\(key) must be \(expected) or null.")
        }
    }

    func bool(_ key: String) throws -> Bool? where T == Bool {
        try optional(key, "a boolean")
    }

    func choice<U: RawRepresentable>(_ key: String) throws -> U? where T == String, U.RawValue == String {
        guard let raw = try optional(key, "a string") else { return nil }
        guard let parsed = U(rawValue: raw) else { throw MCPToolInputError.invalid("Invalid \(key) value.") }
        return parsed
    }

    func elements<U>(_ key: String, _ type: String) throws -> [U] where T == [PatchField<U>] {
        try (optional(key, "an array") ?? []).map {
            guard let value = $0.value else { throw MCPToolInputError.invalid("\(key) must contain \(type).") }
            return value
        }
    }
}

private nonisolated extension CalendarFieldUpdate {
    func resolved(_ current: Value?) -> Value? {
        switch self {
        case .unchanged: current
        case .clear: nil
        case .set(let value): value
        }
    }

}

private nonisolated extension CalendarFieldUpdate where Value: RangeReplaceableCollection {
    var replacement: Value? {
        if case .clear = self { return Value() }
        return resolved(nil)
    }
}

private nonisolated extension MCPCalendarTools {
    static let identityProperties: [String: MCPSchema] = [
        "id": .string, "occurrence_start": .date, "original_start_at": .date,
    ]
    static let spanSchema = MCPSchema.strings(["this_event", "future_events"])

    static func querySchema(freeBusy: Bool) -> MCPSchema {
        let ids = MCPSchema.array(.string, ["minItems": 1, "uniqueItems": true])
        var fields: [String: MCPSchema] = [
            "from": .date, "to": .date, "calendar_ids": ids, "list_names": ids, "include_all_day": .boolean,
        ]
        if freeBusy {
            fields["include_tentative"] = .boolean
            return .object(fields, required: ["from", "to"])
        }
        fields["status"] = .strings(["none", "tentative", "confirmed", "canceled"])
        fields["availability"] = .strings(["busy", "free", "tentative", "unavailable"])
        fields["has_alarms"] = .boolean
        fields["is_recurring"] = .boolean
        fields["query"] = .string
        return .object(fields)
    }

    static let participant = MCPSchema.object(
        [
            "name": .string, "email": .string, "url": .string, "status": .string, "role": .string,
            "type": .string, "is_current_user": .boolean,
        ], required: ["status", "role", "type", "is_current_user"])

    static let eventSchema = MCPSchema.object(
        [
            "id": .string, "calendar_id": .string, "external_id": .string, "calendar_title": .string,
            "title": .string, "start_at": .date, "end_at": .date, "is_all_day": .boolean,
            "start_date": .date, "end_date": .date, "status": .string, "availability": .string,
            "location": .string, "url": .string, "notes": .string, "structured_location": .anyObject,
            "time_zone": .string, "created_at": .date, "modified_at": .date, "occurrence_start": .date,
            "original_start_at": .date, "is_detached": .boolean, "alarms": .array(.anyObject),
            "recurrence_rules": .array(.anyObject), "has_alarms": .boolean, "is_recurring": .boolean,
            "list_title": .string, "organizer": participant, "attendees": .array(participant),
        ],
        required: [
            "id", "calendar_id", "start_at", "end_at", "is_all_day", "status", "availability", "attendees",
            "alarms", "recurrence_rules", "has_alarms", "is_recurring", "list_title",
        ])

    static var freeBusyOutputSchema: MCPSchema {
        let window = MCPSchema.object(
            [
                "start_at": .date, "end_at": .date, "event_count": .integer, "events": .array(.anyObject),
            ], required: ["start_at", "end_at", "event_count", "events"])
        let free = MCPSchema.object(["start_at": .date, "end_at": .date], required: ["start_at", "end_at"])
        return .object(
            [
                "from": .date, "to": .date, "busy": .array(window), "free": .array(free), "conflicts": .array(window),
            ], required: ["from", "to", "busy", "free", "conflicts"])
    }

    static func mutationSchema(update: Bool) -> MCPSchema {
        let text: MCPSchema = update ? .nullableString : .string
        var fields: [String: MCPSchema] = [
            "calendar_id": .string, "list_name": .string, "title": .string, "start_at": .date, "end_at": .date,
            "is_all_day": .boolean, "availability": .string, "location": text, "notes": text, "time_zone": text,
            "url": update ? .nullableString : .init("string", ["format": "uri"]),
            "alarms": update ? .nullable(alarmsSchema) : alarmsSchema,
            "recurrence": update ? .nullable(recurrenceSchema) : recurrenceSchema,
        ]
        if update {
            fields.merge(identityProperties) { _, new in new }
            fields["span"] = spanSchema
        }
        return .object(fields, required: update ? ["id"] : ["title", "start_at", "end_at"])
    }

    static var deleteSchema: MCPSchema {
        var fields = identityProperties
        fields["span"] = spanSchema
        fields["confirm"] = .init("boolean", ["const": true])
        return .object(fields, required: ["id", "confirm"])
    }

    static let deletion = MCPSchema.object(
        [
            "deleted": .boolean, "id": .string, "occurrence_start": .date, "original_start_at": .date,
            "span": .string, "title": .string, "calendar_id": .string, "calendar_title": .string,
        ], required: ["deleted", "id", "span", "title", "calendar_id", "calendar_title"])

    static var alarmsSchema: MCPSchema {
        let email = MCPSchema("string", ["format": "email"])
        let alarms: [MCPSchema] = [
            .object(
                [
                    "type": .init(nil, ["const": "relative"]),
                    "minutes": .init(
                        "integer", ["minimum": 0, "maximum": .int(CalendarAlarmInput.maximumRelativeMinutes)]),
                    "email_address": email,
                ], required: ["type", "minutes"]),
            .object(
                [
                    "type": .init(nil, ["const": "absolute"]), "at": .date, "email_address": email,
                ], required: ["type", "at"]),
            .object(
                [
                    "type": .init(nil, ["const": "proximity"]), "proximity": .init(nil, ["enum": ["enter", "leave"]]),
                    "location_title": .string, "latitude": .init("number", ["minimum": -90, "maximum": 90]),
                    "longitude": .init("number", ["minimum": -180, "maximum": 180]),
                    "radius": .init("number", ["exclusiveMinimum": 0]), "email_address": email,
                ], required: ["type", "location_title", "latitude", "longitude"]),
        ]
        return .array(.init(nil, ["oneOf": .array(alarms.map(\.value))]), ["maxItems": 20])
    }

    static var recurrenceSchema: MCPSchema {
        func integers(_ min: Int, _ max: Int) -> MCPSchema {
            .array(
                .init("integer", ["minimum": .int(min), "maximum": .int(max)]),
                ["uniqueItems": true, "maxItems": 366])
        }
        return .object(
            [
                "frequency": .init(nil, ["enum": ["daily", "weekly", "monthly", "yearly"]]),
                "interval": .init("integer", ["minimum": 1, "maximum": .int(CalendarRecurrenceRule.maximumInterval)]),
                "by_day": .array(.string, ["uniqueItems": true]),
                "by_month_day": integers(-31, 31), "by_month": integers(1, 12), "by_week_no": integers(-53, 53),
                "by_year_day": integers(-366, 366), "by_set_pos": integers(-366, 366), "end_at": .date,
                "occurrence_count": .init("integer", ["minimum": 1]),
            ], required: ["frequency"])
    }
}
