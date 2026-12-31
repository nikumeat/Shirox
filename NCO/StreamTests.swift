import Foundation

func testV8Policy() {
    let mb = NCOMemory.mib
    var memory = NCOMemory(available:2_000*mb,footprint:500*mb,ram:16_384*mb)
    let full = memory.budget(mode:5,custom:10000,used:0,pip:false,warming:false,warning:false)
    precondition(full == 512*mb)
    memory.available = 120*mb
    precondition(memory.budget(mode:5,custom:500,used:0,pip:false,warming:false,warning:false) <= 8*mb)
    memory.available = 2_000*mb
    precondition(memory.budget(mode:4,custom:128,used:0,pip:false,warming:false,warning:true) <= 24*mb)
    for policy in 0...4 {
        var control = NCOLoadControl()
        func run(_ interval: Double, _ count: Int, _ thermal: Int) {
            for _ in 0..<count {
                let prior = control.admission(500,policy:policy)
                control.sample(interval:interval,hz:120,thermal:thermal,policy:policy,playing:true)
                let change = abs(control.admission(500,policy:policy)-prior)
                precondition(change<=35)
            }
        }
        run(0.05,1,0)
        run(1/120,300,0)
        precondition(control.admission(500,policy:policy)==500)
        run(1/60,1200,2)
        let reduced = control.admission(500,policy:policy)
        precondition(policy == 4 ? reduced == 500 : reduced < 500)
        run(1/120,3600,0)
        precondition(control.admission(500,policy:policy)==500)
    }
    for rate in [1.0,1.5,1.75,2.0] {
        var center = 0.0
        var changes: [Double] = []
        for q in 1...Int(125*4/rate) {
            let t = Double(q)*rate/4
            if NCOFeed.needsWindow(t,center) { changes.append(t); center=t }
        }
        precondition(changes.count==5)
        if rate==1.75 { precondition(changes[0]==24.0625) }
        print("v8 window trace",rate,changes)
    }
    var meter = NCOFrameMeter(), stats = NCOStats()
    for i in 0...130 {
        meter.recordRender(0.7)
        _ = meter.update(10+Double(i)/120,target:120,stats:&stats)
    }
    precondition(abs((stats.fps ?? 0)-120)<0.001 && stats.missed==0)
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
        precondition(!rendered.isEmpty)
        let startIDs = Set(rendered)
        draw(time)
        precondition(!rendered.isEmpty && !startIDs.isDisjoint(with:rendered))
        if edge%24 == 0 {
            let before = rendered
            scene.update(feed(time))
            draw(time)
            precondition(!before.isEmpty && Set(before)==Set(rendered))
            let count = rendered.count
            draw(time,cap:1)
            precondition(rendered.count==count)
            scene.memoryWarning()
            draw(time)
            precondition(!rendered.isEmpty)
        }
        draw(time+0.02)
        precondition(!rendered.isEmpty && Set(rendered).count==rendered.count)
        tested += 1
    }
    scene.update(feed(24))
    await settle(24.0625)
    let frozen = rendered
    for _ in 0..<20 { draw(24.0625); precondition(frozen==rendered) }
    scene.update(NCOFeed.merge(posts,words:"境界47",users:"",total:posts.count))
    await settle(24.0625)
    precondition(!rendered.contains("fixture-47"))
    precondition(scene.stats.resets==0)
    let export = NCODiagnostics.shared
    export.append(scene.stats)
    let text = String(decoding:export.export()!,as:UTF8.self)
    precondition(!text.contains("fixture") && !text.contains("境界47"))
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
        precondition(scene.stats.eligible == n && count > 0)
        precondition(count + scene.stats.memoryExcluded == n)
        var total = 0.0, maximum = 0.0
        for i in 0..<120 {
            let start = clock.systemUptime
            draw(4.5+Double(i)/120)
            let ms = (clock.systemUptime-start)*1000
            precondition(rendered.count == count)
            total += ms; maximum = max(maximum,ms)
        }
        print("v8 stream bench",n,"drawn",count,"memoryDeferred",scene.stats.memoryExcluded,"mean/max ms",total/120,maximum,"bytes",scene.stats.cacheBytes,"prepare",prep)
        let before = Set(rendered)
        scene.update(NCOFeed(rows:batch,total:n))
        draw(5.5)
        precondition(!rendered.isEmpty && Set(rendered)==before)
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
        precondition(blank == 0 && oldCount>0)
        print("v7 stream bench",n,"drawn",oldCount,"mean/max ms",oldTotal/120,oldMax,"prepare",oldPrep,"on refresh",blank)
        old.reset()
        #endif
        // Crossing the last exit must end the stable interpolation interval.
        draw(12)
        precondition(rendered.isEmpty)
        scene.reset()
    }
}
#endif
