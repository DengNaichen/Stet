import Foundation
import MCP
import Synchronization

nonisolated struct MCPToolDefinition: Sendable {
    enum Effect { case read, create, update, delete }

    let tool: Tool
    let listed: Bool
    private let invoke: @Sendable ([String: Value]) async throws -> CallTool.Result

    init<Input: Decodable & Sendable, Output: Encodable & Sendable>(
        _ name: String, _ title: String, _ description: String,
        input: MCPSchema, output: MCPSchema, effect: Effect = .read,
        unavailable: String = "Tool unavailable.",
        handler: (@Sendable (Input) async throws -> (String, Output))?
    ) {
        tool = Tool(
            name: name, title: title, description: description, inputSchema: input.value,
            annotations: .init(
                title: title, readOnlyHint: effect == .read, destructiveHint: effect == .update || effect == .delete,
                idempotentHint: effect == .read || effect == .update, openWorldHint: effect != .read),
            outputSchema: output.value)
        listed = handler != nil
        invoke = { arguments in
            guard let handler else { return Self.error(unavailable) }
            let input = try MCPDateCoding.decode(Input.self, from: arguments)
            let (text, output) = try await handler(input)
            let content = try MCPDateCoding.structured(output)
            return CallTool.Result(
                content: [.text(text: text, annotations: nil, _meta: nil)],
                structuredContent: .some(content), isError: false)
        }
    }

    @concurrent
    func call(_ arguments: [String: Value]? = nil) async -> CallTool.Result {
        do {
            try Task.checkCancellation()
            return try await invoke(arguments ?? [:])
        } catch {
            return Self.error(error.localizedDescription)
        }
    }

    static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(text: message, annotations: nil, _meta: nil)], isError: true)
    }
}

// Decode presence separately from validity. The tools validate in a specific order, sometimes
// after a calendar lookup, and a few legacy optional fields ignore values of the wrong type.
nonisolated enum PatchField<T: Decodable & Sendable>: Decodable, Sendable {
    case unchanged, clear, set(T), invalid

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .clear
        } else if let value = try? container.decode(T.self) {
            // The SDK represents valid data URLs as binary values, which do not satisfy string arguments.
            if let text = value as? String, Data.isDataURL(string: text), case .data = try container.decode(Value.self)
            {
                self = .invalid
            } else {
                self = .set(value)
            }
        } else {
            self = .invalid
        }
    }

    var value: T? {
        if case .set(let value) = self { return value }
        return nil
    }

    func optional(_ key: String, _ expected: String) throws -> T? {
        if case .unchanged = self { return nil }
        guard let value else { throw MCPToolInputError.invalid("\(key) must be \(expected).") }
        return value
    }
}

extension KeyedDecodingContainer {
    nonisolated func decode<T>(_ type: PatchField<T>.Type, forKey key: Key) throws -> PatchField<T> {
        guard contains(key) else { return .unchanged }
        return try PatchField(from: superDecoder(forKey: key))
    }
}

nonisolated extension PatchField where T == String {
    func required(_ key: String) throws -> String {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw MCPToolInputError.invalid("\(key) is required.")
        }
        return text
    }

    func date(_ key: String, timeZone: TimeZone = .current) throws -> Date? {
        try value.map { try MCPDateCoding.parse($0, key: key, timeZone: timeZone) }
    }

    func requiredDate(_ key: String, timeZone: TimeZone = .current) throws -> Date {
        guard let date = try date(key, timeZone: timeZone) else {
            throw MCPToolInputError.invalid("\(key) is required.")
        }
        return date
    }
}

nonisolated enum MCPToolInputError: LocalizedError, Sendable {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        }
    }
}

nonisolated enum MCPDateCoding {
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }()

    static func decode<Input: Decodable>(_ type: Input.Type, from arguments: [String: Value]) throws -> Input {
        try JSONDecoder().decode(type, from: encoder.encode(arguments))
    }

    static func structured(_ output: some Encodable) throws -> Value {
        try JSONDecoder().decode(Value.self, from: encoder.encode(output))
    }

    private struct Formatters {
        let internet = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        let day = DateFormatter()
        let local = DateFormatter()

        init() {
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            for formatter in [day, local] {
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.calendar = Calendar(identifier: .gregorian)
            }
            day.dateFormat = "yyyy-MM-dd"
            local.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        }
    }

    // A local date and its time zone must be read or changed together across concurrent requests.
    private static let formatters = Mutex(Formatters())

    static func parse(_ raw: String, key: String, timeZone: TimeZone = .current) throws -> Date {
        try formatters.withLock { formats in
            if let date = formats.fractional.date(from: raw) ?? formats.internet.date(from: raw) { return date }
            let formatter = raw.count == 10 ? formats.day : formats.local
            formatter.timeZone = timeZone
            guard let date = formatter.date(from: raw) else {
                throw MCPToolInputError.invalid("\(key) must be an ISO 8601 date or date-time.")
            }
            return date
        }
    }

    static func dateOnly(_ date: Date, timeZone: TimeZone) -> String {
        formatters.withLock { formats in
            formats.day.timeZone = timeZone
            return formats.day.string(from: date)
        }
    }
}
