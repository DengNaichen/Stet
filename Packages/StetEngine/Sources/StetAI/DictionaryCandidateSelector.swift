import Foundation

public struct DictionaryCandidateEntry: Sendable, Equatable, Hashable {
    public let term: String
    public let aliases: [String]

    public init(term: String, aliases: [String] = []) {
        self.term = term
        self.aliases = aliases
    }
}

public enum DictionaryCandidateSelector: Sendable {
    public nonisolated static func select(
        for rawText: String, from preferredSpellings: [String], maxCandidates: Int = 5
    ) -> [String] {
        select(for: rawText, from: preferredSpellings.map { DictionaryCandidateEntry(term: $0) },
               maxCandidates: maxCandidates)
    }

    public nonisolated static func select(
        for rawText: String, from entries: [DictionaryCandidateEntry], maxCandidates: Int = 5
    ) -> [String] {
        guard !rawText.isEmpty, !entries.isEmpty, maxCandidates > 0 else { return [] }
        let lower = rawText.lowercased()
        lazy var windows = latinWindows(rawText).map(LatinKey.init)
        lazy var syllables = pinyin(rawText)
        var scores: [String: Double] = [:]
        for entry in entries {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            let score: Double
            if entry.aliases.contains(where: {
                let alias = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !alias.isEmpty && lower.contains(alias)
            }) {
                score = 1
            } else if term.contains(#/[一-鿿]/#) {
                score = rawText.contains(term) ? 1 : pinyinScore(pinyin(term), in: syllables)
            } else {
                let key = LatinKey(compact(term))
                score = windows.reduce(0) { max($0, key.score(against: $1)) }
            }
            if score > scores[term, default: 0] { scores[term] = score }
        }
        return scores.sorted {
            if $0.value != $1.value { return $0.value > $1.value }
            return $0.key.compare($1.key, locale: Locale(identifier: "en_US")) == .orderedAscending
        }.prefix(maxCandidates).map(\.key)
    }

    private static func pinyin(_ text: String) -> [String] {
        let latin = NSMutableString(string: text)
        guard CFStringTransform(latin, nil, kCFStringTransformToLatin, false),
              CFStringTransform(latin, nil, kCFStringTransformStripCombiningMarks, false)
        else { return [] }
        return latin.lowercased.matches(of: #/[a-z0-9]+/#).map { match in
            String(match.output)
                .replacing(#/^([zcs])h/#) { String($0.1) }
                .replacing(#/^l/#, with: "n")
                .replacing(#/^f/#, with: "h")
                .replacing(#/([iea]n)g$/#) { String($0.1) }
        }
    }

    private static func pinyinScore(_ term: [String], in text: [String]) -> Double {
        guard !term.isEmpty, term.count <= text.count else { return 0 }
        let target = term.joined(separator: " ")
        var best = 0.0
        for start in 0...(text.count - term.count) {
            let window = text[start..<(start + term.count)]
            if window.elementsEqual(term) { return 1 }
            if term.count >= 3 {
                best = max(best, similarity(target, window.joined(separator: " ")))
            }
        }
        return best >= 0.85 ? best : 0
    }

    private static let hybrid: [Substring: String] = [
        "的": "de", "得": "de", "地": "de", "特": "te", "克": "ke", "斯": "si", "尔": "er",
        "拉": "la", "勒": "le", "格": "ge", "德": "de", "达": "da", "米": "mi", "莫": "mo",
    ]

    private static func compact(_ text: String) -> String {
        text.lowercased().replacing(#/[^a-z0-9]/#, with: "")
    }

    private static func latinWindows(_ text: String) -> Set<String> {
        var windows = Set<String>()
        var suffixes: [String] = []
        var end = text.startIndex
        for match in text.matches(of: #/([A-Za-z][A-Za-z0-9._-]*|[0-9]+[A-Za-z]+)([一-鿿])?/#) {
            let word = match.1
            let token = compact(String(word))
            if !text[end..<word.startIndex].contains(#/[^\s._-]/#) {
                suffixes = suffixes.suffix(3).map { $0 + token }
            } else {
                suffixes.removeAll()
            }
            suffixes.append(token)
            windows.formUnion(suffixes)
            end = word.endIndex
            if word.count <= 2, let character = match.2, let syllable = hybrid[character] {
                windows.insert(token + syllable)
                suffixes.removeAll()
            }
        }
        return windows
    }

    private struct LatinKey {
        let raw: String
        let phonetic: String
        let skeleton: String

        init(_ raw: String) {
            self.raw = raw
            let base = raw.replacing("ph", with: "f")
                .replacing(#/sh|ch|zh/#, with: "x")
                .replacing(#/ck|qu|q/#, with: "k")
                .replacing(#/c(?=[eiy])/#, with: "s")
                .replacing("c", with: "k").replacing("v", with: "w").replacing("gh", with: "")
            skeleton = Self.collapse(base.replacing(#/[aeiouy]/#, with: ""))
            let key = Self.collapse(base.replacing("z", with: "s"))
            if key.count > 2, let first = key.first {
                let head = "aeiou".contains(first) ? "a" : String(first)
                phonetic = head + Self.collapse(String(key.dropFirst()).replacing(#/[aeiouyh]/#, with: ""))
            } else {
                phonetic = key
            }
        }

        private static func collapse(_ text: String) -> String {
            text.reduce(into: "") { if $0.last != $1 { $0.append($1) } }
        }

        func score(against window: LatinKey) -> Double {
            guard !raw.isEmpty else { return 0 }
            if raw == window.raw { return 1 }
            let a = raw.utf8.count
            let b = window.raw.utf8.count
            let sameStart = raw.first == window.raw.first
            if a <= 3 {
                guard abs(a - b) <= 1, sameStart else { return 0 }
            } else if Double(min(a, b)) / Double(max(a, b)) < 0.58 {
                return 0
            }
            let spelling = similarity(raw, window.raw)
            let sound = similarity(phonetic, window.phonetic)
            if a <= 3 {
                return spelling >= 0.66 || sound >= 0.85 ? max(spelling, sound) : 0
            }
            if a == 4 {
                guard spelling >= 0.72 || (sameStart && sound >= 0.85 && similarity(skeleton, window.skeleton) >= 0.66)
                else { return 0 }
                return max(spelling, sound)
            }
            guard spelling >= 0.65 || (sound >= 0.75 && similarity(skeleton, window.skeleton) >= 0.6)
            else { return 0 }
            return max(spelling, sound * 0.95)
        }
    }

    // Both inputs are ASCII after normalization. Keep just one Levenshtein row.
    private static func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        var row = Array(0...b.utf8.count)
        for (i, left) in a.utf8.enumerated() {
            var diagonal = row[0]
            row[0] = i + 1
            for (j, right) in b.utf8.enumerated() {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, diagonal + (left == right ? 0 : 1))
                diagonal = above
            }
        }
        return 1 - Double(row[b.utf8.count]) / Double(max(a.utf8.count, b.utf8.count))
    }
}
