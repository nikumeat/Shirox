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

// At most one predecessor per row is needed when overlap is disabled. Once a later
// scroll can follow it without overtaking, all earlier comments will clear first.
struct NCOLanes {
    private var slots: [NCOTrajectory?] = []
    private var overflow = 0

    mutating func reset(count: Int) {
        slots = Array(repeating: nil, count: max(count, 1))
        overflow = 0
    }

    mutating func place(_ path: NCOTrajectory, screen: Double, span: Int, overlap: Bool, maxOffset: Int? = nil) -> Int? {
        let height = min(slots.count, max(span, 1))
        let last = slots.count - height
        let reverse = path.placement == .bottom
        let bound = min(last,maxOffset ?? last)
        for index in 0...bound {
            let start = reverse ? last - index : index
            let range = start..<(start + height)
            if range.allSatisfy({ i in
                guard let old = slots[i] else { return true }
                return path.canFollow(old, screen: screen)
            }) {
                for i in range { slots[i] = path }
                return maxOffset == nil ? start : index
            }
        }
        guard overlap else { return nil }
        let slot = overflow % (bound + 1)
        overflow += 1
        return reverse && maxOffset == nil ? last - slot : slot
    }
}

extension NCOComment {
    var placement: NCOPosition {
        commands.contains("ue") ? .top : commands.contains("shita") ? .bottom : .scroll
    }
}
