// Local Linux regression trace for the v9 episode. See V9.ja.md.
// Timed work includes collecting IDs and positions but no rasterization.
import Foundation

@main struct Coverage {
    struct Path {
        let cue: NCOPCPlan.Sprite
        let id: String
        let start, end: Double
    }

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
        let all = try JSONDecoder().decode([NCOComment].self,from:Data(contentsOf:root.appendingPathComponent("rows.json")))
        var paths = [Path]()
        for b in 0...178 {
            let file = root.appendingPathComponent("plans/\(b).json")
            if !FileManager.default.fileExists(atPath:file.path) {continue}
            let plan = try JSONDecoder().decode(NCOPCPlan.self,from:Data(contentsOf:file))
            let base = all.firstIndex(atOrAfter:Double(b*8-12))
            for s in plan.sprites where s.y < 1080 && s.y+s.height > 0 {
                let start = Double(s.v)+(s.dx < 0 ? max(Double(s.start),(1920-s.x)/s.dx):Double(s.start))
                let end = Double(s.v)+(s.dx < 0 ? min(Double(s.end),(-s.width-s.x)/s.dx):Double(s.end))
                paths.append(Path(cue:s,id:all[base+s.index].id,start:start,end:end))
            }
        }
        paths.sort{$0.start<$1.start}
        let map = Dictionary(uniqueKeysWithValues:paths.map{($0.id,$0)})
        let size = CGSize(width:1366,height:768.375)
        let kScale = Double(size.width)/1920
        let full = CommandLine.arguments.contains("full")
        let adaptive = CommandLine.arguments.contains("adaptive")
        let baseline = CommandLine.arguments.contains("baseline")
        let variant = baseline ? "v8" : "v9"
        let scenario = full ? "full" : (adaptive ? "load" : "dense")
        for rate in [1.0,1.5,1.75,2.0] {
            for cap in (full ? [50] : [10,30,50,100,200,300,500,1000]) {
                let style = NCOAppearance(scale:1,speed:1,limit:cap,delay:0,filled:true,overlap:true,full:true,spacing:0,adaptive:adaptive,quality:3,fps:120,showFPS:true,font:0,weight:2,outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),memoryMode:3,monitor:3)
                let scene=NCOPCScene()
                var queue=[Path](), cursor=0, center = -Double.infinity
                var last = [String:Double](), live = [String:Double]()
                var middleScroll=0, maxN=0, mid=0, drop=0, dup=0, blank=0, over=0, jumped=0, enters=0, total=0, updates=0, peak=0, exact=0
                var elapsed=0.0, worst=0.0
                var control=NCOLoadControl(), minimum=cap
                let first=full ? 0.0:1032.0
                let n=Int((full ? 1420.0:32.0)*120/rate)
                for k in 0...n {
                    let t=first+Double(k)*rate/120, tick=t*100
                    if k%30==0 && NCOFeed.needsWindow(t,center) {
                        center=t
                        let current=Array(all[all.firstIndex(atOrAfter:t-40)..<all.firstIndex(atOrAfter:t+72)])
                        scene.update(NCOFeed(rows:current,total:all.count,center:t,upper:t+72))
                        if k>0 {updates+=1}
                    }
                    queue.removeAll{$0.end<=tick}
                    while cursor < paths.count && paths[cursor].start<=tick {
                        if paths[cursor].end>tick {queue.append(paths[cursor])}
                        cursor+=1
                    }
                    // The overload trace exercises the production controller.
                    // Keep the actual sampling positions identical to control.
                    let load=adaptive && k < 840
                    control.sample(interval:load ? 1/60 : 1/120,hz:120,thermal:0,policy:style.policy,playing:true)
                    let effective = control.admission(cap,policy:style.policy)
                    minimum = min(minimum,effective)
                    func draw() {
                        live.removeAll(keepingCapacity:true)
                        scene.render(at:t,size:size,style:style,resolution:2,cap:effective,opacity:1,rate:rate,pressure:control.level) { id,part in
                            if live.updateValue(part.rect.minX/kScale,forKey:id) != nil {dup+=1}
                        }
                    }
                    let begin = ProcessInfo.processInfo.systemUptime
                    draw()
                    let ms=(ProcessInfo.processInfo.systemUptime-begin)*1000
                    if k>0 {
                        elapsed+=ms; worst=max(worst,ms)
                        let previous=(first+Double(k-1)*rate/120)*100
                        for (id,pos) in live {
                            guard let path=map[id] else{fatalError("Unknown cue")}
                            if let prior=last[id] {
                                if abs(pos-prior-path.cue.dx*(tick-previous)) > 0.01 { jumped+=1 }
                            } else {
                                enters+=1
                                if path.start < previous-0.00001 {
                                    mid+=1
                                    if path.cue.dx < 0 { middleScroll+=1 }
                                }
                            }
                        }
                        for id in last.keys where live[id]==nil && map[id]!.end>tick+0.00001 {drop+=1}
                        if !queue.isEmpty && live.isEmpty {blank+=1}
                        if live.count>cap {over+=1}
                        maxN=max(maxN,live.count);peak=max(peak,queue.count)
                        if live.count==50 && queue.count==76 { exact+=1 }
                        total+=live.count
                    }
                    if !scene.isIdle {
                        for _ in 0..<160 {
                            try? await Task.sleep(nanoseconds:500_000)
                            draw()
                            if scene.isIdle {break}
                        }
                    }
                    swap(&live,&last)
                }
                print(variant,scenario,rate,cap,n,peak,maxN,enters,mid,middleScroll,dup,drop,jumped,over,blank,exact,updates,elapsed/Double(n),worst,total,minimum,separator:",")
                if !baseline {
                    precondition(mid==0 && dup==0 && drop==0 && jumped==0 && over==0 && blank==0)
                    if !adaptive && cap == 50 { precondition(peak >= 76 && exact > 0) }
                    if cap >= peak && !adaptive { precondition(maxN==peak) }
                }
            }
        }
    }
}
