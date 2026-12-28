import Foundation

enum NCOPosition {
    case top, bottom, scroll
}

struct NCOTrajectory {
    let start: Double
    let duration: Double
    let width: Double
    let placement: NCOPosition

    func x(at time: Double, screen: Double) -> Double {
        if placement != .scroll { return (screen - width) / 2 }
        return screen - (time - start) * (screen + width) / duration
    }

    func canFollow(_ previous: Self, screen: Double) -> Bool {
        let end = previous.start + previous.duration
        if start >= end { return true }
        guard placement == .scroll, previous.placement == .scroll else { return false }
        // Separation is linear. Check both ends of the shared interval so longer text can't overtake.
        let until = min(end, start + duration)
        return [start, until].allSatisfy { t in
            x(at: t, screen: screen) >= previous.x(at: t, screen: screen) + previous.width + 4
        }
    }
}

extension Array where Element == NCOComment {
    func firstIndex(atOrAfter time: Double) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid].time < time { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func filtered(words: String, users: String) -> Self {
        func lines(_ text: String) -> [String] {
            text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let blocked = Set(lines(users))
        let terms = lines(words)
        if terms.isEmpty && blocked.isEmpty { return self }
        return filter { row in
            !blocked.contains(row.user) && !terms.contains { row.body.localizedCaseInsensitiveContains($0) }
        }
    }
}
