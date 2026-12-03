import Foundation

nonisolated enum QwenRealtimeServerEvent: Equatable, Sendable {
    case sessionCreated
    case sessionUpdated
    case partial(text: String, stash: String, language: String?)
    case delta(String)
    case completed(transcript: String, language: String?)
    case failed(message: String)
    case sessionFinished
    case error(code: String?, message: String)
    case ignored(type: String)
}

nonisolated enum QwenRealtimeProtocol {
    static let model = "qwen3-asr-flash-realtime"
    static let sampleRate = 16_000
    static let beijingEndpoint = URL(
        string: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime"
    )!

    static func headers(apiKey: String) -> [String: String] {
        [
            "Authorization": "Bearer \(apiKey)",
            "OpenAI-Beta": "realtime=v1",
        ]
    }

    static func makeCorpusText(from terms: [String], maxCharacters: Int = 800) -> String? {
        var collected: [String] = []
        var totalLength = 0
        for raw in terms {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let separatorLength = collected.isEmpty ? 0 : 2
            guard totalLength + separatorLength + trimmed.count <= maxCharacters else { break }
            collected.append(trimmed)
            totalLength += separatorLength + trimmed.count
        }
        guard !collected.isEmpty else { return nil }
        return collected.joined(separator: ", ")
    }

    static func sessionUpdateJSON(
        language: String? = nil,
        corpusText: String? = nil,
        eventID: String = makeEventID()
    ) throws -> String {
        var session: [String: Any] = [
            "modalities": ["text"],
            "input_audio_format": "pcm",
            "sample_rate": sampleRate,
            "turn_detection": NSNull(),
        ]

        var transcription: [String: Any] = [:]
        if let language = language?.trimmingCharacters(in: .whitespacesAndNewlines), !language.isEmpty {
            transcription["language"] = language
        }
        if let corpusText = corpusText?.trimmingCharacters(in: .whitespacesAndNewlines), !corpusText.isEmpty {
            transcription["corpus"] = ["text": corpusText]
        }
        if !transcription.isEmpty {
            session["input_audio_transcription"] = transcription
        }

        let payload: [String: Any] = [
            "event_id": eventID,
            "type": "session.update",
            "session": session,
        ]
        return try serializeJSON(payload)
    }

    static func appendAudioJSON(
        samples: [Float],
        eventID: String = makeEventID()
    ) throws -> String {
        let pcmData = pcm16Data(from: samples)
        let payload: [String: Any] = [
            "event_id": eventID,
            "type": "input_audio_buffer.append",
            "audio": pcmData.base64EncodedString(),
        ]
        return try serializeJSON(payload)
    }

    static func commitAudioJSON(eventID: String = makeEventID()) throws -> String {
        let payload: [String: Any] = [
            "event_id": eventID,
            "type": "input_audio_buffer.commit",
        ]
        return try serializeJSON(payload)
    }

    static func finishSessionJSON(eventID: String = makeEventID()) throws -> String {
        let payload: [String: Any] = [
            "event_id": eventID,
            "type": "session.finish",
        ]
        return try serializeJSON(payload)
    }

    static func pcm16Data(from samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * MemoryLayout<Int16>.size)
        for sample in samples {
            let finite = sample.isFinite ? sample : 0
            let clamped = max(-1.0, min(1.0, finite))
            let scaled = clamped < 0 ? clamped * 32_768.0 : clamped * 32_767.0
            let value = Int16(clamping: Int(scaled.rounded())).littleEndian
            withUnsafeBytes(of: value) { bytes in
                data.append(contentsOf: bytes)
            }
        }
        return data
    }

    static func decodeServerEvent(from text: String) -> QwenRealtimeServerEvent {
        guard let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = object["type"] as? String
        else {
            return .ignored(type: "invalid_json")
        }

        switch type {
        case "session.created":
            return .sessionCreated

        case "session.updated":
            return .sessionUpdated

        case "conversation.item.input_audio_transcription.text":
            let committed = object["text"] as? String ?? ""
            let stash = object["stash"] as? String ?? ""
            let language = normalizedLanguage(object["language"] as? String)
            return .partial(text: committed, stash: stash, language: language)

        case "conversation.item.input_audio_transcription.delta":
            return .delta(object["delta"] as? String ?? "")

        case "conversation.item.input_audio_transcription.completed":
            let transcript = object["transcript"] as? String ?? ""
            let language = normalizedLanguage(object["language"] as? String)
            return .completed(transcript: transcript, language: language)

        case "conversation.item.input_audio_transcription.failed":
            let message = extractErrorMessage(from: object) ?? "Qwen3 ASR transcription failed."
            return .failed(message: message)

        case "session.finished":
            return .sessionFinished

        case "error":
            let errorDict = object["error"] as? [String: Any]
            let code = errorDict?["code"] as? String
            let message = extractErrorMessage(from: object) ?? "Qwen3 ASR returned an error."
            return .error(code: code, message: message)

        default:
            return .ignored(type: type)
        }
    }

    private static func normalizedLanguage(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func extractErrorMessage(from object: [String: Any]) -> String? {
        if let errorDict = object["error"] as? [String: Any] {
            if let message = errorDict["message"] as? String, !message.isEmpty {
                return message
            }
            if let code = errorDict["code"] as? String, !code.isEmpty {
                return code
            }
        }
        if let message = object["message"] as? String, !message.isEmpty {
            return message
        }
        return nil
    }

    private static func makeEventID() -> String {
        "evt_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
    }

    private static func serializeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [])
        guard let string = String(data: data, encoding: .utf8) else {
            throw QwenRealtimeEngineError.protocolSerializationFailed
        }
        return string
    }
}
