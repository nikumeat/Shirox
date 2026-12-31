import Foundation
// Linux-only byte accounting. This creates no pixels and does not time a GPU.
typealias CGImage = Bitmap
final class Bitmap: @unchecked Sendable {
    let width, height, bytesPerRow: Int
    init(_ w: Int,_ h: Int) {width=w; height=h; bytesPerRow=((w+15)/16)*64}
}
struct NCOPiPImage {let image: CGImage;let rect:CGRect;let alpha: CGFloat}
func autoreleasepool<T>(invoking block:()->T)->T {block()}
enum NCOPCPaint {
    static func image(_ s:NCOPCPlan.Sprite,_ style:NCOPCOptions,_ scale:Double)->CGImage? {
        let w=Int(ceil((s.width+s.pad*2)*scale))
        let h=Int(ceil((s.h+s.pad*2)*scale))
        return CGImage(w,h)
    }
}
actor NCOPCPlanner {
    static let shared=NCOPCPlanner()
    func purge(){}
    func measured(_ rows:[NCOComment], _ options:NCOPCOptions)->(NCOPCPlan?,Double?){(plan(rows,options),nil)}
    func plan(_ rows:[NCOComment],_ options:NCOPCOptions)->NCOPCPlan?{
        guard let last=rows.last else{return nil}
        let b=Int(floor(last.time/8))
        return try! JSONDecoder().decode(NCOPCPlan.self,from:Data(contentsOf:URL(fileURLWithPath:"plans/\(b).json")))
    }
}
