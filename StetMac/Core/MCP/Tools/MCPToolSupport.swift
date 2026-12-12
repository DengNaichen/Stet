import Foundation
import MCP
import Synchronization

nonisolated enum MCPToolSupport {
    nonisolated static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(
            content: [.text(text: message, annotations: nil, _meta: nil)],
            isError: true
        )
    }

    static func result<Output: Encodable>(
        text: String,
        output: Output
    ) throws -> CallTool.Result {
        try CallTool.Result(
            content: [.text(text: text, annotations: nil, _meta: nil)],
            structuredContent: Optional.some(MCPDateCoding.structured(output)),
            isError: false
        )
    }

    nonisolated static func requiredString(_ key: String, in values: [String: Value]) throws -> String {
        guard let value = values[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty
        else {
            throw MCPToolInputError.invalid("\(key) is required.")
        }
        return value
    }

    nonisolated static func bool(_ key: String, in values: [String: Value], default defaultValue: Bool) throws -> Bool {
        guard let value = values[key] else { return defaultValue }
        guard let parsed = value.boolValue else {
            throw MCPToolInputError.invalid("\(key) must be a boolean.")
        }
        return parsed
    }

    nonisolated static func date(
        _ key: String,
        in values: [String: Value],
        required: Bool = true,
        timeZone: TimeZone = .current
    ) throws -> Date? {
        guard let raw = values[key]?.stringValue else {
            if required { throw MCPToolInputError.invalid("\(key) is required.") }
            return nil
        }
        return try MCPDateCoding.parse(raw, key: key, timeZone: timeZone)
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
