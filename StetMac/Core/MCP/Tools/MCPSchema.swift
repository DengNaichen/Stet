import MCP

nonisolated struct MCPSchema: Sendable {
    let value: Value

    init(_ type: String? = nil, _ fields: [String: Value] = [:]) {
        var schema = fields
        if let type { schema["type"] = .string(type) }
        value = .object(schema)
    }

    static let string = Self("string")
    static let integer = Self("integer")
    static let boolean = Self("boolean")
    static let number = Self("number")
    static let anyObject = Self("object")
    static let date = Self("string", ["description": "ISO 8601 date-time or local YYYY-MM-DD date."])
    static let nullableString = Self(nil, ["type": ["string", "null"]])

    static func object(_ properties: [String: Self]? = nil, required: [String] = []) -> Self {
        var fields: [String: Value] = ["additionalProperties": false]
        if let properties { fields["properties"] = .object(properties.mapValues(\.value)) }
        if !required.isEmpty { fields["required"] = .array(required.map(Value.string)) }
        return Self("object", fields)
    }

    static func array(_ items: Self, _ fields: [String: Value] = [:]) -> Self {
        Self("array", fields.merging(["items": items.value]) { _, item in item })
    }

    static func list(_ key: String, of items: Self) -> Self {
        .object([key: .array(items)], required: [key])
    }

    static func nullable(_ schema: Self) -> Self {
        Self(nil, ["anyOf": .array([schema.value, .object(["type": "null"])])])
    }

    static func strings(_ choices: [String]) -> Self {
        Self("string", ["enum": .array(choices.map(Value.string))])
    }
}
