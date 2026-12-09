import Foundation

/// A selectionless editor can reformat text elsewhere in the document. Pin
/// each side of the paste to a document edge or a unique nearby string.
struct SelectionlessCorrectionRegion: Sendable {
    private let left: String
    private let right: String
    private let atStart: Bool
    private let atEnd: Bool

    private init(_ field: String, hit: NSRange, context: Int) {
        let text = field as NSString
        let prefix = text.substring(to: hit.location)
        let suffix = text.substring(from: NSMaxRange(hit))
        left = String(prefix.suffix(context))
        right = String(suffix.prefix(context))
        atStart = left.utf16.count == hit.location
        atEnd = right.utf16.count == text.length - NSMaxRange(hit)
    }

    func region(in field: String) -> String? {
        func boundary(_ anchor: String, edge: Bool, end: Bool) -> NSRange? {
            let text = field as NSString
            if anchor.isEmpty { return NSRange(location: end ? text.length : 0, length: 0) }
            var options: NSString.CompareOptions = [.literal]
            if edge { options.insert(.anchored) }
            if end { options.insert(.backwards) }
            let hit = text.range(of: anchor, options: options)
            guard hit.location != NSNotFound else { return nil }
            if !edge {
                options.formSymmetricDifference(.backwards)
                guard text.range(of: anchor, options: options) == hit else { return nil }
            }
            return hit
        }
        guard let start = boundary(left, edge: atStart, end: false),
            let end = boundary(right, edge: atEnd, end: true),
            NSMaxRange(start) <= end.location
        else { return nil }
        return (field as NSString).substring(
            with: NSRange(location: NSMaxRange(start), length: end.location - NSMaxRange(start)))
    }

    static func verify(before: String, after: String, inserted: String) -> Self? {
        guard !before.utf16.elementsEqual(after.utf16) else { return nil }
        let new = after as NSString
        let count = inserted.utf16.count
        let prefix = zip(before.utf16, after.utf16).prefix(while: ==).count
        let suffix = zip(before.utf16.reversed(), after.utf16.reversed()).prefix(while: ==).count
        let lower = max(0, new.length - suffix - count)
        let upper = min(new.length, prefix + count)

        // Prefer the single replacement explaining the actual changed range.
        // It may share letters with the old selection.
        if lower <= upper {
            let search = NSRange(location: lower, length: upper - lower)
            let hit = new.range(of: inserted, options: .literal, range: search)
            if hit.location != NSNotFound {
                guard hit == new.range(of: inserted, options: [.literal, .backwards], range: search),
                    new.length - count <= before.utf16.count
                else { return nil }
                let local = Self(after, hit: hit, context: 64)
                if local.region(in: after)?.utf16.elementsEqual(inserted.utf16) == true { return local }
                // Repeated local context can still be pinned to the document edges.
                return Self(after, hit: hit, context: new.length)
            }
        }

        // When unrelated text changed too, require a unique new occurrence
        // whose two boundaries can also identify its old slot.
        var match: Self?
        var cursor = 0
        var occurrences = 0
        while cursor < new.length {
            let hit = new.range(
                of: inserted, options: .literal, range: NSRange(location: cursor, length: new.length - cursor))
            guard hit.location != NSNotFound else { break }
            occurrences += 1
            guard occurrences <= 128 else { return nil }
            cursor = hit.location + 1
            let local = Self(after, hit: hit, context: 64)
            guard let old = local.region(in: before), !old.utf16.elementsEqual(inserted.utf16),
                local.region(in: after)?.utf16.elementsEqual(inserted.utf16) == true
            else { continue }
            guard match == nil else { return nil }
            match = local
        }
        return match
    }
}
