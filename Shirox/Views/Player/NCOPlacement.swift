import Foundation

enum NCOPlacementMode: Int, CaseIterable {
    case standard, random, dense, chaos
    var label: String {
        switch self {
        case .standard: return "標準"
        case .random: return "ランダム"
        case .dense: return "高密度"
        case .chaos: return "カオス"
        }
    }
}

struct NCOPlacementStyle: Equatable {
    var mode: NCOPlacementMode = .dense
    var randomness = 0.8
    var tolerance = 1.0
    var coverage = 1.0

    func area(_ height: Double, full: Bool) -> Double {
        height * (mode == .standard ? (full ? 1 : 0.84) : min(1,max(0,coverage)))
    }
}

// Keep the coordinates independent of the frame rate, the playback cursor and
// Swift's process-randomized hashValue. Identical bodies are independent posts.
struct NCOPlacement {
    private struct Footprint {
        let path: NCOTrajectory
        let y: Double
        let height: Double
    }
    private var lanes = NCOLanes()
    private var occupied: [Footprint] = []
    private var first = -1
    private var planned: [Double] = []

    mutating func reset(height: Double, pitch: Double) {
        lanes.reset(count:Int(height / max(1,pitch)))
        occupied.removeAll(keepingCapacity:true)
        first = -1
        planned.removeAll(keepingCapacity:true)
    }

    private static func unit(_ id: String) -> Double {
        var seed: UInt64 = 14695981039346656037
        for byte in id.utf8 { seed = (seed ^ UInt64(byte)) &* 1099511628211 }
        seed = (seed ^ (seed >> 30)) &* 0xbf58476d1ce4e5b9
        seed = (seed ^ (seed >> 27)) &* 0x94d049bb133111eb
        return Double((seed ^ (seed >> 31)) >> 11) / 9007199254740992.0
    }

    // Reconstruct one short cohort from the *timeline*, including expired or
    // skipped posts. A seek into a burst gives the same result as playing into it.
    // Split the widest free interval at a continuous, ID-dependent location.
    // Bounded cohorts avoid a quadratic pass over an entire archive.
    private mutating func plan(rows: [NCOComment], start: Int, style: NCOPlacementStyle) {
        first = start
        planned.removeAll(keepingCapacity:true)
        let end = min(start + 128, rows.firstIndex(atOrAfter:floor(rows[start].time) + 1))
        let phase = Self.unit(rows[start].id)
        let amount = max(0,min(1,style.randomness))
        var gaps: [[Double]] = [[0,1],[0,1],[0,1]]
        var counts = [0,0,0]
        for index in start..<end {
            let row = rows[index]
            let group = row.placement == .scroll ? 0 : row.placement == .top ? 1 : 2
            let n = counts[group]
            counts[group] += 1
            let u = Self.unit(row.id)
            let offset = phase + 0.6180339887498949 * Double(n)
            var fraction = offset - floor(offset)
            if style.mode == .dense {
                var widest = 0.0
                var slot = 1
                for i in 1..<gaps[group].count {
                    let length = gaps[group][i] - gaps[group][i - 1]
                    if length > widest { slot = i; widest = length }
                }
                let split = 0.5 + (u - 0.5) * (0.12 + 0.60 * amount)
                fraction = n == 0 ? phase : gaps[group][slot - 1] + widest * split
                if group != 0 && n == 0 { fraction = 0 }
                gaps[group].insert(fraction,at:slot)
            } else {
                // Rotate on a circle to keep the distribution uniform at intermediate settings.
                fraction += (u - 0.5) * amount
                fraction -= floor(fraction)
                if style.mode == .chaos { fraction = (fraction + u * 0.731).truncatingRemainder(dividingBy:1) }
            }
            if group == 1 { fraction *= 0.22 }
            if group == 2 { fraction = 1 - fraction * 0.22 }
            planned.append(fraction)
        }
    }

    mutating func y(index: Int, rows: [NCOComment], path: NCOTrajectory, height: Double,
                    screen: Double, area: Double, pitch: Double, overlap: Bool,
                    style: NCOPlacementStyle) -> Double? {
        guard area > 0, height > 0, height <= area, rows.indices.contains(index) else { return nil }
        let range = area - height
        if style.mode == .standard {
            let span = Int(ceil(height / pitch))
            guard let lane = lanes.place(path,screen:screen,span:span,overlap:overlap) else { return nil }
            return min(range,Double(lane) * pitch)
        }
        if first < 0 || index < first || index >= first + planned.count {
            let start = rows.firstIndex(atOrAfter:floor(rows[index].time))
            plan(rows:rows,start:start + ((index - start) / 128) * 128,style:style)
        }
        let coordinate = min(range,max(0,planned[index - first] * range))
        if style.mode == .chaos || style.tolerance >= 1 { return coordinate }
        // A tighter tolerance may omit a post, but cannot change its chosen height.
        occupied.removeAll { $0.path.start + $0.path.duration <= path.start }
        for previous in occupied {
            let shared = min(coordinate + height,previous.y + previous.height) - max(coordinate,previous.y)
            if shared > max(0,style.tolerance) * min(height,previous.height),
               !path.canFollow(previous.path,screen:screen) { return nil }
        }
        occupied.append(Footprint(path:path,y:coordinate,height:height))
        return coordinate
    }
}
