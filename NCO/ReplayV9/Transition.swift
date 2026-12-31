// The same local layout files are used in both scenes. No video or AVKit is involved.
import Foundation

@main struct Transition {
    @MainActor static func main() async throws {
        let clockRates = [1.0,1.5,1.75,2.0]
        var clock=NCOPlaybackClock(),now=0.0,media=0.0,worst=0.0, stalls=0
        for i in 0...7200 {
            let rate=clockRates[i/600%4]
            let delta=Double(i%137==0 ? 6:1)/120
            now += delta
            media+=rate*delta
            let t=clock.sample(media:floor(media*24)/24,now:now,rate:rate,playing:true)
            worst=max(worst,abs(media-t))
            if i>0 && clock.jumped { stalls+=1 }
            if i%820==0 {
                now+=0.2
                let frozen=clock.sample(media:media,now:now,rate:0,playing:false)
                precondition(frozen == media)
            }
        }
        print("clock",worst,stalls)
        precondition(worst<0.1 && stalls==0)
        let posts=try JSONDecoder().decode([NCOComment].self,from:Data(contentsOf:URL(fileURLWithPath:"rows.json")))
        // Use the supplied media time for the transition test.
        let t=Double(CommandLine.arguments[1])!
        var checked = 0
        let window=NCOFeed(rows:posts,total:posts.count)
        var collected=Set<String>()
        for pip in [false,true] {
            let scene=NCOPCScene(pip:pip)
            var size=CGSize(width:480,height:270)
            var warm=pip, limit=500
            var ids=Set<String>()
            scene.update(window)
            func draw(_ t:Double) {
                ids.removeAll(keepingCapacity:true)
                let style=NCOAppearance(scale:1,speed:1,limit:limit,delay:0,filled:true,overlap:true,full:true,spacing:0,adaptive:true,quality:3,fps:120,showFPS:true,font:0,weight:2,outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),monitor:3)
                scene.render(at:t,size:size,style:style,resolution:pip ? 1:2,cap:limit,opacity:0.7,rate:1.75,pressure:0,warming:warm) { id,_ in
                    precondition(ids.insert(id).inserted)
                }
                precondition(ids.count<=limit)
            }
            func settle(_ t:Double) async {
                for _ in 0..<500 {
                    draw(t)
                    if scene.isIdle && scene.stats.late==0 {return}
                    try? await Task.sleep(nanoseconds:1_000_000)
                }
                fatalError("render blocked")
            }
            await settle(t)
            print("eligible",scene.stats.eligible ?? -1,ids.count)
            precondition(ids.count >= 76 && ids.count < 500, "Pick a point with 76...499 simultaneous posts")
            let before=ids
            limit=50
            await settle(t)
            precondition(ids.count==50 && ids.isSubset(of:before))
            if pip { precondition(ids==collected) } else { collected=ids }
            warm=false
            size=CGSize(width:960,height:540)
            await settle(t)
            precondition(ids==collected)
            for _ in 0..<90 { draw(t);precondition(ids==collected) }
            size=CGSize(width:540,height:960)
            await settle(t)
            precondition(ids==collected)
            limit=1000
            await settle(t)
            precondition(ids==before)
            limit=50
            for _ in 0..<10 {
                scene.reconstruct("シーク")
                await settle(24.0625)
                precondition(ids.count <= 50)
                scene.reconstruct("PiP復帰")
                await settle(t)
                precondition(ids==collected && scene.stats.memoryExcluded == 0)
                scene.memoryWarning()
                draw(t)
                precondition(ids==collected && scene.stats.memoryExcluded == 0)
                checked += 2
            }
            let d=NCODiagnostics.shared
            d.picture.begin(engine:pip ? "MPV" : "AVPlayer",source:"手動")
            d.picture.item = .waiting
            for _ in 0..<350 { d.append(scene.stats) }
            d.picture.fail("AVPlayerItemの準備が完了していません。")
            let rows=try JSONDecoder().decode([NCOStats].self,from:d.export()!)
            precondition(rows.count==300 && rows.last?.picture?.lastError==d.picture.lastError && rows.last?.drawn==50)
            d.clear()
            print("v9 transition passed, PiP simulation",pip)
        }
        print("Verified restored sets",checked)
        precondition(checked == 40)
    }
}
