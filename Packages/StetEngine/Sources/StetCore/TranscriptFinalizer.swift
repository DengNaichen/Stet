import Foundation

/// Final-text cleanup shared by macOS and iOS after transcription and optional rewrite.
public enum TranscriptFinalizer {
    public enum PunctuationWidth: Sendable, Equatable {
        /// Fix half-width / full-width punctuation from character context and language.
        case normalize
        /// Keep punctuation as produced; cloud rewrite already formats it.
        case preserve

        public static func forRewriteProvider(_ provider: DictationProvider?) -> Self {
            switch provider {
            case .openAI, .groq, .deepSeek, .qwen, .glm, .doubao, .google, .anthropic, .custom:
                return .preserve
            case .appleIntelligence, nil:
                return .normalize
            }
        }
    }

    /// Trims, optionally normalizes punctuation width, then drops one trailing
    /// period ("。" or ".") so text pasted into AI tools has no stray terminator.
    public static func finalize(
        _ text: String,
        languageCode: String?,
        punctuationWidth: PunctuationWidth
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized =
            switch punctuationWidth {
            case .normalize: PunctuationNormalizer.normalize(trimmed, languageCode: languageCode)
            case .preserve: trimmed
            }
        return stripTrailingPeriod(normalized)
    }

    static func stripTrailingPeriod(_ text: String) -> String {
        if text.hasSuffix("。") || text.hasSuffix(".") {
            return String(text.dropLast())
        }
        return text
    }
}
