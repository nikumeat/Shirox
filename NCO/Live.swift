import Foundation

@main
struct Live {
    static func main() async {
        var failures = 0
        for source in NCOSource.allCases {
            do {
                let candidate: NCOCandidate
                if source == .live {
                    candidate = NCOCandidate(id: "jk1", title: "NHK", seconds: 1800, source: .live, start: 1743418800)
                } else {
                    candidate = try await NCOClient.automatic("葬送のフリーレン 第2期", episode: source == .video ? 31 : 1, source: source)
                }
                print(candidate.title)
                let rows = try await NCOClient.fetch(candidate)
                print(source.rawValue, rows.count, rows.first!.time, rows.last!.time)
                precondition(rows.count == Set(rows.map(\.id)).count)
            } catch {
                print(source.rawValue, error)
                failures += 1
            }
        }
        if failures > 0 { exit(1) }
    }
}
