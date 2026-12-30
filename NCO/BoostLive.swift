import Foundation

@main struct BoostLive {
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

        defer { try? FileManager.default.removeItem(at:temp) }
        let ep = NCOEpisode(title:"生徒会にも穴はある！",number:12,aniListID:nil,subtitle:"おかえり！",duration:1420)
        for mix in [false,true] {
            let store = NCOStore(directory:temp.appendingPathComponent(String(mix)))
            let opts = NCOFetchOptions(limit:0,easy:true,mix:mix,boost:true,multiplier:5)
            print("mix",mix)
            let record = try await store.refresh(ep,source:.video,options:opts)
            precondition(record.candidate.id == "so47212523")
            if mix { precondition(record.tracks.contains { $0.candidate.id == "so47212706" }) }
            for track in record.tracks {
                print(track.candidate.id,"counter",track.candidate.count,"saved",track.rows.count,
                      "easy",track.rows.filter { $0.id.hasPrefix("nv:easy:") }.count)
            }
            let state = await store.state(ep)
            print("history",state.pages,state.added,state.message)
            print("reports",record.reports,"normal",state.normal,"target",state.target,"actual",state.total)
            let output = try await store.exportFile(ep)
            defer { try? FileManager.default.removeItem(at:output) }
            let json = try Data(contentsOf:output)
            let backup = try NCOArchive(temp.appendingPathComponent("clone-" + String(mix) + ".sqlite"))
            let (read,n) = try backup.loadJSON(json,source:"JSON",excluding:[])
            let (_,duplicate) = try backup.loadJSON(json,source:"JSON",excluding:[])
            print("exported",read,"imported",n,"repeat",duplicate)
            precondition(n == record.count + state.added && duplicate == 0)
            let window = try backup.window(time:100, shifts:[:],easy:true)
            print("window",window.count)
            precondition(window.count == record.comments.filter { (76...138).contains($0.time) }.count)
            if mix, let path = CommandLine.arguments.dropFirst().first {
                try json.write(to: URL(fileURLWithPath:path))
            }
        }
    }
}
