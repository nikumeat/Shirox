import Foundation

// Reproducible admission simulation, not an FPS measurement. The Linux test uses
// em widths for both versions because it does not have the iOS system fonts.
struct Admission {
    let limit: Int
    let old: Bool
    let overlap: Bool
    let seconds: Int

    func report(_ rows: [NCOComment]) {
        let width = 390.0 * 16 / 9
        let font = 390.0 / 16
        let pitch = old ? ceil(font * 1.75) + 6 : ceil(font * 1.65) + (overlap ? 0 : 3)
        let count = Int(390 * (overlap ? 1 : 0.84) / pitch)
        var active: [(Int, NCOTrajectory)] = []
        var admitted = 0, peak = 0, cursor = 0, peakFrame = 0
        var lanes = NCOLanes()
        lanes.reset(count: count)
        for frame in 0..<(seconds * 30) {
            let now = Double(frame) / 30
            active.removeAll { $0.1.start + $0.1.duration <= now }
            let end = rows.firstIndex(atOrAfter: now.nextUp)
            cursor = max(cursor, end - max(limit, 100))
            var budget = old ? 100 : 48
            while cursor < end && active.count < limit && budget > 0 {
                let row = rows[cursor]
                cursor += 1
                let position = row.placement
                let life = position == .scroll ? 5.0 : old ? 3.5 : 3.0
                if row.time + life <= now { continue }
                budget -= 1
                let scale = row.commands.contains("big") ? 1.3 : row.commands.contains("small") ? 0.76 : 1.0
                let text = old ? row.body.replacingOccurrences(of: "\n", with: " ") : row.body
                let lines = text.components(separatedBy: .newlines)
                let ems = lines.map { line in line.reduce(0.0) { $0 + ($1.isASCII ? 0.55 : 1) } }.max() ?? 1
                let w = min(width * (position == .scroll ? 2 : 1), ems * font * scale + (old ? 4 : 6))
                let path = NCOTrajectory(start: row.time, duration: life, width: w, placement: position)
                let lane: Int?
                if old {
                    lane = (0..<count).map { position == .bottom ? count - 1 - $0 : $0 }.first { index in
                        active.allSatisfy { $0.0 != index || path.canFollow($0.1, screen: width) }
                    }
                } else {
                    let span = Int(ceil((font * scale * 1.2 * Double(lines.count) + 4) / pitch))
                    lane = lanes.place(path, screen: width, span: span, overlap: overlap)
                }
                if let lane {
                    active.append((lane, path))
                    admitted += 1
                }
            }
            if active.count >= limit { cursor = end }
            if active.count > peak { peak = active.count; peakFrame = frame }
        }
        print("cap", limit, "stored", rows.count, "in range", rows.firstIndex(atOrAfter: Double(seconds)),
              "admitted", admitted, "peak", peak, "at", Double(peakFrame) / 30)
    }
}

@main struct Compare {
    static func main() async throws {
        let name = "ポプテピピック"
        let before = try await NCOClient.search("\(name) 1話", source: .video)
        // Reproduce v1's first successful query. The specific case under test starts with 1話.
        let matched = before.filter { NCOCandidate.fold($0.title).hasPrefix(name + "1話") }
        guard let wrong = matched.first(where: { $0.channel }) ?? matched.first else { throw NCOError.noMatch }
        let old = try await NCOClient.fetch(wrong, options: NCOFetchOptions(easy: false))
        print("old selection", wrong.id, old.rows.count)
        Admission(limit: 32, old: true, overlap: false, seconds: 1422).report(old.rows)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let episode = NCOEpisode(title: name, number: 1, aniListID: nil)
        let store = NCOStore(directory: root)
        // Reproduce the v1 cache, then use the production migration code.
        struct Legacy: Encodable { let candidate: NCOCandidate; let saved: Date; let comments: [NCOComment] }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(Legacy(candidate: wrong, saved: Date(), comments: old.rows))
            .write(to: root.appendingPathComponent(episode.key + ".json"))
        let beforeRecord = await store.read(episode)
        precondition(beforeRecord?.legacy == true)
        let fresh = try await store.refresh(episode, source: .video, options: NCOFetchOptions(limit: 0))
        let reopened = await NCOStore(directory: root).read(episode)
        precondition(reopened?.count == fresh.count && reopened?.candidate.id == "so32488250")
        let rows = fresh.timeline(episode, easy: true)
        let noEasy = fresh.timeline(episode, easy: false)
        precondition(Set(rows.map(\.id)).isDisjoint(with: Set(old.rows.map(\.id))))
        print("new selection", fresh.candidate.title, fresh.candidate.id, "stored", fresh.count,
              "normal", noEasy.count, "easy", fresh.count - noEasy.count, fresh.tracks.first?.notice ?? "")
        for limit in [50, 150, 300, 500, 1000] {
            Admission(limit: limit, old: false, overlap: limit >= 150, seconds: 1422).report(rows)
        }
        print("same source with old layout")
        Admission(limit: 32, old: true, overlap: false, seconds: 1422).report(rows)
    }
}
