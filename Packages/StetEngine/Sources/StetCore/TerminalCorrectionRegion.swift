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

    static func screen(_ text: String) -> [String] {
        let tail = String(decoding: text.utf16.suffix(tailLength), as: UTF16.self)
        return tail.replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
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
            let needle = inserted as NSString
            var offsets = [0]
            for line in after {
                offsets.append(offsets.last! + line.utf16.count + joiner.utf16.count)
            }
            var cursor = 0
            var match: Self?
            while cursor < rendered.length {
                let hit = rendered.range(
                    of: inserted, options: .literal, range: NSRange(location: cursor, length: rendered.length - cursor)
                )
                guard hit.location != NSNotFound else { break }
                cursor = hit.location + max(1, needle.length)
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
                let slot = (leading + trailing).trimmingCharacters(in: .whitespaces)
                // Tie this occurrence to a previously empty slot in the same
                // context. Old echoes in scrollback cannot verify a new paste.
                let slots = (oldRows[slot] ?? []).lazy.filter { index in
                    before[..<index].suffix(previous.count).elementsEqual(previous)
                        && before.dropFirst(index + 1).prefix(following.count).elementsEqual(following)
                        && (following.isEmpty ? index == before.count - 1 : true)
                }
                guard slots.prefix(2).count == 1 else { continue }
                let candidate = Self(
                    leading: leading, trailing: trailing, previous: previous, following: following,
                    rows: end - start + 1, joiner: joiner, original: inserted, rowsBelow: after.count - end - 1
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
        for start in lines.indices where lines[start].hasPrefix(leading) {
            let end = start + rows - 1
            guard end < lines.count, lines[end].hasSuffix(trailing),
                lines[..<start].suffix(previous.count).elementsEqual(previous),
                lines.dropFirst(end + 1).prefix(following.count).elementsEqual(following),
                abs(lines.count - end - 1 - rowsBelow) <= 3
            else { continue }
            // Neither an unlabelled first row nor an empty viewport boundary
            // can identify a command once the rest of the screen changes.
            guard !leading.isEmpty || !trailing.isEmpty || !previous.isEmpty || !following.isEmpty else { return nil }
            let span = lines[start...end].joined(separator: joiner)
            guard span.utf16.count >= leading.utf16.count + trailing.utf16.count else { continue }
            let range = NSRange(
                location: leading.utf16.count, length: span.utf16.count - leading.utf16.count - trailing.utf16.count)
            guard let indices = Range(range, in: span) else { return nil }
            let local = String(span[indices])
            // A redraw must not turn a short dictated word into a log record.
            guard candidate == nil, local.count <= original.count + max(24, original.count / 2) else { return nil }
            candidate = local
        }
        return candidate
    }
}
