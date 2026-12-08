import Foundation

/// Which Tripos part is taken in which academic year. Each year maps to exactly one part and each
/// part is taken once. Stored in `library.json` (`yearParts`) so every copy of the app agrees.
extension LibraryManifest {
    /// The owner's timeline (2025–26 = Part IA, 2026–27 = Part IB, 2027–28 = Part II), used for
    /// years the library has no explicit entry for.
    static let defaultPartByStartYear: [Int: TriposPart] = [2025: .partIA, 2026: .partIB, 2027: .partII]

    /// Years the mapping covers: the defaults plus any explicitly mapped years, oldest first.
    var mappedStartYears: [Int] {
        Set(Self.defaultPartByStartYear.keys)
            .union((yearParts ?? [:]).keys.compactMap { Int($0) })
            .sorted()
    }

    /// The part taken in the academic year starting in `startYear`, nil if the year isn't mapped.
    func part(forStartYear startYear: Int) -> TriposPart? {
        yearParts?[String(startYear)] ?? Self.defaultPartByStartYear[startYear]
    }

    /// The (earliest) academic year in which `part` is taken.
    func startYear(for part: TriposPart) -> Int? {
        mappedStartYears.first { self.part(forStartYear: $0) == part }
    }

    /// Sets the part for a year and keeps the mapping one-to-one: the year that had `part` gets the
    /// part `startYear` had before (a swap), so no part is taken twice.
    mutating func setPart(_ part: TriposPart, forStartYear startYear: Int) {
        var mapping: [String: TriposPart] = [:]
        for y in mappedStartYears { mapping[String(y)] = self.part(forStartYear: y) }
        let previous = mapping[String(startYear)]
        if let other = mapping.first(where: { $0.value == part && $0.key != String(startYear) })?.key {
            if let previous { mapping[other] = previous } else { mapping[other] = nil }
        }
        mapping[String(startYear)] = part
        yearParts = mapping
    }
}
