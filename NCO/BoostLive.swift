import Foundation

@main struct BoostLive {
    static func main() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = NCOStore(directory:temp)
        defer { try? FileManager.default.removeItem(at:temp) }
        let ep = NCOEpisode(title:"ポプテピピック",number:1,aniListID:nil,subtitle:"出会い",duration:1422)
        let opts = NCOFetchOptions(limit:0,easy:true,mix:true,editions:true,boost:true)
        let record = try await store.refresh(ep,source:.video,options:opts)
        precondition(record.candidate.id == "so32488250")
        for track in record.tracks {
            print(track.candidate.id,"counter",track.candidate.count,"saved",track.rows.count,
                  "easy",track.rows.filter { $0.id.hasPrefix("nv:easy:") }.count)
        }
        let state = await store.state(ep)
        print("history",state.pages,state.added,state.message)
        let output = try await store.exportFile(ep)
        defer { try? FileManager.default.removeItem(at:output) }
        let json = try Data(contentsOf:output)
        let backup = try NCOArchive(temp.appendingPathComponent("clone.sqlite"))
        let (read,n) = try backup.loadJSON(json,source:"JSON",excluding:[])
        let (_,duplicate) = try backup.loadJSON(json,source:"JSON",excluding:[])
        print("exported",read,"imported",n,"repeat",duplicate)
        precondition(n == record.count + state.added && duplicate == 0)
        let window = try backup.window(time:100, shifts:[:],easy:true)
        print("window",window.count)
        precondition(window.count == record.comments.filter { (76...138).contains($0.time) }.count)
        if let path = CommandLine.arguments.dropFirst().first {
            try json.write(to: URL(fileURLWithPath:path))
        }
    }
}
