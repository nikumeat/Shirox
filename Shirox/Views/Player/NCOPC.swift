import Foundation

// Geometry is expressed in the 1920 x 1080 stage of comment-zouryou.
// The library supplies both ends of the linear path, including the lead-in
// before vpos. No second collision pass or lane assignment in Swift.
struct NCOPCPlan: Decodable, Sendable {
    struct Run: Decodable, Hashable, Sendable {
        let text, edge, color: String
        let left, base, x, y, line, size: Double
        let weight, kind: Int
    }
    struct Sprite: Decodable, Sendable {
        let index, v, start, end: Int
        let x, dx, y, width, height, h, top, pad, alpha: Double
        let background, border: String?
        let owner: Bool
        let runs: [Run]

        func position(tick: Double, speed: Double, mask: Int) -> Double? {
            let dt = (tick - Double(v)) * speed
            guard mask & 1 == 0, dt >= Double(start), dt < Double(end),
                  y < 1080, y + height > 0 else { return nil }
            let left = x + dx * dt
            guard left < 1920, left + width > 0 else { return nil }
            return mask & (owner ? 4 : 2) == 0 ? left : 1920 - width - left
        }
    }
    let sprites: [Sprite]
    let events: [[Int]]
    func mask(_ tick: Double) -> Int {
        events.last(where:{ Double($0[0]) <= tick })?[1] ?? 0
    }
}

struct NCOPCOptions: Hashable, Sendable {
    var scale = 1.0
    var stroke = 0.35
    var keepCA = false
    var font = 0
    var weight = 2
    var outline = 6.0
    var shadow = 0.0

}

#if canImport(JavaScriptCore) && canImport(CoreText)
import CoreGraphics
import CoreText
import JavaScriptCore

extension NCOPCOptions {
    func line(_ text: String, _ size: Double, _ bold: Int, _ kind: Int) -> CTLine {
        let serif = kind == 1 || font == 3
        let index = min(2,max(0,weight))
        let name: String
        if serif {
            name = index == 0 ? "HiraginoMinchoProN-W3" : "HiraginoMinchoProN-W6"
        } else if font == 1 {
            name = "HiraMaruProN-W4"
        } else if font == 2 || index != 2 {
            name = ["HiraginoSans-W3","HiraginoSans-W6","HiraginoSans-W8"][index]
        } else {
            name = bold >= 600 ? "HiraginoSans-W6" : "HiraginoSans-W3"
        }
        let typeface = CTFontCreateWithName(name as CFString, size, nil)
        let attrs: [NSAttributedString.Key:Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String):typeface,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String):true
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attrs) as CFAttributedString)
    }
}

// A serial, non-main executor owns the VM. Never evaluate a comment as code.
actor NCOPCPlanner {
    #if NCO_TEST
    static let shared = NCOPCPlanner(directory:URL(fileURLWithPath:"Shirox/Resources",isDirectory:true))
    #else
    static let shared = NCOPCPlanner()
    #endif
    private let directory: URL?
    private var context: JSContext?
    private var layouts: [(Data,NCOPCOptions,NCOPCPlan)] = []
    private var lastJS: Double?
    func purge() { layouts.removeAll(); context = nil }
    func measured(_ rows: [NCOComment], _ options: NCOPCOptions) -> (NCOPCPlan?,Double?) {
        lastJS = nil
        let result = plan(rows,options)
        return (result,lastJS)
    }
    private var invocations = 0
    private struct Input: Encodable {
        let rows: [NCOComment]
        let scale, stroke: Double
        let keepCA: Bool
    }

    init(directory: URL? = Bundle.main.resourceURL) { self.directory = directory }

    private func makeContext() -> JSContext? {
        guard let directory, let ctx = JSContext() else { return nil }
        for name in ["NCOPCBridge.js","niconicomments.js"] {
            guard let script = try? String(contentsOf:directory.appendingPathComponent(name),encoding:.utf8) else { return nil }
            ctx.evaluateScript(script)
            guard ctx.exception == nil else { return nil }
        }
        return ctx
    }

    func plan(_ rows: [NCOComment], _ options: NCOPCOptions) -> NCOPCPlan? {
        guard !Task.isCancelled, !rows.isEmpty else { return nil }
        let input = Input(rows:rows,scale:options.scale,stroke:options.stroke,keepCA:options.keepCA)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(input) else { return nil }
        if let index = layouts.firstIndex(where:{ $0.0 == data && $0.1 == options }) {
            let hit = layouts.remove(at:index)
            layouts.append(hit)
            return hit.2
        }
        guard !Task.isCancelled else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        // Periodically release the high-water memory of long, dense episodes.
        if context == nil || invocations % 12 == 0 { context = makeContext() }
        guard let ctx = context else { return nil }
        invocations += 1
        let measure: @convention(block) (String,Double,Int,Int) -> Double = { text,size,weight,kind in
            CTLineGetTypographicBounds(options.line(text,size,weight,kind),nil,nil,nil)
        }
        ctx.setObject(measure,forKeyedSubscript:"ncoMeasure" as NSString)
        ctx.exception = nil
        guard let call = ctx.objectForKeyedSubscript("ncoLayout"),
              let json = call.call(withArguments:[String(decoding:data,as:UTF8.self)])?.toString(),
              ctx.exception == nil, let plan = try? JSONDecoder().decode(NCOPCPlan.self,from:Data(json.utf8)) else {
            context = nil
            return nil
        }
        lastJS = (ProcessInfo.processInfo.systemUptime-start)*1000
        if data.count <= 2_000_000 {
            while layouts.count >= 12 || layouts.reduce(data.count,{ $0+$1.0.count }) > 6_000_000 {
                layouts.removeFirst()
            }
            layouts.append((data,options,plan))
        }
        return plan
    }
}

enum NCOPCPaint {
    private static func color(_ css: String) -> CGColor {
        if css.hasPrefix("#"), let rgb = UInt32(css.dropFirst(),radix:16) {
            return CGColor(red:Double((rgb>>16)&255)/255,green:Double((rgb>>8)&255)/255,blue:Double(rgb&255)/255,alpha:1)
        }
        let v = css.split { !"0123456789.".contains($0) }.compactMap { Double($0) }
        if v.count >= 3 {
            return CGColor(red:v[0]/255,green:v[1]/255,blue:v[2]/255,alpha:v.count > 3 ? v[3] : 1)
        }
        return CGColor(gray:0,alpha:1)
    }

    static func image(_ item: NCOPCPlan.Sprite, _ options: NCOPCOptions, _ pixels: Double) -> CGImage? {
        let w = ceil((item.width + item.pad * 2) * pixels)
        let h = ceil((item.h + item.pad * 2) * pixels)
        guard w > 0, h > 0, w <= 16384, h <= 8192, w*h <= 5000000,
              let c = CGContext(data:nil,width:Int(w),height:Int(h),bitsPerComponent:8,bytesPerRow:((Int(w)+15)/16)*64,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.setAllowsAntialiasing(true)
        c.setShouldAntialias(true)
        c.setLineJoin(.round)
        c.translateBy(x:item.pad*pixels,y:h-item.pad*pixels)
        c.scaleBy(x:pixels,y:pixels)
        let rect = CGRect(x:0,y:-item.height-item.top,width:item.width,height:item.height)
        if let fill = item.background { c.setFillColor(color(fill)); c.fill(rect) }
        for run in item.runs {
            c.saveGState()
            c.scaleBy(x:run.x,y:run.y)
            let line = options.line(run.text,run.size,run.weight,run.kind)
            if options.shadow > 0 {
                c.setShadow(offset:CGSize(width:0,height:options.shadow*pixels),blur:options.shadow*pixels)
            }
            if options.outline > 0 {
                c.setStrokeColor(color(run.edge))
                c.setLineWidth(run.line * options.outline / 6)
                c.setTextDrawingMode(.stroke)
                c.textPosition = CGPoint(x:run.left,y:-run.base)
                CTLineDraw(line,c)
            }
            c.setFillColor(color(run.color))
            c.setTextDrawingMode(.fill)
            c.textPosition = CGPoint(x:run.left,y:-run.base)
            CTLineDraw(line,c)
            c.restoreGState()
        }
        if let edge = item.border { c.setStrokeColor(color(edge)); c.stroke(rect,width:3.5) }
        return c.makeImage()
    }
}
#endif
