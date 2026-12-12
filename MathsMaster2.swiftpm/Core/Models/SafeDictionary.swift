import Foundation

extension Dictionary {
    /// Like `Dictionary(safePairs:)`, but a duplicate key keeps the FIRST value instead of trapping.
    /// Real libraries can contain duplicate ids (iCloud "name (1)" conflict copies merged into one manifest, a
    /// hand-edited `library.json`, repeated server hits), and a trap here crashes the whole app.
    init<S: Sequence>(safePairs pairs: S) where S.Element == (Key, Value) {
        self.init(pairs, uniquingKeysWith: { first, _ in first })
    }
}
