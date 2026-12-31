// Local episode regression only. Expects the dense interval around 17:30.
// Compares the actual Swift render lists, using precomputed JS placement.
// No AVKit controller, CPU pixel compositor, audio or GPU runs in this test.
import Foundation
@main struct Swap {
    @MainActor static func main() async throws {
        let posts=try JSONDecoder().decode([NCOComment].self,from:Data(contentsOf:URL(fileURLWithPath:"rows.json")))
        let feed=NCOFeed(rows:posts,total:posts.count)
        var restored=0, frames=0, maxDiff=0.0
        for rate in [1.0,1.5,1.75,2.0] {
            let normal=NCOPCScene(), pip=NCOPCScene(pip:true)
            normal.update(feed);pip.update(feed)
            var phase=NCOPiPReturn()
            var t=1046.125
            let style=NCOAppearance(scale:1,speed:1,limit:50,delay:0,filled:true,overlap:true,full:true,spacing:0,adaptive:false,quality:3,fps:120,showFPS:true,font:0,weight:2,outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),monitor:3)
            func draw(_ media:Double, asPip:Bool) async -> [String:Double] {
                precondition(phase.hidesInline==asPip)
                let scene=asPip ? pip:normal
                let size=asPip ? CGSize(width:960,height:540):CGSize(width:1366,height:768.375)
                var x=[String:Double]()
                for _ in 0..<800 {
                    x.removeAll(keepingCapacity:true)
                    scene.render(at:media,size:size,style:style,resolution:asPip ? 1:2,cap:50,opacity:0.7,rate:rate,pressure:0) { id,image in
                        precondition(x.updateValue(image.rect.minX/size.width,forKey:id)==nil)
                    }
                    precondition(x.count<=50)
                    if scene.isIdle && scene.stats.late == 0 && scene.stats.layoutPending==0 {
                        precondition(!x.isEmpty)
                        frames+=1
                        return x
                    }
                    try? await Task.sleep(nanoseconds:1_000_000)
                }
                fatalError("timeout")
            }
            _ = await draw(t,asPip:false)
            for cycle in 0..<6 {
                phase.begin()
                if cycle%2==0 {phase.didEnterBackground()}
                phase.didStart()
                if cycle%2==1 {phase.didEnterBackground()}
                normal.suspendInline()
                pip.reconstruct("PiP移行")
                _ = await draw(t,asPip:true)
                if cycle==3 {t=1050.38;pip.reconstruct("PiPシーク")}
                for _ in 0..<30 {
                    t+=rate/60
                    _ = await draw(t,asPip:true)
                }
                let paused = await draw(t,asPip:true)
                for _ in 0..<5 {
                    let repeated=await draw(t,asPip:true)
                    precondition(repeated==paused)
                }
                phase.didActivate()
                precondition(phase.claim(enabled:true,foreground:true))
                precondition(phase.restored(phase.generation,success:true,foreground:true))
                phase.willStop()
                phase.end()
                normal.reconstruct("PiP復帰")
                let inline=await draw(t,asPip:false)
                precondition(inline.count == 50 && (normal.stats.eligible ?? 0) >= 50)
                // A deliberate restore may select other visible IDs. For IDs in
                // common, compare the left coordinate in units of the full stage.
                var common = 0
                for (id,x) in paused {
                    if let y=inline[id] {
                        common+=1
                        maxDiff=max(maxDiff,abs(x-y))
                        precondition(abs(x-y)<1e-5)
                    }
                }
                precondition(common>0)
                restored+=1
                for _ in 0..<60 {
                    t+=rate/120
                    _ = await draw(t,asPip:false)
                }
            }
            precondition(normal.stats.middleStarts == 0 && pip.stats.middleStarts == 0)
            print("at rate",rate,"inline",normal.stats.middleStarts,"pip",pip.stats.middleStarts)
        }
        print("posts",posts.count,"swaps",restored,"samples",frames,"maximum normalized x difference",maxDiff)
    }
}
