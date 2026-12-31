import Foundation

// Optimized macOS tests otherwise print only "illegal instruction" on a trap.
private func verifyStream(_ condition: Bool, file: StaticString = #fileID, line: UInt = #line) {
    if !condition {
        FileHandle.standardError.write(Data("stream check failed at \(file):\(line)\n".utf8))
        fatalError("stream check failed", file:file, line:line)
    }
}

func testV8Policy() {
    let mb = NCOMemory.mib
    var memory = NCOMemory(available:2_000*mb,footprint:500*mb,ram:16_384*mb)
    let full = memory.budget(mode:5,custom:10000,used:0,pip:false,warming:false,warning:false)
    verifyStream(full == 512*mb)
    memory.available = 120*mb
    verifyStream(memory.budget(mode:5,custom:500,used:0,pip:false,warming:false,warning:false) <= 8*mb)
    memory.available = 2_000*mb
    verifyStream(memory.budget(mode:4,custom:128,used:0,pip:false,warming:false,warning:true) <= 24*mb)
    for policy in 0...4 {
        var control = NCOLoadControl()
        func run(_ interval: Double, _ count: Int, _ thermal: Int) {
            for _ in 0..<count {
                let prior = control.admission(500,policy:policy)
                control.sample(interval:interval,hz:120,thermal:thermal,policy:policy,playing:true)
                let change = abs(control.admission(500,policy:policy)-prior)
                verifyStream(change<=35)
            }
        }
        run(0.05,1,0)
        run(1/120,300,0)
        verifyStream(control.admission(500,policy:policy)==500)
        run(1/60,1200,2)
        let reduced = control.admission(500,policy:policy)
        verifyStream(policy == 4 ? reduced == 500 : reduced < 500)
        run(1/120,3600,0)
        verifyStream(control.admission(500,policy:policy)==500)
    }
    for rate in [1.0,1.5,1.75,2.0] {
        var center = 0.0
        var changes: [Double] = []
        for q in 1...Int(125*4/rate) {
            let t = Double(q)*rate/4
            if NCOFeed.needsWindow(t,center) { changes.append(t); center=t }
        }
        verifyStream(changes.count==5)
        if rate==1.75 { verifyStream(changes[0]==24.0625) }
        print("v8 window trace",rate,changes)
    }
    var meter = NCOFrameMeter(), stats = NCOStats()
    for i in 0...130 {
        meter.recordRender(0.7)
        _ = meter.update(10+Double(i)/120,target:120,stats:&stats)
    }
    verifyStream(abs((stats.fps ?? 0)-120)<0.001 && stats.missed==0)
    print("v8 policy, clock and memory tests passed")
}

#if os(macOS) || NCO_REPLAY
@MainActor
func testV8Stream() async {
    // Artificial layout and stress fixtures only. No network or archived posts.
    var style = NCOAppearance(scale:1,speed:1,limit:1000,delay:0,filled:true,overlap:true,full:true,
                              spacing:0,adaptive:true,quality:3,fps:120,showFPS:true,font:0,weight:2,
                              outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),monitor:3)
    let size = CGSize(width:640,height:360)
    let clock = ProcessInfo.processInfo
    var scene = NCOPCScene()
    var rendered: [String] = []
    func draw(_ time: Double, cap: Int = 1000) {
        rendered.removeAll(keepingCapacity:true)
        scene.render(at:time,size:size,style:style,resolution:2,cap:cap,opacity:1,
                     rate:1.75,pressure:0) { id,_ in rendered.append(id) }
    }
    func settle(_ t: Double) async {
        for _ in 0..<1000 {
            draw(t)
            if scene.isIdle && scene.stats.late == 0 { return }
            try? await Task.sleep(nanoseconds:5_000_000)
        }
        fatalError("render queue did not drain")
    }
    let posts = (0..<280).map { i in
        NCOComment(id:"fixture-\(i)",time:Double(i)/2,body:"境界\(i)",user:"",commands:[])
    }
    func feed(_ t: Double) -> NCOFeed {
        NCOFeed(rows:posts.filter{$0.time>=t-40 && $0.time<t+72},total:posts.count,center:t,upper:t+72)
    }
    scene.update(feed(0))
    await settle(1)
    var tested = 0
    for edge in stride(from:8,through:120,by:8) {
        let time = Double(edge)
        await settle(time-0.02)
        verifyStream(!rendered.isEmpty)
        let startIDs = Set(rendered)
        draw(time)
        verifyStream(!rendered.isEmpty && !startIDs.isDisjoint(with:rendered))
        if edge%24 == 0 {
            let before = rendered
            scene.update(feed(time))
            draw(time)
            verifyStream(!before.isEmpty && Set(before)==Set(rendered))
            let count = rendered.count
            draw(time,cap:1)
            verifyStream(rendered.count==count)
            scene.memoryWarning()
            draw(time)
            verifyStream(!rendered.isEmpty)
        }
        draw(time+0.02)
        verifyStream(!rendered.isEmpty && Set(rendered).count==rendered.count)
        tested += 1
    }
    scene.update(feed(24))
    await settle(24.0625)
    let frozen = rendered
    for _ in 0..<20 { draw(24.0625); verifyStream(frozen==rendered) }
    scene.update(NCOFeed.merge(posts,words:"境界47",users:"",total:posts.count))
    await settle(24.0625)
    verifyStream(!rendered.contains("fixture-47"))
    verifyStream(scene.stats.resets==0)
    let export = NCODiagnostics.shared
    export.append(scene.stats)
    let text = String(decoding:export.export()!,as:UTF8.self)
    verifyStream(!text.contains("fixture") && !text.contains("境界47"))
    export.clear()
    print("v8 continuity passed",tested,"edges, 5 refreshes, pause/seek/NG/warning; resets",scene.stats.resets)
    scene.reset("話変更")
    // Isolate the sustained-load runs from the simulated memory warning.
    scene = NCOPCScene()
    style.monitor = 2
    for n in [100,200,300,500,1000] {
        let batch = (0..<n).map { i in
            NCOComment(id:"test-\(i)",time:4,body:"春\(i)",user:"",commands:[])
        }
        await NCOPCPlanner.shared.purge()
        let input = NCOFeed(rows:batch,total:n)
        let begin = clock.systemUptime
        scene.update(input)
        await settle(4.5)
        let prep = (clock.systemUptime-begin)*1000
        let count = rendered.count
        verifyStream(scene.stats.eligible == n && count > 0)
        verifyStream(count + scene.stats.memoryExcluded == n)
        var total = 0.0, maximum = 0.0
        for i in 0..<120 {
            let start = clock.systemUptime
            draw(4.5+Double(i)/120)
            let ms = (clock.systemUptime-start)*1000
            verifyStream(rendered.count == count)
            total += ms; maximum = max(maximum,ms)
        }
        print("v9 stream bench",n,"drawn",count,"memoryDeferred",scene.stats.memoryExcluded,"mean/max ms",total/120,maximum,"bytes",scene.stats.cacheBytes,"prepare",prep)
        let before = Set(rendered)
        scene.update(NCOFeed(rows:batch,total:n))
        draw(5.5)
        verifyStream(!rendered.isEmpty && Set(rendered)==before)
        #if NCO_COMPARE_V7
        await NCOPCPlanner.shared.purge()
        let old = V7PCScene()
        let start = clock.systemUptime
        func prior(_ t: Double) -> Int {
            old.parts(batch,at:t,size:size,style:style,resolution:2,cap:1000,opacity:1).count
        }
        _ = prior(4.5)
        while old.isPreparing { try? await Task.sleep(nanoseconds:5_000_000) }
        let oldPrep = (clock.systemUptime-start)*1000
        let oldCount = prior(4.5)
        var oldTotal = 0.0, oldMax = 0.0
        for i in 0..<120 {
            let begin = clock.systemUptime
            _ = prior(4.5+Double(i)/120)
            let ms = (clock.systemUptime-begin)*1000
            oldTotal += ms; oldMax = max(ms,oldMax)
        }
        old.reset()
        let blank = prior(5.5)
        verifyStream(blank == 0 && oldCount>0)
        print("v7 stream bench",n,"drawn",oldCount,"mean/max ms",oldTotal/120,oldMax,"prepare",oldPrep,"on refresh",blank)
        old.reset()
        #endif
        // Crossing the last exit must end the stable interpolation interval.
        draw(12)
        verifyStream(rendered.isEmpty)
        scene.reset()
    }
}
#endif

func testV9Control() {
    var status = NCOPiPStatus()
    status.begin(engine:"AVPlayer",source:"自動")
    status.item = .absent
    guard case .retry = status.gate else { fatalError("missing item") }
    status.item = .waiting
    guard case .retry = status.gate else { fatalError("unknown status") }
    status.item = .ready
    for protection in [NCOPiPStatus.Protection.checking,.unavailable] {
        status.protection = protection
        guard case .retry = status.gate else { fatalError("unverified asset") }
    }
    status.protection = .clear
    verifyStream(status.gate == .allow)
    var failures = Set<String>()
    for i in 0..<4 {
        status.external = i == 0
        status.obscured = i == 1
        status.protection = i == 2 ? .protected : .clear
        status.item = i == 3 ? .failed : .ready
        guard case .refuse(let message) = status.gate else { fatalError("unsafe gate") }
        failures.insert(message)
    }
    verifyStream(failures.count == 4)
    var session = NCOPiPSession()
    for _ in 0..<100 {
        verifyStream(session.action(warm:true,reusable:false) == .start)
        session.begin(warm:true)
        let prior = session.token
        verifyStream(session.action(warm:true,reusable:true) == .reject)
        verifyStream(session.action(warm:false,reusable:false) == .replace)
        verifyStream(session.action(warm:false,reusable:true) == .promote)
        session.leaving = true
        verifyStream(session.action(warm:false,reusable:true) == .reject)
        let timeout = session.nextDeadline()
        session.end()
        verifyStream(session.token != prior && session.deadline != timeout)
        verifyStream(session.action(warm:false,reusable:false) == .start)
        session.begin(warm:false)
        verifyStream(session.action(warm:true,reusable:false) == .reject)
        session.active = true
        verifyStream(session.action(warm:false,reusable:false) == .stop)
        session.end()
        session.native = true
        verifyStream(session.action(warm:false,reusable:false) == .reject)
        session.native = false
    }
    for rate in [1.0,1.5,1.75,2.0] {
        var clock = NCOPlaybackClock(), prior = 0.0
        for i in 0...1200 {
            let now = Double(i)/120
            let media = floor(now*rate*24+1e-8)/24
            let time = clock.sample(media:media,now:now,rate:rate,playing:true)
            verifyStream(time >= prior && abs(time-now*rate) < 0.05)
            prior = time
        }
        for k in 1...40 {
            let time = clock.sample(media:rate*10,now:10+Double(k)/120,rate:rate,playing:true)
            verifyStream(time >= prior && !clock.jumped)
            prior = time
        }
        verifyStream(clock.sample(media:1,now:11,rate:rate,playing:true)==1 && clock.jumped)
    }
    var resume = NCOPlaybackClock()
    let paused = resume.sample(media:19.608,now:0,rate:0,playing:false)
    let firstFrame = resume.sample(media:19.583333,now:0.01,rate:1.75,playing:true)
    verifyStream(!resume.jumped && firstFrame == paused)
    verifyStream(resume.sample(media:19.625,now:0.02,rate:1.75,playing:true) > paused)
    _ = resume.sample(media:19.625,now:0.03,rate:0,playing:false)
    verifyStream(resume.sample(media:12,now:0.04,rate:1.75,playing:true) == 12 && resume.jumped)
    print("v9 AV safety gates, 100 session cycles, retry and 4 clock rates passed")
}

#if os(macOS)
@MainActor
func testV9Admission() async {
    for command in ["naka","ue","shita"] {
        let batch = (0..<81).map { i in
            NCOComment(id:"entry-\(i)",time:i < 50 ? 4 : (i < 76 ? 6 : 12),
                       body:"テスト",user:"",commands:[command])
        }
        for pip in [false,true] {
            let scene = NCOPCScene(pip:pip)
            let style = NCOAppearance(scale:1,speed:1,limit:50,delay:0,filled:true,overlap:true,full:true,
                                     spacing:0,adaptive:true,quality:3,fps:120,showFPS:true,font:0,weight:2,
                                     outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),monitor:3)
            var ids = Set<String>()
            var size = CGSize(width:640,height:360)
            func draw(_ t: Double) {
                ids.removeAll(keepingCapacity:true)
                scene.render(at:t,size:size,style:style,resolution:2,cap:50,opacity:1,rate:1.75,pressure:0) { id,_ in
                    verifyStream(ids.insert(id).inserted)
                }
                verifyStream(ids.count <= 50)
            }
            func settle(_ t: Double) async {
                for _ in 0..<800 {
                    draw(t)
                    if scene.isIdle && scene.stats.late == 0 { return }
                    try? await Task.sleep(nanoseconds:5_000_000)
                }
                fatalError("scene did not settle")
            }
            scene.update(NCOFeed(rows:batch,total:batch.count))
            await settle(6.1)
            let original = ids
            verifyStream(original.count == 50 && scene.stats.eligible == 76 && scene.stats.capExcluded == 26)
            for k in 1...732 {
                let time = 6.1+Double(k)/120
                if k==60 {
                    // Publish an update during the lifetime of the excluded group.
                    var changed = batch
                    changed.append(NCOComment(id:"later",time:14,body:"追記",user:"",commands:[]))
                    scene.update(NCOFeed(rows:changed,total:changed.count))
                    await settle(time)
                }
                if k == 480 { await settle(time) }
                draw(time)
                if time < 8.9 { verifyStream(ids.isSubset(of:original)) }
                verifyStream(scene.stats.middleStarts == 0)
            }
            await settle(12.2)
            verifyStream(ids.count == 5)
            verifyStream(scene.stats.prevented >= 26)
            await settle(8.5)
            verifyStream(ids.count == 26)
            let restored = ids
            size = CGSize(width:360,height:640)
            await settle(8.5)
            verifyStream(restored == ids)
            if !pip { scene.suspendInline() }
            scene.reconstruct("PiP復帰")
            await settle(8.5)
            verifyStream(restored == ids)
            scene.reset()
        }
    }
    print("v9 50/76 admission, scrolling, fixed, refresh, seek, resize, PiP scenes passed")
}
#endif

// These are deterministic notifications, not AVKit callbacks from a device.
func testV10Foreground() {
    var state = NCOPiPReturn()
    func expectNoStop() {
        verifyStream(!state.claim(enabled:true,foreground:true))
    }
    for _ in 0..<100 {
        // Manual start. Inactive -> active, including an open control center,
        // never includes a background notification.
        state.begin()
        verifyStream(!state.hidesInline)
        state.didStart()
        verifyStream(state.hidesInline)
        state.didActivate()
        expectNoStop()
        state.didEnterBackground()
        state.didEnterBackground()
        expectNoStop()
        state.didActivate()
        verifyStream(!state.claim(enabled:true,foreground:false))
        verifyStream(state.claim(enabled:true,foreground:true))
        let token = state.generation
        state.didActivate()
        expectNoStop()
        verifyStream(state.restored(token,success:true,foreground:true))
        verifyStream(!state.restored(token,success:true,foreground:true))
        state.willStop()
        verifyStream(state.hidesInline)
        state.end()
        verifyStream(!state.hidesInline)

        // Automatic start after background, quick return before didStart.
        state.didEnterBackground()
        state.begin()
        state.didActivate()
        expectNoStop()
        state.didStart()
        verifyStream(state.claim(enabled:true,foreground:true))
        verifyStream(!state.restored(token,success:true,foreground:true))
        // The user switches away again during presentation.
        state.didEnterBackground()
        verifyStream(!state.restored(state.generation,success:true,foreground:false))
        state.didActivate()
        verifyStream(state.claim(enabled:true,foreground:true))
        verifyStream(state.restored(state.generation,success:true,foreground:true))
        state.end()

        // Automatic start while leaving, OFF consumes the trip without
        // re-enabling the inline surface. Subsequent deliberate re-entry works.
        state.begin()
        state.didEnterBackground()
        state.didStart()
        state.didActivate()
        verifyStream(!state.claim(enabled:false,foreground:true) && state.hidesInline)
        state.didActivate()
        expectNoStop()
        state.didEnterBackground()
        state.didActivate()
        verifyStream(state.claim(enabled:true,foreground:true))
        verifyStream(!state.restored(state.generation,success:false,foreground:true))
        verifyStream(state.hidesInline)
        expectNoStop()
        state.willStop()
        state.end()

        // System restore beats the scheduled auto return, then immediate restart.
        state.didStart()
        state.didEnterBackground()
        state.didActivate()
        state.willStop()
        expectNoStop()
        state.end()
        state.begin()
        state.didStart()
        expectNoStop()
        state.end()
        verifyStream(state.phase == .idle && !state.hidesInline)
    }
    print("v10 foreground: 100 cycles of manual, auto, late start, interruptions, OFF, retry and immediate restart passed")
}

func testV10Meter() {
    for hz in [30,60,90,120,240] {
        var meter = NCOFrameMeter(), stats = NCOStats()
        var now = 1.0
        _ = meter.update(now,target:hz,stats:&stats)
        var intervals:[Double] = []
        for k in 1...hz*3 {
            let previous = now
            now += Double(k%37 == 0 ? 3 : k%23 == 0 ? 2 : 1)/Double(hz)
            intervals.append(now-previous)
            meter.recordRender(Double(k%5))
            if !meter.update(now,target:hz,stats:&stats) { continue }
            let sorted = intervals.sorted(by:>)
            let n = max(1,(sorted.count+99)/100)
            let low = Double(n)/sorted.prefix(n).reduce(0,+)
            let missed = sorted.reduce(0) { $0 + max(0,Int(($1*Double(hz)).rounded())-1) }
            verifyStream(abs((stats.low ?? -1)-low) < 1e-6)
            verifyStream(stats.missed == missed && stats.minimum == 1/sorted[0])
            intervals.removeAll()
        }
    }
    print("v10 HUD: 1% low, minimum and missed frames match sorted reference at 30/60/90/120/240 Hz")
}
