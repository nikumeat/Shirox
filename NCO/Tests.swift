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
        try await store.save(NCORecord(tracks: [NCOTrack(candidate: NCOCandidate(id: "so1", title: name), rows: rows, verified: true, fetched: rows.count)]), for: episode)
        let stored = await NCOStore(directory: dir).read(episode)
        let bytes = await store.bytes()
        precondition(stored?.comments == rows && bytes > 0)
        try await store.remove(episode)
        let after = await store.bytes()
        precondition(after == 0)
        let pop = NCOQuery(title: "ポプテピピック", episode: 1, subtitle: "出会い", duration: 1422)
        let official = NCOCandidate(id: "so32488250", title: "ポプテピピック　#1「出会い」", channel: true,
                                    seconds: 1422, channelID: 2635052, genre: "アニメ")
        let reaction = NCOCandidate(id: "sm33015025", title: "ポプテピピック 1話（クイーンネキ参入）外国人の反応【日本語字幕】",
                                    seconds: 1525, count: 749, genre: "アニメ")
        precondition(pop.choose([reaction]) == nil)
        precondition(pop.choose([reaction, official])?.id == official.id)
        for marker in ["#1", "#01", "＃０１", "第1話", "1話", "第一話", "ep.01", "Episode 1"] {
            var copy = official
            copy.title = "ポプテピピック \(marker) 出会い"
            precondition(pop.score(copy) != nil, marker)
        }
        for suffix in ["第2期 #1", "第1話 考察", "#01 外国人の反応", "第1話 MAD", "第1話〜第5話",
                       "第1話まとめ", "#1実況", "#1リアクション", "#1切り抜き", "第1話 比較", "第11話"] {
            var copy = official
            copy.title = "ポプテピピック " + suffix
            precondition(NCOQuery(title: pop.title, episode: 1).score(copy) == nil, suffix)
        }
        var wrong = official
        wrong.seconds += 16
        precondition(pop.score(wrong) == nil)
        wrong = official
        wrong.title = "ポプテピピック #1「別れ」"
        precondition(pop.score(wrong) == nil)
        wrong = official
        wrong.channelID = nil
        precondition(pop.score(wrong) == nil)
        var lanes = NCOLanes()
        lanes.reset(count: 1)
        precondition(lanes.place(first, screen: 600, span: 1, overlap: false) == 0)
        precondition(lanes.place(long, screen: 600, span: 1, overlap: false) == nil)
        precondition(lanes.place(long, screen: 600, span: 1, overlap: true) != nil)
        let program = "<ProgLookupResponse><ProgItems><ProgItem><PID>5</PID><TID>7</TID><Count>1</Count><ChID>19</ChID><StTime>2018-01-07 01:00:00</StTime><EdTime>2018-01-07 01:30:00</EdTime><STSubTitle>出会い</STSubTitle></ProgItem></ProgItems></ProgLookupResponse>"
        let shows = try NCOPrograms.parse(Data(program.utf8), id: "7", title: pop.title, target: pop)
        precondition(shows.first?.id == "jk9" && shows.first?.seconds == 1800)
        let archive = NCOTrack(candidate: shows[0], rows: rows, verified: true, fetched: rows.count)
        let sameText = NCOComment(id: "unique", time: rows[0].time, body: rows[0].body, user: "second", commands: [])
        let primary = NCOTrack(candidate: official, rows: [rows[0], sameText], verified: true, fetched: 2)
        let mix = NCORecord.combine([primary, archive], limit: 10)
        precondition(mix.flatMap(\.rows).count == 3)
        precondition(NCORecord.combine([primary, archive], limit: 2).flatMap(\.rows).count == 2)
        let sample = [rows[0], sameText, rows[1]].sampling(2)
        precondition(sample == rows && rows.sampling(0).isEmpty)
        var unchecked = archive
        unchecked.verified = false
        precondition(NCORecord.combine([primary, unchecked], limit: 10).count == 1)
        let legacy = #"{"candidate":{"id":"sm33015025","title":"ポプテピピック 1話 外国人の反応","channel":false,"seconds":1525,"count":749,"source":"ニコニコ動画"},"saved":1234,"comments":[]}"#
        let migrated = try JSONDecoder().decode(NCORecord.self, from: Data(legacy.utf8))
        precondition(migrated.legacy && !migrated.tracks[0].verified)
        let linked = NCOCandidate(id: "so32535121", title: "ポプテピピック　#1　出会い", channel: true,
                                  seconds: 1420, channelID: 2632720, genre: "アニメ")
        let remix = NCOCandidate(id: "so39443625", title: "ポプテピピック 再放送(リミックス版)　#1「出会い」",
                                 channel: true, seconds: 1420, channelID: 2635052, genre: "アニメ")
        precondition(pop.companion(linked, of: official, editions: false))
        precondition(!pop.companion(remix, of: official, editions: false))
        precondition(pop.companion(remix, of: official, editions: true))
        let alternate = NCOCandidate(id: "so39443710", title: "ポプテピピック 再放送(リミックス版)　#1　出会い",
                                     channel: true, seconds: 1420, channelID: 2632720, genre: "アニメ")
        precondition(!pop.companion(alternate, of: official, editions: false))
        precondition(pop.companion(alternate, of: official, editions: true))
        precondition(pop.choose([remix, alternate]) == nil)
        precondition(!pop.companion(reaction, of: official, editions: true))
        var invalid = linked
        invalid.seconds -= 5
        precondition(!pop.companion(invalid, of: official, editions: true))
        invalid = linked
        invalid.channelID = 1
        precondition(!pop.companion(invalid, of: official, editions: true))
        let loose = NCOQuery(title: pop.title, episode: 1)
        invalid = linked
        invalid.title = "ポプテピピック #01「別れ」"
        precondition(!loose.companion(invalid, of: official, editions: true))
        var secondVideo = archive
        secondVideo.candidate = linked
        precondition(primary.id != secondVideo.id && primary.offsetKey(episode) != secondVideo.offsetKey(episode))
        var next = primary
        next.rows = [rows[1], sameText]
        let kept = NCORecord.accumulate([next, secondVideo], keeping: [primary], limit: 10)
        let update = NCORecord(tracks: kept, reports: ["nicolog"])
        precondition(update.count == 3 && update.added == 1 && Set(update.comments.map(\.id)).count == 3)
        let decoded = try JSONDecoder().decode(NCORecord.self, from: JSONEncoder().encode(update))
        precondition(decoded.reports == ["nicolog"] && !decoded.needsUpgrade)
        let repeatUpdate = NCORecord.accumulate([next], keeping: kept, limit: 1)
        precondition(repeatUpdate.count == 2 && repeatUpdate.flatMap(\.rows).count == 3)
        precondition(repeatUpdate.allSatisfy { $0.added == 0 })
        let limited = NCORecord.accumulate([next], keeping: [primary], limit: 2)
        precondition(limited[0].rows == primary.rows && limited[0].added == 0)
        secondVideo.inactive = true
        precondition(NCORecord(tracks: [primary, secondVideo]).timeline(episode, easy: true).count == 2)
        let v2 = NCORecord(tracks: [primary])
        precondition(v2.needsUpgrade)
        do {
            _ = try NCOClient.json(Data(#"{"meta":{"status":400,"errorCode":"UNTRUSTED"}} "#.utf8))
            fatalError("API failure accepted")
        } catch NCOError.service(let code) { precondition(!code.contains("UNTRUSTED")) }
        print("NCOverlay tests passed")
    }
}
