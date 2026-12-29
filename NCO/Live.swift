import Foundation

@main
struct Live {
    static func main() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = NCOStore(directory: dir)
        var failures = 0
        for source in NCOSource.allCases where source != .broadcast {
            do {
                let candidate: NCOCandidate
                if source == .live {
                    candidate = NCOCandidate(id: "jk1", title: "NHK", seconds: 1800, source: .live, start: 1743418800)
                } else {
                    candidate = try await NCOClient.automatic("葬送のフリーレン 第2期", episode: source == .video ? 31 : 1, source: source)
                }
                print(candidate.title)
                let ep = NCOEpisode(title: candidate.title, number: 1, aniListID: nil)
                let record = try await store.refresh(ep, source: source, selection: candidate)
                let rows = record.comments
                print(source.rawValue, rows.count, rows.first!.time, rows.last!.time)
                precondition(rows.count == Set(rows.map(\.id)).count)
                if source == .video {
                    let refreshed = try await store.refresh(ep, source: source, latest: true)
                    let ids = Set(refreshed.comments.map(\.id))
                    precondition(Set(rows.map(\.id)).isSubset(of: ids))
                    precondition(ids.count == refreshed.comments.count)
                }
                // The next initialization has no memory cache. A failed update must keep the disk copy.
                let reopened = NCOStore(directory: dir)
                let before = await reopened.read(ep)
                let wrong = NCOCandidate(id: "invalid", title: "")
                do {
                    _ = try await reopened.refresh(ep, source: .video, selection: wrong)
                    fatalError("invalid candidate accepted")
                } catch NCOError.invalid {}
                let restored = await reopened.read(ep)
                precondition(restored != nil && restored?.comments == before?.comments)
                try await reopened.remove(ep)
                let after = await reopened.bytes(ep)
                precondition(after == 0)
            } catch {
                print(source.rawValue, error)
                failures += 1
            }
        }
        if failures > 0 { exit(1) }
    }
}
