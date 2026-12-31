import Foundation
@main struct Replay {
    @MainActor static func main() async throws {
        let length = Double(CommandLine.arguments[1])!
        let all = try JSONDecoder().decode([NCOComment].self,from:Data(contentsOf:URL(fileURLWithPath:"rows.json")))
        let style = NCOAppearance(scale:1,speed:1,limit:1000,delay:0,filled:true,overlap:true,full:true,spacing:0,adaptive:false,quality:3,fps:120,showFPS:true,font:0,weight:2,outline:6,shadow:0,placement:NCOPlacementStyle(mode:.pc),memoryMode:3,monitor:3)
        let size=CGSize(width:1366,height:768.375)
        let sizeAt=ProcessInfo.processInfo
        for rate in [1.0,1.5,1.75,2.0] {
            let v7=V7PCScene(),v8=NCOPCScene()
            var old:[NCOComment]=[]
            var zero7=0,zero8=0,updates=0,center = -Double.infinity,mis=0,maxN=0
            var sum7=0.0,sum8=0.0,max7=0.0,max8=0.0,frames=0
            var total7=0,total8=0,expected=0,peak=0,blank=0
            var change:[String]=[]
            var edge=0,edge7=0.0,edge8=0.0,up7=0.0,up8=0.0
            var hit=0,peak7=0
            // Drain workers between samples but never before recording the first draw.
            func draw(_ t:Double)->Int {
                var n=0
                v8.render(at:t,size:size,style:style,resolution:2,cap:1000,opacity:1,rate:rate,pressure:0) { _,_ in n+=1 }
                return n
            }
            func settle(_ t:Double) async {
                for _ in 0..<100 {
                    _ = draw(t)
                    if v8.isIdle && !v7.isPreparing && v8.stats.late==0 {return}
                    try? await Task.sleep(nanoseconds:500_000)
                }
            }
            // 120 samples per real second includes each poll on a 250ms cadence.
            for k in 0...Int(length/rate*120) {
                let t=Double(k)*rate/120
                let update=k%30==0 && NCOFeed.needsWindow(t,center)
                if update {
                    center=t
                    old=Array(all[all.firstIndex(atOrAfter:t-24)..<all.firstIndex(atOrAfter:t+38)])
                    let current=Array(all[all.firstIndex(atOrAfter:t-40)..<all.firstIndex(atOrAfter:t+72)])
                    let a=sizeAt.systemUptime
                    v7.reset()
                    up7+=sizeAt.systemUptime-a
                    let b=sizeAt.systemUptime
                    v8.update(NCOFeed(rows:current,total:all.count,center:t,upper:t+72))
                    up8+=sizeAt.systemUptime-b
                }
                let start=sizeAt.systemUptime
                let a=v7.parts(old,at:t,size:size,style:style,resolution:2,cap:1000,opacity:1).count
                let middle=sizeAt.systemUptime
                let b=draw(t)
                let end=sizeAt.systemUptime
                if k>0 {
                    let now=v8.stats.placed ?? 0
                    if a==0 && now>0 {zero7+=1}
                    if b==0 && now>0 {zero8+=1}
                    if v8.stats.layoutPending>0 {blank+=1}
                    if update {
                        updates+=1
                        change.append(String(format:"%.4f",t))
                        print("event",rate,updates,t,Double(k)/120,now,a,b)
                        if a==0 && b>0 {hit+=1}
                    }
                    if b<now {if mis<10 { print("missing",rate,t,now-b,v8.stats.memoryExcluded,v8.stats.late,v8.stats.cacheBytes) };mis+=now-b}
                    if k%60==0 {peak7=max(peak7,v7.totalBytes)}; peak=max(peak,v8.stats.cacheBytes)
                    maxN=max(now,maxN)
                    total7+=a; total8+=b; expected+=now
                    sum7+=middle-start;sum8+=end-middle;max7=max(max7,middle-start);max8=max(max8,end-middle);frames+=1
                    if Int(floor(t/8)) != Int(floor((Double(k-1)*rate/120)/8)) {
                        edge+=1;edge7+=middle-start;edge8+=end-middle
                    }
                }
                if !v8.isIdle || v7.isPreparing { await settle(t) }
            }
            print("rate",rate,"frames",frames,"refresh",updates,"7blank",zero7,"8blank",zero8,"7->8",hit,"missing",mis,"unplanned",blank,"shown7",total7,"shown8",total8,"expected",expected,"peak",maxN,"maxBytes",peak,"max7",peak7)
            print("ms mean",sum7*1000/Double(frames),sum8*1000/Double(frames),"max",max7*1000,max8*1000,"edge",edge,edge7*1000/Double(edge),edge8*1000/Double(edge),"switch",up7*1000/Double(updates),up8*1000/Double(updates))
            print("changes",rate,change.joined(separator:","))
            precondition(zero8==0 && blank==0 && mis==0)
        }
    }
}
