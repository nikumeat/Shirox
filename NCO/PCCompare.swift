// JSON on stdin is the display list emitted by NCOPCBridge.js, never a
// downloaded script. This exercises the same trajectory used by both players.
import Foundation

@main struct PCCompare {
    struct Frame: Encodable {
        let t: Int
        let visible: [[Double]]
    }
    static func main() throws {
        let file = FileHandle.standardInput.readDataToEndOfFile()
        let plan = try JSONDecoder().decode(NCOPCPlan.self,from:file)
        var results: [Frame] = []
        for arg in CommandLine.arguments.dropFirst() {
            guard let tick = Int(arg) else { continue }
            let mask = plan.mask(Double(tick))
            var output: [[Double]] = []
            for s in plan.sprites {
                if let x = s.position(tick:Double(tick),speed:1,mask:mask) {
                    output.append([Double(s.index),x,s.y,s.width,s.height,s.dx])
                }
            }
            results.append(Frame(t:tick,visible:output))
        }
        FileHandle.standardOutput.write(try JSONEncoder().encode(results))
    }
}
