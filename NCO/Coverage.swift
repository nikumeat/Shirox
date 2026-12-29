import Foundation

// Only real public API responses. Print counts, never HTTP bodies or comment content.
@main struct Coverage {
    static func main() async {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = NCOStore(directory: dir)
        let episode = NCOEpisode(title: "ポプテピピック", number: 1, aniListID: nil, subtitle: "出会い", duration: 1422)
        do {
            var prior = Set<String>()
            for options in [NCOFetchOptions(easy: false), NCOFetchOptions(mix: true),
                            NCOFetchOptions(mix: true, editions: true), NCOFetchOptions(mix: true, editions: true)] {
                let record = try await store.refresh(episode, source: .video, latest: true, options: options)
                guard record.candidate.id == "so32488250" else { throw NCOError.noMatch }
                print("easy", options.easy, "mix", options.mix, "rebroadcast", options.editions)
                for track in record.tracks {
                    let easy = track.rows.filter { $0.id.hasPrefix("nv:easy:") }.count
                    print(track.candidate.id, "counter", track.candidate.count, "received", track.fetched,
                          "new", track.added ?? 0, "normal", track.rows.count - easy, "easy", easy,
                          "stored", track.rows.count, track.notice ?? "")
                }
                for report in record.reports { print(report) }
                let reopened = await NCOStore(directory: dir).read(episode)
                let rows = record.timeline(episode, easy: true)
                let ids = Set(rows.map(\.id))
                precondition(ids.count == rows.count && ids.count == reopened?.count)
                precondition(prior.isSubset(of: ids) && ids.subtracting(prior).count == record.added)
                precondition(!record.tracks.contains { $0.candidate.id == "sm33015025" })
                print("without easy", record.timeline(episode, easy: false).count)
                print("stored", ids.count, "added", record.added, "before end", rows.filter { $0.time < 1422 }.count)
                prior = ids
            }
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
