import Foundation

/// Which weaknesses a flashcard check may *propose* to the My Mistakes tracker.
///
/// A flashcard review can be 80 cards in a sitting, so nothing a card thread detects is saved automatically:
/// each detection is held as a chip with **Log it** / **Not a big deal (Ignore)**, and with "Only log major
/// mistakes" on (the default) minor ones are dropped outright. Example sheets and past-paper practice keep
/// logging weaknesses automatically.
enum FlashcardWeaknessPolicy {
    /// `UserDefaults` key of the "Only log major mistakes" switch.
    static let majorOnlyKey = "flashcards.logMajorOnly"

    /// Severity the server may send on a detected weakness (`"minor"` / `"major"`); anything else counts as unknown.
    enum Severity: String, Sendable { case minor, major }

    static func severity(of weakness: VPSDetectedWeakness) -> Severity? {
        guard let raw = weakness.severity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        return Severity(rawValue: raw)
    }

    /// Whether the switch is on (default: on).
    static func majorOnly(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: majorOnlyKey) == nil ? true : defaults.bool(forKey: majorOnlyKey)
    }

    /// Weaknesses worth showing as chips: drops incomplete ones, duplicates (same category + concept, case-insensitive)
    /// and, with `majorOnly`, those the server marked minor. Unknown severity is kept (the student decides).
    static func proposals(from detected: [VPSDetectedWeakness], majorOnly: Bool,
                          excluding existing: [VPSDetectedWeakness] = []) -> [VPSDetectedWeakness] {
        var seen = Set(existing.map(key))
        var result: [VPSDetectedWeakness] = []
        for item in detected {
            guard !item.concept.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !item.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if majorOnly, severity(of: item) == .minor { continue }
            guard seen.insert(key(item)).inserted else { continue }
            result.append(item)
        }
        return result
    }

    /// Stable identity of a chip.
    static func key(_ w: VPSDetectedWeakness) -> String {
        (w.category + "|" + w.concept).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
