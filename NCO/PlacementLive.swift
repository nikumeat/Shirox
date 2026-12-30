// Optional local replay. No network, login, printing post contents, or changes to the input file.
// Run with one path to an episode's exported JSON. Uses the production SQLite window reader.
import Foundation

@main struct PlacementLive {
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw NCOError.invalid }
        let source = URL(fileURLWithPath:CommandLine.arguments[1])
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:temp) }
        let db = try NCOArchive(temp.appendingPathComponent("test.sqlite"))
        let bytes = try Data(contentsOf:source,options:.mappedIfSafe)
        let counts = try db.loadJSON(bytes,source:"JSON",excluding:[])
        let duplicate = try db.loadJSON(bytes,source:"JSON",excluding:[]).1
        precondition(duplicate == 0)
        print("posts",counts.0,"unique",counts.1,"repeat",duplicate)
        var peak = 0, timestamp = 0.0
        // Select the busiest moment at Shirox's default durations, without retiming any post.
        let episodeSeconds = 1420
        for group in stride(from:0,to:episodeSeconds,by:24) {
            let center = Double(group)
            let rows = try db.window(time:center,shifts:[:],easy:true).sorted { ($0.time,$0.id) < ($1.time,$1.id) }
            var expiry: [Double] = []
            for row in rows where row.time <= Double(episodeSeconds) {
                expiry.removeAll { $0 <= row.time }
                expiry.append(row.time + (row.placement == .scroll ? 5 : 3))
                if row.time >= center && row.time < center + 24 && expiry.count > peak {
                    peak = expiry.count
                    timestamp = row.time
                }
            }
        }
        print("peak concurrent",peak,"at",timestamp)
        for mode in NCOPlacementMode.allCases where mode != .pc {
            let style = NCOPlacementStyle(mode:mode)
            func replay(_ center: Double, _ seconds: Double) throws -> [String:Double] {
                let rows = try db.window(time:center,shifts:[:],easy:true).sorted { ($0.time,$0.id) < ($1.time,$1.id) }
                var place = NCOPlacement()
                place.reset(height:540,pitch:37)
                var ys: [String:Double] = [:]
                for i in rows.firstIndex(atOrAfter:timestamp - seconds)..<rows.firstIndex(atOrAfter:timestamp.nextUp) {
                    let row = rows[i]
                    let end = row.placement == .scroll ? 5.0 : 3.0
                    let path = NCOTrajectory(start:row.time,duration:end,width:120,placement:row.placement)
                    guard let y = place.y(index:i,rows:rows,path:path,height:24,screen:960,
                                          area:540,pitch:37,overlap:true,style:style) else { continue }
                    if row.time + end > timestamp { ys[row.id] = y }
                }
                return ys
            }
            let continuous = try replay(timestamp - 10,10)
            let seek = try replay(timestamp,5)
            let match = continuous.filter { seek[$0.key] == $0.value }.count
            if mode != .standard { precondition(continuous == seek && match == peak) }
            print(mode,"positions",continuous.count,"same after seek",match,
                  "distinct Y",Set(continuous.values).count,"vertical range",continuous.values.min() ?? 0,continuous.values.max() ?? 0)
        }
    }
}
