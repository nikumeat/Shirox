import Foundation

@main
struct Tests {
    static func main() async throws {
        let name = "テスト！"
        for title in ["テスト! 第０１話", "テスト！ #1", "テスト！ 1話（29話）上映会.xml"] {
            precondition(NCOCandidate(id: "", title: title).matches(title: name, episode: 1))
        }
        for title in ["テスト！第11話", "テスト！#10", "テスト！第2期 第1話", "別のテスト！第1話"] {
            precondition(!NCOCandidate(id: "", title: title).matches(title: name, episode: 1))
        }
        let xml = #"<packet><chat thread="7" no="1" user_id="u" vpos="200" mail="red ue">ABC</chat><chat thread="7" no="2" vpos="100">雪</chat><chat deleted="1" thread="7" no="3" vpos="50">del</chat></packet>"#
        let parsed = try NCOXML.parse(Data(xml.utf8))
        let rows = NCOComment.normalized(parsed + parsed)
        precondition(rows.count == 2 && rows[0].time == 1 && rows[1].commands == ["red","ue"])
        precondition(rows.filtered(words: "abc", users: "").count == 1)
        precondition(rows.filtered(words: "雪", users: "u").isEmpty)
        precondition(rows.firstIndex(atOrAfter: 1.1) == 1 && rows.firstIndex(atOrAfter: 3) == 2)
        let video = #"{"data":{"threads":[{"id":"1","fork":"main","comments":[{"id":"a","vposMs":301,"body":"ok","userId":"u","commands":["shita"]}]}]}}"#
        let comments = try NCOClient.videoRows(Data(video.utf8))
        precondition(comments.first?.time == 0.301)
        let first = NCOTrajectory(start: 0, duration: 5, width: 100, placement: .scroll)
        let second = NCOTrajectory(start: 1, duration: 5, width: 100, placement: .scroll)
        let long = NCOTrajectory(start: 1, duration: 5, width: 800, placement: .scroll)
        precondition(!long.canFollow(first, screen: 600) && second.canFollow(first, screen: 600))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let episode = NCOEpisode(title: name, number: 1, aniListID: 42)
        let store = NCOStore(directory: dir)
        try await store.save(NCORecord(candidate: NCOCandidate(id: "so1", title: name), saved: Date(), comments: rows), for: episode)
        let stored = await NCOStore(directory: dir).read(episode)
        let bytes = await store.bytes()
        precondition(stored?.comments == rows && bytes > 0)
        try await store.remove(episode)
        let after = await store.bytes()
        precondition(after == 0)
        print("NCOverlay tests passed")
    }
}
