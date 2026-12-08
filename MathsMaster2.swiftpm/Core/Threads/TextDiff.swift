import Foundation

/// The additions-only rule (guidelines §6.2, design plan §4.5): an edit to an existing card may only
/// insert text. Deleting every inserted span from the new text must give back the old text exactly,
/// i.e. the old text is a subsequence of the new. The app re-checks every proposal itself, whatever
/// the server says, against the card as it is *now*.
enum TextDiff {
    struct Segment: Hashable, Sendable {
        enum Kind: String, Hashable, Sendable { case same, added, removed }
        var kind: Kind
        var text: String
    }

    struct Insertion: Hashable, Sendable {
        /// Offset in unicode scalars into the new text.
        var offset: Int
        var text: String
    }

    struct Result: Hashable, Sendable {
        var original: String
        var proposed: String
        var segments: [Segment]
        /// True when nothing of the original is removed or rewritten.
        var additionsOnly: Bool
        var insertions: [Insertion]
        var addedCount: Int
        var removedCount: Int
        var isUnchanged: Bool { original == proposed }
    }

    static func evaluate(original: String, proposed: String) -> Result {
        if original == proposed {
            return Result(original: original, proposed: proposed, segments: original.isEmpty ? [] : [Segment(kind: .same, text: original)],
                          additionsOnly: true, insertions: [], addedCount: 0, removedCount: 0)
        }
        let old = Array(original.unicodeScalars)
        let new = Array(proposed.unicodeScalars)
        if let alignment = subsequenceAlignment(old, in: new) {
            // Pure insertions: walk the new text, marking scalars that match the old text as "same".
            var segments: [Segment] = []
            var insertions: [Insertion] = []
            var buffer = String.UnicodeScalarView()
            var kind: Segment.Kind = .same
            var insertStart = 0
            func flush() {
                guard !buffer.isEmpty else { return }
                let text = String(buffer)
                segments.append(Segment(kind: kind, text: text))
                if kind == .added { insertions.append(Insertion(offset: insertStart, text: text)) }
                buffer = String.UnicodeScalarView()
            }
            for (i, scalar) in new.enumerated() {
                let k: Segment.Kind = alignment[i] ? .same : .added
                if k != kind { flush(); kind = k; insertStart = i }
                buffer.append(scalar)
            }
            flush()
            let added = insertions.reduce(0) { $0 + $1.text.unicodeScalars.count }
            return Result(original: original, proposed: proposed, segments: segments, additionsOnly: true,
                          insertions: insertions, addedCount: added, removedCount: 0)
        }
        // Something was removed or rewritten: show a token-level diff.
        let segments = tokenDiff(old: tokens(of: original), new: tokens(of: proposed))
        let added = segments.filter { $0.kind == .added }.reduce(0) { $0 + $1.text.unicodeScalars.count }
        let removed = segments.filter { $0.kind == .removed }.reduce(0) { $0 + $1.text.unicodeScalars.count }
        return Result(original: original, proposed: proposed, segments: segments, additionsOnly: false,
                      insertions: [], addedCount: added, removedCount: max(removed, 1))
    }

    /// For each scalar of `big`, whether it is matched by the (greedy, leftmost) embedding of `small`; nil if `small` isn't a subsequence.
    private static func subsequenceAlignment(_ small: [Unicode.Scalar], in big: [Unicode.Scalar]) -> [Bool]? {
        guard small.count <= big.count else { return nil }
        var matched = [Bool](repeating: false, count: big.count)
        var j = 0
        for (i, scalar) in big.enumerated() where j < small.count && scalar == small[j] {
            matched[i] = true
            j += 1
        }
        return j == small.count ? matched : nil
    }

    /// Words (letters and digits), single other scalars (so markup and punctuation diff cleanly).
    static func tokens(of text: String) -> [String] {
        var out: [String] = []
        var word = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                word.append(scalar)
            } else {
                if !word.isEmpty { out.append(String(word)); word = String.UnicodeScalarView() }
                out.append(String(scalar))
            }
        }
        if !word.isEmpty { out.append(String(word)) }
        return out
    }

    private static let maxCells = 4_000_000

    private static func tokenDiff(old: [String], new: [String]) -> [Segment] {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)])
        let b = Array(new[prefix..<(new.count - suffix)])
        var raw: [Segment] = []
        if prefix > 0 { raw.append(Segment(kind: .same, text: old[0..<prefix].joined())) }
        if a.count * b.count > maxCells || a.isEmpty || b.isEmpty {
            if !a.isEmpty { raw.append(Segment(kind: .removed, text: a.joined())) }
            if !b.isEmpty { raw.append(Segment(kind: .added, text: b.joined())) }
        } else {
            // Longest common subsequence table, filled from the end.
            let n = a.count, m = b.count
            var table = [Int32](repeating: 0, count: (n + 1) * (m + 1))
            let w = m + 1
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * w + j] = a[i] == b[j] ? table[(i + 1) * w + j + 1] + 1 : max(table[(i + 1) * w + j], table[i * w + j + 1])
                }
            }
            var i = 0, j = 0
            while i < n || j < m {
                if i < n, j < m, a[i] == b[j] {
                    raw.append(Segment(kind: .same, text: a[i])); i += 1; j += 1
                } else if j < m, i == n || table[i * w + j + 1] >= table[(i + 1) * w + j] {
                    raw.append(Segment(kind: .added, text: b[j])); j += 1
                } else {
                    raw.append(Segment(kind: .removed, text: a[i])); i += 1
                }
            }
        }
        if suffix > 0 { raw.append(Segment(kind: .same, text: old[(old.count - suffix)...].joined())) }
        // Merge neighbours of the same kind.
        var merged: [Segment] = []
        for s in raw where !s.text.isEmpty {
            if let last = merged.last, last.kind == s.kind { merged[merged.count - 1].text += s.text } else { merged.append(s) }
        }
        return merged
    }
}
