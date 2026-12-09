import Foundation

/// A terminal bookmark names physical rows and the text on either side of the
/// paste in those rows. History above the bookmark can move independently.
struct TerminalCorrectionRegion: Sendable {
    static let tailLength = 32_768
    let leading: String
    let trailing: String
    let previous: [String]
    let following: [String]
    let rows: Int
    let joiner: String
    let original: String
    let rowsBelow: Int
    let charactersBelow: Int
    let wrapWidths: [Int]

    static func screen(_ text: String, keepEmptySlot: Bool = false) -> [String] {
        let tail = String(decoding: text.utf16.suffix(tailLength), as: UTF16.self)
        var rows = tail.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        // hc and AX terminals can pad the viewport to its physical height.
        // Keep one possible empty input row in the pre-paste snapshot.
        let count = rows.count
        while let last = rows.last, last.trimmingCharacters(in: .whitespaces).isEmpty { rows.removeLast() }
        if rows.isEmpty || (keepEmptySlot && rows.count != count) { rows.append("") }
        return rows
    }

    static func verify(before: [String], after: [String], inserted: String) -> Self? {
        guard before != after else { return nil }
        let unchangedTop = zip(before, after).prefix(while: ==).count
        let unchangedBottom = zip(before.reversed(), after.reversed()).prefix(while: ==).count
        let oldRows = Dictionary(grouping: before.indices) { before[$0].trimmingCharacters(in: .whitespaces) }
        // Try literal text first. A renderer can split a word or consume the
        // space between words at the right margin.
        for joiner in ["\n", "", " "] {
            let rendered = after.joined(separator: joiner) as NSString
            var offsets = [0]
            for line in after {
                offsets.append(offsets.last! + line.utf16.count + joiner.utf16.count)
            }
            var cursor = offsets[unchangedTop]
            var match: Self?
            var occurrences = 0
            let searchEnd = min(rendered.length, offsets[after.count - unchangedBottom])
            while cursor < searchEnd {
                let hit = rendered.range(
                    of: inserted, options: .literal, range: NSRange(location: cursor, length: searchEnd - cursor)
                )
                guard hit.location != NSNotFound else { break }
                occurrences += 1
                // Bound ambiguous scans in a single changed row of repeated glyphs.
                guard occurrences <= 512 else { return nil }
                cursor = hit.location + 1
                let start = row(containing: hit.location, offsets: offsets)
                let end = row(containing: NSMaxRange(hit) - 1, offsets: offsets)
                guard end >= unchangedTop, start < after.count - unchangedBottom else { continue }
                let left = hit.location - offsets[start]
                let right = NSMaxRange(hit) - offsets[end]
                guard left < after[start].utf16.count, right <= after[end].utf16.count else { continue }
                let leading = (after[start] as NSString).substring(to: left)
                let trailing = (after[end] as NSString).substring(from: right)
                let previous = Array(after[max(0, start - 2)..<start])
                let following = Array(after.dropFirst(end + 1).prefix(2))
                guard
                    ([leading, trailing] + previous + following).contains(where: {
                        !$0.trimmingCharacters(in: .whitespaces).isEmpty
                    })
                else { continue }
                let slot = (leading + trailing).trimmingCharacters(in: .whitespaces)
                // Tie this occurrence to a previously empty slot in the same
                // context. Old echoes in scrollback cannot verify a new paste.
                let slots = (oldRows[slot] ?? []).lazy.filter { index in
                    before[..<index].suffix(previous.count).elementsEqual(previous)
                        && before.dropFirst(index + 1).prefix(following.count).elementsEqual(following)
                        && (!following.isEmpty || before.dropFirst(index + 1).allSatisfy(\.isEmpty))
                }
                guard slots.prefix(2).count == 1 else { continue }
                // A scrolling viewport can expose an old copy with the same
                // prompt. Its original neighborhood must also be new.
                let oldStarts = oldRows[after[start].trimmingCharacters(in: .whitespaces)] ?? []
                let alreadyVisible = oldStarts.contains { index in
                    let last = index + end - start
                    return last < before.count && before[index...last].elementsEqual(after[start...end])
                        && before[..<index].suffix(previous.count).elementsEqual(previous)
                        && before.dropFirst(last + 1).prefix(following.count).elementsEqual(following)
                }
                guard !alreadyVisible else { continue }
                let candidate = Self(
                    leading: leading, trailing: trailing, previous: previous, following: following,
                    rows: end - start + 1, joiner: joiner, original: inserted, rowsBelow: after.count - end - 1,
                    charactersBelow: after.dropFirst(end + 1).reduce(0) { $0 + $1.utf16.count },
                    wrapWidths: joiner == "\n" ? [] : after[start..<end].map { $0.utf16.count }
                )
                guard match == nil else { return nil }
                match = candidate
            }
            if let match { return match }
        }
        return nil
    }

    private static func row(containing offset: Int, offsets: [Int]) -> Int {
        var lower = 0
        var upper = offsets.count - 1
        while lower + 1 < upper {
            let mid = (lower + upper) / 2
            if offsets[mid] <= offset { lower = mid } else { upper = mid }
        }
        return lower
    }

    func extract(from lines: [String]) -> String? {
        var candidate: String?
        let expectedStart = lines.count - rowsBelow - rows
        let lower = max(0, expectedStart - 3)
        let upper = min(lines.count - rows, expectedStart + 3)
        guard lower <= upper else { return nil }
        for start in lower...upper where lines[start].utf16.starts(with: leading.utf16) {
            let end = start + rows - 1
            let below = lines.dropFirst(end + 1)
            guard lines[end].utf16.suffix(trailing.utf16.count).elementsEqual(trailing.utf16),
                lines[..<start].suffix(previous.count).elementsEqual(previous),
                below.prefix(following.count).elementsEqual(following),
                abs(below.reduce(0) { $0 + $1.utf16.count } - charactersBelow) <= 1024
            else { continue }
            // A new physical row could be a wrap continuation or program
            // output. Only an empty row or another copy of the prompt marks
            // a known boundary when the original input ended the viewport.
            if following.isEmpty
                && !below.allSatisfy({
                    let line = $0.trimmingCharacters(in: .whitespaces)
                    return line.isEmpty || line == leading.trimmingCharacters(in: .whitespaces)
                })
            {
                continue
            }
            guard zip(wrapWidths, lines[start..<end]).allSatisfy({ abs($0 - $1.utf16.count) <= 2 }) else { continue }
            let span = lines[start...end].joined(separator: joiner)
            guard span.utf16.count >= leading.utf16.count + trailing.utf16.count else { continue }
            let range = NSRange(
                location: leading.utf16.count, length: span.utf16.count - leading.utf16.count - trailing.utf16.count)
            guard let indices = Range(range, in: span) else { return nil }
            let local = String(span[indices])
            // A redraw must not turn a short dictated word into a log record.
            guard candidate == nil, local.count <= original.count + max(24, original.count / 2) else { return nil }
            // A full replacement of a word (including cross-script fixes) is
            // common. A full replacement of a long command is a redraw.
            if original.count > 48 {
                let head = zip(original, local).prefix(while: ==).count
                let tail = zip(original.reversed(), local.reversed()).prefix(while: ==).count
                guard max(original.count, local.count) - head - tail <= max(48, original.count / 2) else { return nil }
            }
            candidate = local
        }
        return candidate
    }
}
