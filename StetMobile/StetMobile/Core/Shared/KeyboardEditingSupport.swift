import CoreGraphics
import Foundation
import UIKit

enum KeyboardWingKeys {
    static let leftSymbols: [String] = ["/", "@", "#", "-"]

    static func rightPunctuation(for language: SpeechRecognitionLanguage) -> [String] {
        switch language {
        case .chineseSimplified, .chineseTraditional:
            ["，", "。", "？"]
        case .japanese:
            ["、", "。", "？"]
        case .englishUS, .korean:
            [",", ".", "?"]
        }
    }

    static func accessibilityLabel(for symbol: String) -> String {
        switch symbol {
        case ",", "，":
            "Comma"
        case ".", "。":
            "Period"
        case "、":
            "Enumeration Comma"
        case "?", "？":
            "Question Mark"
        case "/":
            "Slash"
        case "@":
            "At Sign"
        case "#":
            "Number Sign"
        case "-":
            "Hyphen"
        default:
            symbol
        }
    }
}

enum KeyboardLanguageSwitch {
    static func shortBadge(for language: SpeechRecognitionLanguage) -> String {
        switch language {
        case .chineseSimplified:
            "中"
        case .chineseTraditional:
            "繁"
        case .englishUS:
            "EN"
        case .japanese:
            "日"
        case .korean:
            "한"
        }
    }

    static func nextLanguage(after current: SpeechRecognitionLanguage) -> SpeechRecognitionLanguage {
        switch current {
        case .englishUS:
            .chineseSimplified
        case .chineseSimplified, .chineseTraditional, .japanese, .korean:
            .englishUS
        }
    }
}

enum KeyboardReturnKeyPresentation {
    static func title(for returnKeyType: UIReturnKeyType?) -> String {
        switch returnKeyType {
        case .send:
            "send"
        case .search, .google, .yahoo:
            "search"
        case .go:
            "go"
        case .done:
            "done"
        case .next:
            "next"
        case .join:
            "join"
        case .route:
            "route"
        case .continue:
            "continue"
        default:
            "return"
        }
    }
}

/// Tracks the most recently inserted dictation so the keyboard can offer a safe one-tap undo.
struct KeyboardLastDictationUndoTracker: Equatable {
    private(set) var lastInsertedText: String?

    var canUndo: Bool {
        lastInsertedText != nil
    }

    mutating func recordInsertion(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lastInsertedText = trimmed.isEmpty ? nil : text
    }

    mutating func invalidate() {
        lastInsertedText = nil
    }

    mutating func handleManualBackwardDelete() {
        guard var current = lastInsertedText, !current.isEmpty else {
            lastInsertedText = nil
            return
        }
        current.removeLast()
        lastInsertedText = current.isEmpty ? nil : current
    }

    mutating func reconcile(documentContextBeforeInput: String?) {
        guard let inserted = lastInsertedText else { return }
        guard Self.matchesContext(inserted: inserted, beforeInput: documentContextBeforeInput) else {
            lastInsertedText = nil
            return
        }
    }

    mutating func consumeUndoDeleteCount(documentContextBeforeInput: String?) -> Int {
        guard let inserted = lastInsertedText else { return 0 }
        lastInsertedText = nil
        guard Self.matchesContext(inserted: inserted, beforeInput: documentContextBeforeInput) else {
            return 0
        }
        return inserted.count
    }

    private static func matchesContext(inserted: String, beforeInput: String?) -> Bool {
        guard let beforeInput else { return true }
        guard !beforeInput.isEmpty else { return false }
        if beforeInput.count >= inserted.count {
            return beforeInput.hasSuffix(inserted)
        }
        // Some host apps only expose the trailing window of the current line.
        return inserted.hasSuffix(beforeInput)
    }
}

/// Converts horizontal pan gestures on the space key into incremental cursor character offsets.
struct KeyboardCursorTrackpad: Equatable {
    let activationThreshold: CGFloat
    let pointsPerCharacter: CGFloat

    private(set) var isActive = false
    private var consumedSteps = 0

    init(activationThreshold: CGFloat = 10, pointsPerCharacter: CGFloat = 12) {
        self.activationThreshold = max(1, activationThreshold)
        self.pointsPerCharacter = max(1, pointsPerCharacter)
    }

    mutating func reset() {
        isActive = false
        consumedSteps = 0
    }

    mutating func update(translationX: CGFloat) -> Int {
        if !isActive {
            guard abs(translationX) >= activationThreshold else { return 0 }
            isActive = true
        }

        let effectiveTranslation: CGFloat
        if abs(translationX) <= activationThreshold {
            effectiveTranslation = 0
        } else if translationX > 0 {
            effectiveTranslation = translationX - activationThreshold
        } else {
            effectiveTranslation = translationX + activationThreshold
        }

        let targetSteps = Int((effectiveTranslation / pointsPerCharacter).rounded(.towardZero))
        let delta = targetSteps - consumedSteps
        consumedSteps = targetSteps
        return delta
    }
}
