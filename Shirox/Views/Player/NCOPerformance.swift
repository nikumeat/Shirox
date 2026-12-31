import Foundation
#if os(iOS)
import Darwin
import os
#endif

struct NCOAppearance: Equatable {
    let scale: Double
    let speed: Double
    let limit: Int
    let delay: Double
    let filled: Bool
    let overlap: Bool
    let full: Bool
    let spacing: Double
    let adaptive: Bool
    let quality: Int
    let fps: Int
    let showFPS: Bool
    let font: Int
    let weight: Int
    let outline: Double
    let shadow: Double
    let placement: NCOPlacementStyle
    var keepCA = false
    var stroke = 0.35
    var priority = 0
    var memoryMode = 0
    var memoryMB = 128
    var monitor = 0
    var policy: Int { adaptive ? priority : 4 }
}

// Immutable snapshots cross the SQLite/renderer boundary. No intermediate
// "base only" snapshot while a merged window is still being read.
struct NCOFeed {
    var rows: [NCOComment] = []
    var beforeNG: [NCOComment]? = nil
    var total = 0
    var center: Double? = nil
    var sqlMS: Double? = nil
    var upper: Double? = nil
    let revision = UUID()

    static func merge(_ raw: [NCOComment], words: String, users: String, total: Int) -> Self {
        let result = raw.filtered(words:words,users:users)
        return Self(rows:result,beforeNG:result.count == raw.count ? nil : raw,total:total)
    }

    static func needsWindow(_ t: Double, _ center: Double) -> Bool {
        t.isFinite && abs(t) < 1000000 && (t < center - 3 || t > center + 24)
    }

    static func load(url: URL, at t: Double, shifts: [String:Double], easy: Bool, words: String,
                     users: String, base: [NCOComment], total: Int) async -> Self? {
        let started = ProcessInfo.processInfo.systemUptime
        guard !Task.isCancelled, FileManager.default.fileExists(atPath:url.path),
              let extra = try? NCOArchive(url).window(time:t,shifts:shifts,easy:easy,before:40,ahead:72)
        else { return nil }
        let duration = (ProcessInfo.processInfo.systemUptime-started)*1000
        let segment = base[base.firstIndex(atOrAfter:t-40)..<base.firstIndex(atOrAfter:t+72)]
        var ids = Set(segment.map(\.postKey))
        let unique = extra.filter { ids.insert($0.postKey).inserted }
        let raw = (Array(segment)+unique).sorted { ($0.time,$0.id)<($1.time,$1.id) }
        var result = merge(raw,words:words,users:users,total:total)
        result.center = t
        result.sqlMS = duration
        result.upper = t+72
        return result
    }
}

struct NCOMemory {
    static let mib = 1 << 20
    var available: Int?
    var footprint: Int?
    var ram: Int

    static func sample(footprint: Bool = true) -> Self {
        var state = Self(ram:Int(ProcessInfo.processInfo.physicalMemory))
        #if os(iOS)
        let free = Int(os_proc_available_memory())
        if free > 0 { state.available = free }
        guard footprint else { return state }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(count)
        let result = withUnsafeMutablePointer(to:&info) { ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:capacity) {
                task_info(mach_task_self_,task_flavor_t(TASK_VM_INFO),$0,&count)
            }
        }
        if result == KERN_SUCCESS { state.footprint = Int(info.phys_footprint) }
        #endif
        return state
    }

    // The OS's per-process headroom already reflects the host in LiveContainer.
    // Reserve space for AV/MPV, compositor surfaces, decoded rows and the VM.
    func budget(mode: Int, custom: Int, used: Int, pip: Bool, warming: Bool, warning: Bool) -> Int {
        let unit = Self.mib
        let large = ram >= 7_000_000_000
        let targets = [large ? 224 : 112,48,96,192,384,min(512,max(16,custom))]
        var maxMB = min(targets.indices.contains(mode) ? targets[mode] : targets[0],ram / unit / 18)
        if pip { maxMB = min(128,max(12,maxMB/3)) }
        if warming { maxMB = min(maxMB,12) }
        if warning { maxMB = min(maxMB,pip ? 8 : 24) }
        guard let available else { return min(maxMB,pip ? 24 : 80)*unit }
        let usable = max(0,available - 96*unit)
        let safe = min(used + usable/3,(usable + used)/2)
        return max(0,min(maxMB*unit,safe))
    }
}

// A single stutter never halves the number of visible layers. Pressure first
// slows speculative work. Higher levels affect admission only.
struct NCOLoadControl {
    private(set) var level = 0
    private var seconds = 0.0
    private var loadSum = 0.0
    private var samples = 0
    private var bad = 0
    private var good = 0
    mutating func sample(interval: Double, hz: Int, thermal: Int, policy: Int, playing: Bool) {
        if policy == 4 { self = Self(); return }
        guard interval > 0, interval < 0.5, playing else { return }
        seconds += interval
        loadSum += min(4,interval * Double(hz))
        samples += 1
        guard seconds >= 0.75 else { return }
        let mean = loadSum/Double(samples)
        seconds = 0; samples = 0; loadSum = 0
        let threshold = [1.15,1.08,1.18,1.32][min(3,max(0,policy))]
        if mean > threshold || thermal >= 2 {
            bad += 1; good = 0
            if bad >= 2 || thermal >= 3 { level = min(10,level+1); bad = 0 }
        } else if mean < 1.055 && thermal < 2 {
            good += 1; bad = 0
            if good >= 3 { level = max(0,level-1); good = 0 }
        } else { bad = 0; good = 0 }
    }
    func admission(_ limit: Int, policy: Int) -> Int {
        if policy == 4 { return limit }
        let step = [5,7,4,2][min(3,max(0,policy))]
        return max(1,limit - limit*step*max(0,level-2)/100)
    }
}

// State only. No AVAsset, URL, error.userInfo, title or account data is stored.
struct NCOPiPStatus: Codable {
    enum Item: String, Codable { case absent = "未接続", waiting = "準備中", ready = "準備完了", failed = "再生失敗" }
    enum Protection: String, Codable { case checking = "確認中", clear = "保護なし", protected = "保護あり", unavailable = "確認失敗" }
    enum Gate: Equatable {
        case allow, retry(String), refuse(String)
    }
    var engine = "—"
    var source = "—"
    var item: Item?
    var external: Bool?
    var obscured: Bool?
    var protection: Protection?
    var connected = false
    var frames = 0
    var controller = "未準備"
    var composition = "未開始"
    var retries = 0
    var failure: String?
    var lastError: String?
    var gate: Gate {
        if external == true { return .refuse("AVPlayerが外部再生中です。外部再生を終了してください。") }
        if obscured == true { return .refuse("外部出力の保護要件を満たさないため映像が非表示です。") }
        if protection == .protected { return .refuse("保護された映像のためコメントを合成できません。") }
        guard let item, item != .absent else { return .retry("AVPlayerに再生項目が接続されていません。") }
        if item == .failed { return .refuse("AVPlayerItemの再生準備に失敗しました。") }
        if item != .ready { return .retry("AVPlayerItemの準備が完了していません。") }
        if protection == .unavailable { return .retry("映像の保護状態を確認できませんでした。") }
        guard protection == .clear else { return .retry("映像の保護状態を確認中です。") }
        return .allow
    }

    mutating func begin(engine: String, source: String) {
        let last = lastError
        self = Self()
        lastError = last
        self.engine = engine
        self.source = source
        controller = "準備中"
    }
    mutating func fail(_ reason: String) {
        failure = reason
        lastError = reason
        controller = "失敗"
    }
    var summary: String {
        func flag(_ b: Bool?) -> String { b.map { $0 ? "有" : "無" } ?? "—" }
        var text = "PiP \(engine) \(source) \(controller) 再試行\(retries)\n"
        if let item {
            text += "\(item.rawValue) 外部\(flag(external)) 遮蔽\(flag(obscured)) \(protection?.rawValue ?? "—")\n"
        }
        text += "出力\(connected ? "接続" : "未接続") 映像\(frames)枚 \(composition)"
        if let lastError { text += "\n直近 \(lastError)" }
        return text
    }
}

// Independent of UIView / AVKit so timing permutations can be replayed.
// Inactive alone (e.g. Control Center) is never a trip to the background.
struct NCOPiPReturn {
    enum Phase { case idle, starting, playing, restoring, stopping }
    private(set) var phase = Phase.idle
    private(set) var background = false
    private(set) var trip = false
    private(set) var generation = 0
    var hidesInline: Bool { phase == .playing || phase == .restoring || phase == .stopping }
    mutating func begin() {
        guard phase == .idle else { return }
        generation &+= 1
        phase = .starting
        trip = background
    }
    mutating func didStart() {
        begin()
        if phase == .starting { phase = .playing }
    }
    mutating func didEnterBackground() {
        background = true
        if phase == .starting || phase == .playing || phase == .restoring { trip = true }
    }
    mutating func didActivate() { background = false }

    // A disabled switch consumes this return as well. Turning it back on in
    // the foreground must not end a manual PiP without another round trip.
    mutating func claim(enabled: Bool, foreground: Bool) -> Bool {
        guard phase == .playing, trip, !background, foreground else { return false }
        trip = false
        guard enabled else { return false }
        phase = .restoring
        return true
    }
    mutating func restored(_ token: Int, success: Bool, foreground: Bool) -> Bool {
        guard generation == token, phase == .restoring else { return false }
        guard success, foreground, !background else {
            phase = .playing
            if !foreground || background { trip = true }
            return false
        }
        phase = .stopping
        return true
    }
    mutating func willStop() {
        if phase != .idle { phase = .stopping }
        trip = false
    }
    mutating func end() {
        generation &+= 1
        phase = .idle
        trip = false
    }
}

// One owner for native, manual and prewarmed PiP. Obsolete timeouts and
// callbacks may not publish a sample into the next session.
struct NCOPiPSession {
    enum Action { case start, promote, replace, reject, stop }
    private(set) var token = UUID()
    private(set) var deadline = UUID()
    var native = false
    var starting = false
    var active = false
    var prepared = false
    var leaving = false
    var busy: Bool { starting || active || leaving }
    func action(warm: Bool, reusable: Bool) -> Action {
        if native { return .reject }
        if active { return warm ? .reject : .stop }
        if starting || leaving { return .reject }
        if prepared { return warm ? .reject : (reusable ? .promote : .replace) }
        return .start
    }
    mutating func begin(warm: Bool) {
        token = UUID()
        prepared = warm
        starting = !warm
    }
    mutating func nextDeadline() -> UUID { deadline = UUID(); return deadline }
    mutating func end() {
        let nativeOwner = native
        self = Self()
        native = nativeOwner
    }
}

// Strict allowlist for export. No title, account data, text, post identifier,
// URLs, file paths or arbitrary exception strings are accepted by this schema.
struct NCOStats: Codable {
    var entered = 0, continuing = 0, blockedLate = 0
    var prevented = 0, middleStarts = 0, redisplays = 0
    var lastDelayMS: Double?, clockErrorMS: Double?
    var reconstruction = "初回"
    var picture: NCOPiPStatus?
    var source = 0, window = 0
    var beforeNG: Int?, eligible: Int?, placed: Int?, generated: Int?
    var drawn = 0, pending = 0, capExcluded = 0, memoryExcluded = 0, adaptiveExcluded = 0
    var late = 0, rejected = 0, layoutPending = 0, failedPlans = 0
    var activeBytes = 0, cacheBytes = 0, budget = 0, inFlightBytes = 0
    var hitPercent: Double?, layoutMS: Double?, paintMS: Double?, sqliteMS: Double?
    var readySeconds = 0.0, ahead = 0, switches = 0, resets = 0
    var resetReason = "なし"
    var switchMS: Double?, windowTime: Double?
    var zeros = 0, slowWindows = 0
    var frameMS: Double?, worstMS: Double?, fps: Double?, minimum: Double?, low: Double?
    var missed = 0, limit = 0, effective = 0, target = 0, thermal = 0, load = 0
    var footprint: Int?, available: Int?
    var isPiP = false
    var media: Double = 0
    var rate: Double = 0
    var policy = 0
    var renderMeanMS: Double?, renderMaxMS: Double?
    var warmCostMS: Double?, warmFrames: Int?
    var planningComplete = false
    var loadName: String {
        policy == 4 ? "OFF" : "段階 \(load)"
    }

    func text(_ mode: Int) -> String {
        func f(_ n: Double?) -> String { n.map { String(format:"%.1f",$0) } ?? "—" }
        func mb(_ n: Int?) -> String { n.map { f(Double($0)/1048576) } ?? "—" }
        func count(_ n: Int?) -> String { n.map(String.init) ?? "—" }
        let visible = "\(drawn) / \(count(eligible))件"
        if mode <= 1 { return "\(f(fps))fps ｜ \(visible)" }
        var lines = [
            "FPS \(f(fps)) / \(target)   \(f(frameMS))ms",
            "表示 \(visible)   上限 \(limit) → \(effective)",
            "待ち \(pending)   メモリ制限 \(memoryExcluded)",
            "画像 \(mb(cacheBytes)) / \(mb(budget)) MiB",
            "配置先読み \(f(readySeconds))秒 ・ \(ahead)区間"
        ]
        if mode == 3 {
            lines += [
                "最低 \(f(minimum))   1% Low \(f(low))   落ち \(missed)",
                "描画平均/最大 \(f(renderMeanMS))/\(f(renderMaxMS)) ms",
                "元 \(source)   区間 \(window)   NG前 \(count(beforeNG))",
                "配置 \(count(placed))   画像済 \(count(generated))   計算待ち \(layoutPending)区間",
                "上限 \(capExcluded)   負荷 \(adaptiveExcluded)   遅延 \(late)   不可 \(rejected)",
                "使用 \(mb(footprint))   余裕 \(mb(available)) MiB",
                "画像使用中 \(mb(activeBytes)) MiB   ヒット \(f(hitPercent))%",
                "JS \(f(layoutMS))   画像 \(f(paintMS))   DB \(f(sqliteMS)) ms",
                "切替 \(switches)回 \(f(switchMS))ms   全消失 \(zeros)",
                "リセット \(resets)回 \(resetReason)",
                "新規 \(entered) 継続 \(continuing) 遅着除外 \(blockedLate)",
                "途中防止 \(prevented) 途中出現 \(middleStarts) 再表示 \(redisplays)",
                "初動 \(f(lastDelayMS))ms 時刻差 \(f(clockErrorMS))ms",
                "再構築 \(reconstruction)",
                picture?.summary ?? "",
                "負荷 \(loadName)   熱 \(thermal)   PiP準備 \(f(warmCostMS))ms"
            ]
        }
        return lines.joined(separator:"\n")
    }
}

struct NCOFrameMeter {
    private var delta: [Double] = []
    private var previous = 0.0
    private var sum = 0.0, render = 0.0, maximum = 0.0
    private var count = 0
    private var largest = 0.0, second = 0.0
    private var missed = 0
    private mutating func resetWindow() {
        delta.removeAll(keepingCapacity:true)
        sum = 0; render = 0; maximum = 0; count = 0
        largest = 0; second = 0; missed = 0
    }
    mutating func recordRender(_ ms: Double) {
        render += ms
        maximum = max(ms,maximum)
        count += 1
    }
    mutating func update(_ now: Double, target: Int, stats: inout NCOStats) -> Bool {
        defer { previous = now }
        guard previous > 0, now > previous, now-previous < 2 else {
            resetWindow()
            return false
        }
        let dt = now-previous
        sum += dt
        delta.append(dt)
        if dt > largest { second = largest; largest = dt }
        else if dt > second { second = dt }
        missed += max(0,Int((dt*Double(target)).rounded())-1)
        guard sum >= 1 else { return false }
        let n = max(1,(delta.count+99)/100)
        stats.frameMS = 1000*sum/Double(delta.count)
        stats.fps = Double(delta.count)/sum
        stats.minimum = 1/largest
        stats.worstMS = largest*1000
        // Up to 200 samples the slowest 1% is just one or two frames.
        let tail = n == 1 ? largest : n == 2 ? largest+second : delta.sorted(by:>).prefix(n).reduce(0,+)
        stats.low = Double(n)/tail
        stats.missed = missed
        stats.renderMeanMS = count > 0 ? render/Double(count) : nil
        stats.renderMaxMS = count > 0 ? maximum : nil
        resetWindow()
        return true
    }
}

@MainActor
final class NCODiagnostics {
    static let shared = NCODiagnostics()
    private var samples: [NCOStats] = []
    private var next = 0
    var warmCost: Double?
    var warmFrames = 0
    var picture = NCOPiPStatus()
    func append(_ stats: NCOStats) {
        var stats = stats
        stats.picture = picture
        if samples.count < 300 { samples.append(stats) }
        else { samples[next] = stats; next = (next+1)%300 }
    }
    func export() -> Data? {
        guard !samples.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted,.sortedKeys]
        var rows = Array(samples[next...] + samples[..<next])
        // Also capture an error that arrived between the last HUD sample and export.
        if let error = picture.lastError, rows.last?.picture?.lastError != error {
            rows[rows.count-1].picture = picture
        }
        return try? encoder.encode(rows)
    }
    func clear() { samples.removeAll(); next = 0; warmFrames = 0; warmCost = nil; picture.lastError = nil; picture.failure = nil }
}
