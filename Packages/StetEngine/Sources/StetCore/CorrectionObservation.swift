import Foundation

public struct CorrectionEditPair: Equatable, Sendable {
    public let original: String
    public let edited: String

    public init(original: String, edited: String) {
        self.original = original
        self.edited = edited
    }
}

/// Tracks a single verified dictation paste and settles at most once when editing ends.
public struct CorrectionObservation: Sendable {
    public enum Result: Equatable, Sendable {
        case waiting
        case evaluate(CorrectionEditPair)
        case finished
    }

    public static let verificationTimeout: TimeInterval = 2
    public static let observationWindow: TimeInterval = 30
    private static let clearGraceInterval: TimeInterval = 0.5

    private let prefix: String
    private let suffix: String
    private let inserted: String
    private let expected: String
    private let startedAt: TimeInterval
    private var verified = false
    private var ended = false
    private var latestRegion: String?
    private var clearedAt: TimeInterval?
    public private(set) var lastTerminationReason: String?

    public init?(before: String, selection: NSRange, inserted: String, startedAt: TimeInterval) {
        guard before.utf16.count <= 64_000,
            inserted.unicodeScalars.count <= 32_000,
            !inserted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let range = Self.validRange(selection, in: before)
        else { return nil }
        prefix = String(before[..<range.lowerBound])
        suffix = String(before[range.upperBound...])
        self.inserted = inserted
        expected = prefix + inserted + suffix
        self.startedAt = startedAt
    }

    public mutating func sample(_ field: String, at time: TimeInterval) -> Result {
        guard !ended else { return .finished }
        guard time >= startedAt else {
            ended = true
            lastTerminationReason = "clockMovedBackward"
            return .finished
        }
        if time - startedAt > Self.observationWindow {
            return finish(triggeredByCompletionKey: false, at: time)
        }
        guard field.utf16.count <= 96_000 else {
            ended = true
            lastTerminationReason = "fieldTooLarge"
            return .finished
        }

        if !verified {
            guard field.utf16.elementsEqual(expected.utf16) else {
                if time - startedAt >= Self.verificationTimeout {
                    ended = true
                    lastTerminationReason = "verificationTimeout"
                    return .finished
                }
                return .waiting
            }
            verified = true
            latestRegion = inserted
            clearedAt = nil
            return .waiting
        }

        if let region = extractRegion(from: field) {
            if region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return recordEmptyState(at: time)
            }
            latestRegion = region
            clearedAt = nil
            return .waiting
        }

        if field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return recordEmptyState(at: time)
        }

        // User moved outside the dictated bookmarks and edited surrounding text;
        // settle whatever valid edit was already captured inside the bookmarks.
        return finish(triggeredByCompletionKey: false, at: time)
    }

    public mutating func finish(
        currentField: String? = nil,
        triggeredByCompletionKey: Bool = false,
        at time: TimeInterval
    ) -> Result {
        guard !ended else { return .finished }
        guard time >= startedAt else {
            ended = true
            lastTerminationReason = "clockMovedBackward"
            return .finished
        }

        if let currentField, time - startedAt <= Self.observationWindow, currentField.utf16.count <= 96_000 {
            if !verified {
                if currentField.utf16.elementsEqual(expected.utf16) {
                    verified = true
                    latestRegion = inserted
                }
            } else if let region = extractRegion(from: currentField),
                !region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                latestRegion = region
                clearedAt = nil
            } else if !triggeredByCompletionKey,
                currentField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                ended = true
                lastTerminationReason = "clearedWithoutCompletionKey"
                return .finished
            }
        }

        ended = true
        guard verified else {
            lastTerminationReason = "pasteUnverified"
            return .finished
        }

        if let clearedAt {
            // Without Return/Enter/Tab, an emptied field means the user deleted or undid the dictation.
            guard triggeredByCompletionKey, time - clearedAt < Self.clearGraceInterval else {
                lastTerminationReason = "clearedWithoutCompletionKey"
                return .finished
            }
        }

        guard let edited = latestRegion,
            Self.shouldEvaluate(original: inserted, edited: edited)
        else {
            lastTerminationReason = "noSubstantiveEdit"
            return .finished
        }

        lastTerminationReason = nil
        return .evaluate(CorrectionEditPair(original: inserted, edited: edited))
    }

    public static func shouldEvaluate(original: String, edited: String) -> Bool {
        let orig = original.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let edit = edited.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !orig.isEmpty, !edit.isEmpty, orig != edit else { return false }
        guard orig.unicodeScalars.count <= 32_000, edit.unicodeScalars.count <= 32_000 else {
            return false
        }

        let origSubstantive = substantiveScalars(of: orig)
        let editSubstantive = substantiveScalars(of: edit)
        guard !editSubstantive.isEmpty, origSubstantive != editSubstantive else {
            return false
        }

        return true
    }

    private mutating func recordEmptyState(at time: TimeInterval) -> Result {
        if let clearedAt {
            if time - clearedAt >= Self.clearGraceInterval {
                ended = true
                lastTerminationReason = "clearedWithoutCompletionKey"
                return .finished
            }
        } else {
            clearedAt = time
        }
        return .waiting
    }

    private func extractRegion(from field: String) -> String? {
        let prefixCount = prefix.utf16.count
        let suffixCount = suffix.utf16.count
        guard field.utf16.count >= prefixCount + suffixCount,
            field.utf16.starts(with: prefix.utf16),
            field.utf16.suffix(suffixCount).elementsEqual(suffix.utf16),
            let range = Self.validRange(
                NSRange(location: prefixCount, length: field.utf16.count - prefixCount - suffixCount),
                in: field
            )
        else { return nil }
        return String(field[range])
    }

    private static func substantiveScalars(of text: String) -> [Unicode.Scalar] {
        let scalars = Array(text.unicodeScalars)
        var result: [Unicode.Scalar] = []
        result.reserveCapacity(scalars.count)

        for (index, scalar) in scalars.enumerated() {
            if isAlphanumeric(scalar) || isCombiningMark(scalar) || "+#@_".unicodeScalars.contains(scalar) {
                result.append(scalar)
            } else if scalar == ".", index + 1 < scalars.count, isAlphanumeric(scalars[index + 1]) {
                result.append(scalar)
            }
        }
        return result
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func isCombiningMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    private static func validRange(_ range: NSRange, in text: String) -> Range<String.Index>? {
        guard range.location >= 0, range.length >= 0, range.location <= text.utf16.count,
            range.length <= text.utf16.count - range.location
        else { return nil }
        let lower = text.utf16.index(text.utf16.startIndex, offsetBy: range.location)
        let upper = text.utf16.index(lower, offsetBy: range.length)
        guard let start = lower.samePosition(in: text.unicodeScalars),
            let end = upper.samePosition(in: text.unicodeScalars)
        else { return nil }
        return start..<end
    }
}
