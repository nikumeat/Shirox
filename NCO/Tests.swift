import Foundation

@main
struct Tests {
    static func main() async throws {
        testV5Policies()
        testV6Placement()
        testV8Policy()
        testV9Control()
        testV10Foreground()
        testV10Meter()
        testV7Ranges()
        #if os(macOS)
        await testV7Library()
        await testV8Stream()
        await testV9Admission()
        #endif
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
        // Archive transactions and JSON interchange. Use tiny fixtures for invariants only.
        let dbURL = dir.appendingPathComponent("history.sqlite")
        let db = try NCOArchive(dbURL)
        let rawJSON = #"[{"fork":"comment-zouryou","comments":[{"id":"101","body":"A\"B","userId":"a","vposMs":1210,"commands":["ue","red"]},{"id":"102","body":"A\"B","userId":"b","vposMs":1210}]},{"comments":[{"id":"103","body":"C","vposMs":1250}],"fork":"owner"}]"#
        let (read, saved) = try db.loadJSON(Data(rawJSON.utf8),source:"JSON",excluding:["101"])
        precondition(read == 3 && saved == 2)
        let (_, again) = try db.loadJSON(Data(rawJSON.utf8),source:"JSON",excluding:["101"])
        precondition(again == 0)
        let window = try db.window(time:1,shifts:[:],easy:true)
        precondition(window.count == 2 && window[1].id == "nv:owner:103")
        let broken = #"[{"id":"104","body":"X","vposMs":9},{"commands":["ue"]}]"#
        do {
            _ = try db.loadJSON(Data(broken.utf8),source:"JSON",excluding:[])
            fatalError("invalid import accepted")
        } catch {}
        let clean = try NCOArchive(dbURL).info()
        precondition(clean.total == 2)
        let target = NCOThread(["id":"123","fork":"main"])!
        let pageData = #"{"data":{"threads":[{"id":"123","fork":"main","comments":[{"id":"105","no":90,"body":"A","userId":"u","vposMs":1200,"postedAt":"2023-01-01T00:00:00+09:00"},{"id":"106","no":91,"body":"A","userId":"w","vposMs":1200,"postedAt":"2023-01-01T01:00:00+09:00"}]}]}}"#
        let historyPage = try NCOHistoryPage(Data(pageData.utf8),target:target,when:1800000000)
        precondition(historyPage.next == 1672498800)
        for quota in [1,10] {
            let n = try db.append(source:"so1",excluding:[],limit:quota,checkpoint:("123",1800000000,historyPage.next)) { emit in
                for post in historyPage.posts { try emit(post) }
            }
            let resume = try NCOArchive(dbURL).cursor("123")
            let completed = try NCOArchive(dbURL).pages("123")
            precondition(completed == (quota == 1 ? 0 : 1))
            precondition(n == 1 && resume == (quota == 1 ? 1800000000 : historyPage.next))
        }
        let exported = dir.appendingPathComponent("comments.json")
        let total = try db.export(exported,base:[],sources:["so1"])
        let dest = try NCOArchive(dir.appendingPathComponent("restored.sqlite"))
        let (_, restored) = try dest.loadJSON(Data(contentsOf:exported),source:"JSON",excluding:[])
        precondition(total == 4 && restored == total)
        let (_, v1Rows) = try dest.loadJSON(Data(pageData.utf8),source:"JSON",excluding:[])
        precondition(v1Rows == 0)
        let plain = #"[{"id":"107","vposMs":20,"body":"AB"}]"#
        let (_, simple) = try dest.loadJSON(Data(plain.utf8),source:"JSON",excluding:[])
        precondition(simple == 1)
        print("NCOverlay tests passed")
    }
}

private func testV5Policies() {
    for host in ["appleid.apple.com","idmsa.apple.com","account.apple.com","account.nicovideo.jp"] {
        let url = URL(string:"https://" + host + "/auth")
        precondition(NCOLoginPolicy.allows(url,interactive:true))
        precondition(!NCOLoginPolicy.allows(url,interactive:false))
    }
    precondition(NCOLoginPolicy.allows(URL(string:"https://www.nicovideo.jp/"),interactive:false))
    for value in ["http://appleid.apple.com","https://appleid.apple.com.example.org",
                  "https://www.nicovideo.jp:9443","https://example.org@account.nicovideo.jp",
                  "file:///tmp","javascript:void(0)","https://other.apple.com"] {
        precondition(!NCOLoginPolicy.allows(URL(string:value),interactive:true))
    }
    let q = NCOQuery(title:"生徒会にも穴はある！",episode:12,subtitle:"おかえり！",duration:1420)
    let first = NCOCandidate(id:"so47212523",title:"生徒会にも穴はある！ 第12話「おかえり！」",
        channel:true,seconds:1420,channelID:2650267,genre:"アニメ")
    var tv = NCOCandidate(id:"so47212706",title:"生徒会にも穴はある！【TV放送版】　第12話　「おかえり！」",
        channel:true,seconds:1420,channelID:2632720,genre:"アニメ")
    precondition(q.choose([tv,first])?.id == first.id)
    precondition(q.companion(tv,of:first,editions:false))
    tv.seconds = 1426
    precondition(!q.companion(tv,of:first,editions:false))
    tv.seconds = 1420
    tv.title += " 外国人の反応"
    precondition(!q.companion(tv,of:first,editions:true))
    precondition([59,60,299,300,599,600,1420].map { NCOLoadPlan.unit(seconds:$0) } == [100,250,250,500,500,1000,1000])
    for n in NCOLoadPlan.multipliers + [37] {
        precondition(NCOLoadPlan.estimate(seconds:[1420,1420],multiplier:n) == 2000*n)
        precondition(NCOFetchOptions(limit:1000,multiplier:n).requested == Int.max)
    }
    let progress = NCOProgress(total:18000,target:10000,normal:4000,multiplier:5,videoTotal:5000)
    precondition(progress.achieved == 1.25 && progress.percent == 50)
    precondition(NCOProgress().achieved == nil && NCOProgress().percent == nil)
    precondition(NCODisplayPolicy.fps(0,maximum:120) == 120)
    precondition(NCODisplayPolicy.fps(90,maximum:120) == 90)
    precondition(NCODisplayPolicy.fps(120,maximum:60) == 60)
    precondition(NCODisplayPolicy.scale(3,display:2,native:3) == 3)
    precondition(NCODisplayPolicy.scale(2,display:3,native:2.6) == 3)
    var clock = NCOPlaybackClock()
    var last = -1.0
    for i in 0...240 {
        let now = Double(i)/120
        let t = clock.sample(media:Double(i/5)/24,now:now,rate:1,playing:true)
        precondition(t > last && abs(t-now) < 0.01)
        last = t
    }
    precondition(clock.sample(media:2,now:2.02,rate:0,playing:false) == 2)
    precondition(clock.sample(media:2,now:5,rate:0,playing:false) == 2)
    precondition(clock.sample(media:2,now:5.1,rate:2,playing:true) == 2)
    precondition(abs(clock.sample(media:2,now:5.12,rate:2,playing:true) - 2.04) < 0.0001)
    precondition(clock.sample(media:76,now:5.15,rate:2,playing:true) == 76 && clock.jumped)
    precondition(clock.sample(media:3,now:5.16,rate:2,playing:true) == 3 && clock.jumped)
    for i in 1...120 {
        let t = clock.sample(media:3,now:5.16+Double(i)/120,rate:2,playing:true)
        precondition(t <= 3.51)
    }
}

private func testV6Placement() {
    // Geometry only. These empty test records never enter a store or the application.
    let rows = (0..<1000).map { NCOComment(id:"geometry-\($0)",time:1 + Double($0)/2000,
                                         body:"",user:"",commands:[]) }
    func positions(_ style: NCOPlacementStyle, _ range: Range<Int>, _ height: Double = 24,
                   _ kind: NCOPosition = .scroll) -> [Double] {
        var plan = NCOPlacement()
        let area = style.area(540,full:true)
        plan.reset(height:area,pitch:37)
        return range.compactMap { i in
            let path = NCOTrajectory(start:rows[i].time,duration:5,width:160,placement:kind)
            return plan.y(index:i,rows:rows,path:path,height:height,screen:960,area:area,
                          pitch:37,overlap:true,style:style)
        }
    }
    for mode in [NCOPlacementMode.random,.dense,.chaos] {
        let style = NCOPlacementStyle(mode:mode)
        let y = positions(style,0..<1000)
        precondition(positions(style,457..<1000) == Array(y.dropFirst(457)))
        for n in [300,311,500,1000] {
            let selected = Array(y.prefix(n))
            precondition(selected.count == n && selected.allSatisfy { (0...516).contains($0) })
            precondition(Set(selected).count == n)
            precondition(selected.min()! < 24 && selected.max()! > 492)
            let sorted = selected.sorted()
            let gap = zip(sorted,sorted.dropFirst()).map { $1 - $0 }.max()!
            if mode == .dense { precondition(gap < 24) }
            print("placement",mode,n,"unique",Set(selected).count,"max center gap",Int(ceil(gap)))
        }
        precondition(positions(style,0..<1000,541).isEmpty)
    }
    let fixed = positions(NCOPlacementStyle(mode:.standard),0..<100)
    precondition(fixed.count == 100 && Set(fixed).count < 20)
    precondition(positions(NCOPlacementStyle(coverage:0),0..<1).isEmpty)
    precondition(positions(NCOPlacementStyle(coverage:0.5),0..<100).max()! <= 246)
    let blocked = positions(NCOPlacementStyle(tolerance:0),0..<100)
    precondition(blocked.count < 24)
    for i in blocked.indices {
        for j in 0..<i { precondition(abs(blocked[i] - blocked[j]) >= 24) }
    }
    let path = NCOTrajectory(start:1,duration:5,width:100,placement:.scroll)
    precondition(path.x(at:2,screen:960) < path.x(at:1,screen:960))
    for cmd in ["ue","shita"] {
        let post = NCOComment(id:cmd,time:0,body:"",user:"",commands:[cmd])
        var place = NCOPlacement()
        let stationary = NCOTrajectory(start:0,duration:3,width:100,placement:post.placement)
        let y = place.y(index:0,rows:[post],path:stationary,height:24,screen:960,area:540,
                        pitch:33,overlap:true,style:NCOPlacementStyle())
        precondition(y == (cmd == "ue" ? 0 : 516))
        precondition(stationary.x(at:0,screen:960) == stationary.x(at:2,screen:960))
    }
    for rate in [30,60,120] {
        var clock = NCOPlaybackClock()
        for tick in 0...rate * 10 {
            let time = Double(tick)/Double(rate)
            let media = floor(time * 1.75 * 24 + 1e-9)/24
            let output = clock.sample(media:media,now:time,rate:1.75,playing:true)
            precondition(abs(output - time * 1.75) < 0.05)
        }
        precondition(clock.sample(media:300,now:10.1,rate:1.75,playing:true) == 300 && clock.jumped)
        precondition(clock.sample(media:300,now:10.2,rate:0,playing:false) == 300)
        precondition(clock.sample(media:7,now:10.5,rate:1.75,playing:true) == 7 && clock.jumped)
    }
}

private func testV7Ranges() {
    for mode in NCOPlacementMode.allCases where mode != .pc {
        for cmd in ["ue","shita"] {
            var layout = NCOPlacement()
            layout.reset(height:500,pitch:25)
            let rows = (0..<50).map { NCOComment(id:String($0),time:1,body:"配置",user:"",commands:[cmd]) }
            let path = NCOTrajectory(start:1,duration:3,width:80,placement:rows[0].placement)
            var style = NCOPlacementStyle(mode:mode,upper:0,lower:0,fixedOverlap:false)
            func place(_ index:Int) -> Double? {
                layout.y(index:index,rows:rows,path:path,height:25,screen:800,area:500,pitch:25,overlap:true,style:style)
            }
            precondition(place(0) == nil)
            style.upper = 0.8
            style.lower = 0.8
            let y = rows.indices.compactMap { place($0) }.sorted()
            precondition(!y.isEmpty && y.count < rows.count)
            precondition(y.allSatisfy { cmd == "ue" ? $0 <= 375 : $0 >= 100 })
            for (a,b) in zip(y,y.dropFirst()) { precondition(b-a >= 24.999) }
        }
    }
}

#if os(macOS)
private func testV7Library() async {
    let planner = NCOPCPlanner(directory:URL(fileURLWithPath:"Shirox/Resources",isDirectory:true))
    // Layout fixtures only. Never saved as posts or included in the application.
    let options = NCOPCOptions()
    var rows: [NCOComment] = []
    for command in ["ue","shita"] {
        for i in 0..<12 {
            rows.append(NCOComment(id:"\(command)\(i)",time:5,body:"配置試験 \(i)",user:"",commands:[command,"red"]))
        }
    }
    rows.append(NCOComment(id:"wide",time:5,body:"日本語\n複数行",user:"",commands:["full","big"]))
    guard let plan = await planner.plan(rows,options) else { fatalError("JavaScriptCore layout failed") }
    precondition(plan.sprites.count == rows.count)
    let top = plan.sprites.filter { $0.index < 12 }
    let bottom = plan.sprites.filter { $0.index >= 12 && $0.index < 24 }
    precondition(top.contains { $0.y > 540 } && bottom.contains { $0.y < 540 })
    precondition(top[0].y == 0 && abs(bottom[0].y + bottom[0].height - 1080) < 0.01)
    precondition(top[0].position(tick:799,speed:1,mask:0) != nil)
    precondition(top[0].position(tick:800,speed:1,mask:0) == nil)
    let wide = plan.sprites.first { $0.index == 24 }!
    precondition(wide.dx < 0 && wide.runs.count == 2)
    precondition(NCOPCPaint.image(wide,options,1) != nil)
    precondition(NCOPCPaint.image(top[0],options,0.5) != nil)
    print("v7 JavaScriptCore/CoreText 25 fixtures passed")
}
#endif
