import Foundation

#if os(iOS) || os(macOS) || NCO_REPLAY
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Each post belongs to exactly one 8 s segment. A slice also carries
// collision history, never additional drawable copies of earlier posts.
private struct NCOInputSlice: Equatable, Sendable {
    let bucket: Int
    let rows: ArraySlice<NCOComment>
    let raw: ArraySlice<NCOComment>?
    let options: NCOPCOptions

    init(_ feed: NCOFeed, _ bucket: Int, _ options: NCOPCOptions, audit: Bool) {
        let base = Double(bucket*8)
        func slice(_ rows: [NCOComment]) -> ArraySlice<NCOComment> {
            rows[rows.firstIndex(atOrAfter:base-12)..<rows.firstIndex(atOrAfter:base+8)]
        }
        self.bucket = bucket
        self.options = options
        rows = slice(feed.rows)
        raw = audit ? feed.beforeNG.map(slice) : nil
    }

    // Run on the generic executor, including grouping, sorting and ID mapping.
    func build() async -> NCOGroupData? {
        guard let result = await make(rows) else { return nil }
        var before: [NCOCue]?
        if let raw, !raw.elementsEqual(rows) {
            before = await make(raw)?.cues
            if before == nil { return nil }
        }
        return NCOGroupData(cues:result.cues,raw:before,layoutMS:result.ms)
    }

    private func make(_ input: ArraySlice<NCOComment>) async -> (cues:[NCOCue],ms:Double?)? {
        let base = bucket*800
        var start = input.firstIndex { Int(($0.time*1000).rounded()) >= base*10 } ?? input.endIndex
        var cues: [NCOCue] = []
        var ms: Double?
        while start < input.endIndex {
            if Task.isCancelled { return nil }
            // Never truncate the tail of a busy segment. Split only if needed.
            let end = min(input.endIndex,start+1600)
            let low = max(input.startIndex,end-2400)
            let batch = Array(input[low..<end])
            let (plan,timing) = await NCOPCPlanner.shared.measured(batch,options)
            guard !Task.isCancelled, let plan else { return nil }
            if let timing { ms = (ms ?? 0)+timing }
            for s in plan.sprites where s.v >= base && s.v < base+800 && s.index >= start-low {
                guard batch.indices.contains(s.index) else { continue }
                cues.append(NCOCue(id:batch[s.index].id,s:s,events:plan.events))
            }
            start = end
        }
        return (cues,ms)
    }
}

private struct NCOGroupData: Sendable {
    let cues: [NCOCue]
    let raw: [NCOCue]?
    let layoutMS: Double?
}

private struct NCOCue: Sendable {
    let id: String
    let s: NCOPCPlan.Sprite
    let events: [[Int]]
    func mask(_ t: Double) -> Int {
        if events.isEmpty { return 0 }
        return events.last(where:{ Double($0[0]) <= t })?[1] ?? 0
    }
}

// A texture has a single owner, shared across segments. It is never keyed by
// the post ID. Equal shaped glyphs with equal paint attributes share pixels.
private struct NCOImageKey: Hashable, Sendable {
    let runs: [NCOPCPlan.Run]
    let width, height, padding, top, box, pixels: Double
    let background, border: String?
    let style: NCOPCOptions
    init(_ s: NCOPCPlan.Sprite, pixels: Double, style: NCOPCOptions) {
        runs = s.runs; width = s.width; height = s.h; padding = s.pad
        top = s.top; box = s.height; background = s.background; border = s.border
        self.pixels = pixels; self.style = style
    }
    var cost: Int? {
        let w = ceil((width+padding*2)*pixels)
        let h = ceil((height+padding*2)*pixels)
        guard w > 0, h > 0, w <= 16384, h <= 8192, w*h <= 5_000_000 else { return nil }
        return ((Int(w)+15)/16)*64*Int(h)
    }
}

private final class NCOTile {
    let key: NCOImageKey
    let cost: Int
    var image: CGImage?
    var lastUse = 0, pin = -2
    var inFlight = false, invalid = false, retired = false
    var due = -Double.infinity
    init(_ key: NCOImageKey) {
        self.key = key
        cost = key.cost ?? 0
        invalid = cost == 0
    }
}

private final class NCOItem {
    let cue: NCOCue
    var tile: NCOTile?
    var previous: NCOTile?
    var start = 0.0, end = 0.0, left = 0.0
    // Admission lives on the bounded segment, never in an episode-wide set.
    enum Admission { case undecided, selected, limit, load, missed }
    var admission = Admission.undecided
    var epoch = -1
    var prevented = false
    var canRestore = false
    var shown = -2
    init(_ cue: NCOCue, speed: Double) {
        self.cue = cue
        timing(speed)
    }
    func timing(_ speed: Double) {
        let s = cue.s
        var a = Double(s.start), b = Double(s.end)
        if s.dx < 0 {
            a = max(a,(1920-s.x)/s.dx)
            b = min(b,(-s.width-s.x)/s.dx)
        }
        start = Double(s.v)+a/speed
        end = Double(s.v)+b/speed
    }
}

private final class NCOGroup {
    let input: NCOInputSlice
    var ordered: [NCOItem]
    let raw: [NCOCue]?
    private var cursor = 0
    private var last = -Double.infinity
    var current: [NCOItem] = []

    init(_ input: NCOInputSlice, _ data: NCOGroupData, speed: Double, old: NCOGroup?, frame: Int) {
        self.input = input
        raw = data.raw
        var live: [String:NCOItem] = [:]
        if let old {
            for item in old.current { live[item.cue.id] = item }
        }
        let sameStyle = old?.input.options == input.options
        ordered = data.cues.map { cue in
            if let existing = live[cue.id], cue.s.v == existing.cue.s.v {
                // Appending posts can change random overflow positions. Let
                // the original item finish its own path on ordinary refresh.
                if sameStyle && cue.s.runs == existing.cue.s.runs { return existing }
                let new = NCOItem(cue,speed:speed)
                new.previous = existing.tile?.image == nil ? existing.previous : existing.tile
                new.shown = existing.shown
                new.admission = existing.admission
                new.epoch = existing.epoch
                new.prevented = existing.prevented
                new.canRestore = existing.canRestore
                return new
            }
            return NCOItem(cue,speed:speed)
        }
        ordered.sort { $0.start < $1.start }
    }

    func retime(_ speed: Double) {
        for item in ordered { item.timing(speed) }
        ordered.sort { $0.start < $1.start }
        rewind()
    }
    func rewind() { cursor = 0; current.removeAll(keepingCapacity:true); last = -.infinity }
    func advance(_ tick: Double) {
        if tick < last { rewind() }
        last = tick
        current.removeAll { $0.end <= tick }
        while cursor < ordered.count && ordered[cursor].start <= tick {
            let item = ordered[cursor]
            if item.end > tick { current.append(item) }
            cursor += 1
        }
    }
    var nextStart: Double { cursor < ordered.count ? ordered[cursor].start : .infinity }

    func upcoming(until tick: Double, _ visit: (NCOItem)->Bool) {
        var index = cursor
        while index < ordered.count && ordered[index].start <= tick {
            if !visit(ordered[index]) { break }
            index += 1
        }
    }
}

private struct NCOPaintJob: @unchecked Sendable {
    let s: NCOPCPlan.Sprite
    let tile: NCOTile
    // Background workers only read immutable key data. The image is
    // published to the main actor after the entire small batch completes.
    static func run(_ jobs: [Self]) async -> NCOImages {
        let begin = ProcessInfo.processInfo.systemUptime
        var result: [CGImage?] = []
        for job in jobs {
            if Task.isCancelled { break }
            let key = job.tile.key
            result.append(autoreleasepool { NCOPCPaint.image(job.s,key.style,key.pixels) })
        }
        return NCOImages(values:result,ms:(ProcessInfo.processInfo.systemUptime-begin)*1000)
    }
}
private struct NCOImages: @unchecked Sendable {
    let values: [CGImage?]
    let ms: Double
}

@MainActor
private final class NCOImagePool {
    private var tiles: [NCOImageKey:NCOTile] = [:]
    private var jobs: [NCOPaintJob] = []
    private var worker: Task<Void,Never>?
    private var token = 0
    private var refresh = -Double.infinity
    private var warningUntil = -Double.infinity
    private var lastTrim = -Double.infinity
    private var trimFrame = -100
    private var hits = 0, lookups = 0
    private var used = 0, reserved = 0
    private var limit = 0, pins = 0
    private var batch = 0
    private var now = 0.0
    private var tick = 0.0
    private var mode = -1
    private var lastMB = 0
    private var wasWarm = false
    private var memory = NCOMemory.sample(footprint:false)
    private(set) var revision = 0
    private var paintMS: Double?
    var busy: Bool { worker != nil }
    var frame = 0

    func pressure() {
        warningUntil = ProcessInfo.processInfo.systemUptime+12
        refresh = -.infinity
        cancel()
        evict(to:0)
    }
    func cancel() {
        token += 1
        worker?.cancel(); worker = nil
        for job in jobs { job.tile.inFlight = false }
        jobs.removeAll(keepingCapacity:true)
        reserved = 0
        revision += 1
    }
    func suspend() {
        cancel()
        evict(to:0) // keep pinned glyphs for a quick return
    }
    func clear() {
        cancel()
        tiles.removeAll()
        used = 0
        pins = 0
    }

    func begin(_ style: NCOAppearance, pip: Bool, warming: Bool, pressure: Int, tick: Double) {
        self.tick = tick
        frame += 1
        pins = 0
        now = ProcessInfo.processInfo.systemUptime
        batch = warming ? 64 : max(8,48-4*pressure)
        if now-refresh > 1 || mode != style.memoryMode || lastMB != style.memoryMB || wasWarm != warming {
            refresh = now; mode = style.memoryMode; lastMB = style.memoryMB; wasWarm = warming
            memory = NCOMemory.sample(footprint:style.monitor >= 3 && !warming)
            limit = memory.budget(mode:mode,custom:lastMB,used:used,pip:pip,warming:warming,warning:now<warningUntil)
            if used+reserved > limit { evict(to:max(0,limit-reserved)) }
            // Prune metadata as well as bitmaps on long sessions.
            if tiles.count > 2048 {
                tiles = tiles.filter { _,tile in
                    let live = tile.image != nil || tile.inFlight || tile.lastUse >= frame-5
                    tile.retired = !live
                    return live
                }
            }
        }
    }

    private func evict(to target: Int, protectFor: Double? = nil) {
        lastTrim = now
        trimFrame = frame
        guard used > target else { return }
        // Bulk eviction is infrequent. No list rebuilds in the display loop.
        let cold = tiles.values.filter {
            $0.image != nil && $0.pin < frame-1 && !$0.inFlight &&
                (protectFor == nil || $0.due < tick-5 || $0.due > tick+(protectFor ?? 0))
        }
            .sorted { $0.lastUse < $1.lastUse }
        for tile in cold where used > target {
            tile.image = nil
            used -= tile.cost
        }
    }

    func tile(_ item: NCOItem, style: NCOPCOptions, pixels: Double) -> NCOTile {
        if let slot = item.tile, !slot.retired, slot.key.pixels == pixels, slot.key.style == style {
            return slot
        }
        let key = NCOImageKey(item.cue.s,pixels:pixels,style:style)
        let slot: NCOTile
        lookups += 1
        if let cached = tiles[key] {
            slot = cached
            if cached.image != nil || cached.inFlight { hits += 1 }
        } else {
            slot = NCOTile(key)
            tiles[key] = slot
        }
        if item.tile?.image != nil { item.previous = item.tile }
        item.tile = slot
        return slot
    }
    func pin(_ tile: NCOTile) {
        if tile.pin != frame { pins += tile.cost }
        tile.pin = frame
        tile.lastUse = frame
    }

    enum Outcome { case available, waiting, memory, invalid }
    var hasRoom: Bool { worker == nil && jobs.count < batch }
    func request(_ slot: NCOTile, _ sprite: NCOPCPlan.Sprite, visible: Bool) -> Outcome {
        if slot.invalid { return .invalid }
        if slot.image != nil { return .available }
        if slot.inFlight { return .waiting }
        // A wide title about to enter must not wait behind smaller glyphs
        // several seconds out. Protect pinned and equally imminent work.
        let imminent = !visible && slot.due <= tick+50
        let ceiling = visible ? limit : (imminent ? limit*98/100 : min(limit*9/10,limit*2/3+pins))
        if used+reserved+slot.cost > ceiling && (frame-trimFrame >= 4 || now-lastTrim > 0.10) {
            let slack = imminent ? slot.cost : max(slot.cost,limit/5)
            evict(to:max(0,ceiling-reserved-slack),protectFor:visible ? nil : (imminent ? 50 : 650))
        }
        guard used+reserved+slot.cost <= ceiling else { return .memory }
        guard hasRoom else { return .waiting }
        reserved += slot.cost
        slot.inFlight = true
        slot.lastUse = frame
        jobs.append(NCOPaintJob(s:sprite,tile:slot))
        return .waiting
    }

    func end(warm: Bool, stats: inout NCOStats) {
        stats.cacheBytes = used; stats.budget = limit; stats.activeBytes = pins
        stats.inFlightBytes = reserved; stats.available = memory.available; stats.footprint = memory.footprint
        stats.hitPercent = lookups > 0 ? Double(hits)*100/Double(lookups) : nil
        stats.paintMS = paintMS
        guard worker == nil, !jobs.isEmpty else { return }
        let current = token
        let work = jobs
        worker = Task(priority:warm ? .utility : .userInitiated) { [weak self] in
            let result = await NCOPaintJob.run(work)
            guard let self, !Task.isCancelled, current == self.token else { return }
            for (job,image) in zip(work,result.values) {
                let tile = job.tile
                tile.inFlight = false
                if let image {
                    tile.image = image
                    self.used += tile.cost
                } else { tile.invalid = true }
            }
            self.paintMS = result.ms
            self.reserved = 0
            self.worker = nil
            self.jobs.removeAll(keepingCapacity:true)
            self.revision += 1
        }
    }
}

// Two generations may coexist while a changed segment is being planned.
// Only a completed result can replace the published one.
@MainActor
final class NCOPCScene {
    private var feed = NCOFeed()
    private var groups: [Int:NCOGroup] = [:]
    private var pending: [Int:Task<Void,Never>] = [:]
    private var requested: [Int:NCOInputSlice] = [:]
    private var pendingID: [Int:Int] = [:]
    private var serial = 0
    private var retryAfter = -Double.infinity
    private let pool = NCOImagePool()
    private var changed = true
    private var reconsider = true
    private var visible: [NCOItem] = []
    private let pip: Bool
    private var previous = -Double.infinity
    private var lastBand = 0
    private var lastFar = 0
    private var speed = 1.0
    private var lastOptions: NCOPCOptions?
    private var audit = false
    private var lastPrefetch = -Double.infinity
    private var lastConsulted = 0
    private var stateRevision = 0
    private var age = 0
    private var blank = false
    // Stable intervals have no entries, exits, script events or partial
    // admission. Only interpolate coordinates and advance LRU pins.
    private var stableUntil = -Double.infinity
    private var epoch = 0
    private var anchor: Double?
    private var lastSize = CGSize.zero
    private var lastStyle: NCOAppearance?
    private var lastWarm = false
    private var stableRevision = -1
    private var stablePixels = 0.0
    private var stableSpan = 0...0
    private(set) var stats = NCOStats()
    var revision: Int { stateRevision + pool.revision }
    var isPreparing: Bool { stats.layoutPending > 0 || (stats.drawn == 0 && stats.late > 0) }
    var isIdle: Bool { !pool.busy && pending.isEmpty }
    init(pip: Bool = false) { self.pip = pip; stats.isPiP = pip }

    // Rebuilding visibility is independent of layout/texture lifetime.
    func reconstruct(_ reason: String) {
        epoch += 1
        anchor = nil
        stableUntil = -.infinity
        stateRevision += 1
        stats.reconstruction = reason
    }

    func update(_ next: NCOFeed) {
        guard feed.revision != next.revision else { return }
        if feed.total == 0 && next.total > 0 { reconstruct("初回データ") }
        else if previous.isFinite, let oldCenter = feed.center, let newCenter = next.center,
                (previous < oldCenter-24 || previous > oldCenter+56),
                !NCOFeed.needsWindow(previous,newCenter) { reconstruct("シーク先の読込") }
        feed = next
        stats.source = next.total
        stats.window = next.beforeNG?.count ?? next.rows.count
        stats.sqliteMS = next.sqlMS
        stats.windowTime = next.center
        stateRevision += 1
        changed = true
    }
    private func cancel(_ b: Int) {
        pending.removeValue(forKey:b)?.cancel()
        pendingID[b] = nil
        requested[b] = nil
    }
    func reset(_ reason: String = "終了") {
        for b in pending.keys { cancel(b) }
        groups.removeAll(); requested.removeAll()
        pool.clear()
        visible.removeAll()
        previous = -.infinity
        reconstruct(reason)
        stats.resets += 1; stats.resetReason = reason
        changed = true
        stateRevision += 1
    }
    // Preserve the feed and nearby layouts without keeping speculative
    // raster work alive under PiP. No pressure penalty on the next frame.
    func suspendInline() {
        guard !pip else { return }
        for b in pending.keys { cancel(b) }
        pool.suspend()
        changed = true
        stableUntil = -.infinity
    }
    func memoryWarning() {
        pool.pressure()
        for b in groups.keys where b > lastBand+1 || b < lastBand-1 { groups[b] = nil; cancel(b) }
        for b in pending.keys where b > lastBand+1 || b < lastBand-1 { cancel(b) }
        Task { await NCOPCPlanner.shared.purge() }
        retryAfter = ProcessInfo.processInfo.systemUptime+10
        changed = true
    }

    private func prepare(_ b: Int, near: Bool, options: NCOPCOptions, warm: Bool) {
        if !reconsider && requested[b] != nil { return }
        if let high = feed.upper, Double(b*8) >= high { return }
        let input = NCOInputSlice(feed,b,options,audit:audit)
        if requested[b] == input { return }
        cancel(b)
        requested[b] = input
        if groups[b]?.input == input { return }
        if input.rows.isEmpty && (input.raw?.isEmpty ?? true) {
            groups[b] = NCOGroup(input,NCOGroupData(cues:[],raw:nil,layoutMS:nil),speed:speed,old:nil,frame:pool.frame)
            return
        }
        serial += 1
        let serial = self.serial
        pendingID[b] = serial
        pending[b] = Task(priority:near && !warm ? .userInitiated : .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            let built = await input.build()
            guard let self, !Task.isCancelled, self.pendingID[b] == serial else { return }
            self.pending[b] = nil
            self.pendingID[b] = nil
            guard let built else {
                self.requested[b] = nil
                self.stats.failedPlans += 1
                self.retryAfter = ProcessInfo.processInfo.systemUptime+1
                self.stateRevision += 1
                return
            }
            if let ms = built.layoutMS { self.stats.layoutMS = ms }
            let start = ProcessInfo.processInfo.systemUptime
            self.groups[b] = NCOGroup(input,built,speed:self.speed,old:self.groups[b],frame:self.pool.frame)
            self.stats.switchMS = (ProcessInfo.processInfo.systemUptime-start)*1000
            self.stats.switches += 1
            self.stateRevision += 1
        }
    }

    private func schedule(t: Double, rate: Double, config: NCOPCOptions, monitor: Bool, warm: Bool, pressure: Int) -> ClosedRange<Int> {
        let at = Int(floor(t/8))
        let low = Int(floor((t-max(9,4.25/speed))/8))
        let near = Int(floor((t+2/speed)/8))
        let now = ProcessInfo.processInfo.systemUptime
        let seek = previous.isFinite && (t < previous-0.08 || t-previous > (warm ? 4 : 0.8))
        let stalled = now < retryAfter
        let look = warm || stalled ? 1 : max(2,Int(ceil(2*min(2.5,max(1,rate)))) - pressure/4)
        let high = max(near,at+look)
        if seek {
            for b in pending.keys { cancel(b) }
            for group in groups.values { group.rewind() }
            pool.cancel()
            lastPrefetch = -.infinity
        }
        previous = t
        if !stalled && retryAfter.isFinite { changed = true; retryAfter = -.infinity }
        if changed || seek || lastBand != at || lastFar != high || lastConsulted != low ||
           config != lastOptions || audit != monitor {
            for b in requested.keys where b < low || b > high { cancel(b) }
            for b in groups.keys where b < low || b > high { groups[b] = nil }
            reconsider = changed || config != lastOptions || audit != monitor
            audit = monitor
            // On a seek, issue work for the playhead before prefetch.
            prepare(at,near:true,options:config,warm:warm)
            for b in stride(from:at-1,through:low,by:-1) { prepare(b,near:true,options:config,warm:warm) }
            if high > at {
                for b in (at+1)...high { prepare(b,near:b<=near,options:config,warm:warm) }
            }
            lastBand = at; lastFar = high; lastConsulted = low
            lastOptions = config; changed = false
        }
        var end = at
        if high > at {
            for b in (at+1)...high {
                guard groups[b] != nil, pending[b] == nil else { break }
                end = b
            }
        }
        stats.ahead = end-at
        stats.readySeconds = groups[at] == nil ? 0 : max(0,Double((end+1)*8)-t)
        return low...near
    }

    func render(at t: Double, size: CGSize, style: NCOAppearance,
                resolution: Double, cap: Int, opacity: Double, rate: Double,
                pressure: Int, warming: Bool = false, emit: (String,NCOPiPImage)->Void) {
        guard t.isFinite, abs(t)<1000000 else { return }
        let scale = min(Double(size.width)/1920,Double(size.height)/1080)
        let pixels = scale*resolution
        guard pixels > 0 else { return }
        let config = NCOPCOptions(scale:style.scale,stroke:style.stroke,keepCA:style.keepCA,
                                  font:style.font,weight:style.weight,outline:style.outline,shadow:style.shadow)
        if speed != max(0.25,style.speed) {
            speed = max(0.25,style.speed)
            for group in groups.values { group.retime(speed) }
            changed = true
        }
        if previous.isFinite {
            if t < previous-0.08 || t-previous > (warming ? 4 : 0.8) { reconstruct("シーク") }
            else if warming != lastWarm { reconstruct("PiP移行") }
            else if size != lastSize || stablePixels != pixels { reconstruct("画面サイズ") }
            else if let old = lastStyle, old.limit != style.limit || old.speed != style.speed ||
                      old.delay != style.delay || lastOptions != config { reconstruct("表示設定") }
        }
        lastWarm = warming
        lastSize = size
        lastStyle = style
        let forward = t >= previous && !changed &&
            lastOptions == config && audit == (style.monitor >= 2)
        let priorTick = previous*100
        let span = schedule(t:t,rate:rate,config:config,monitor:style.monitor>=2,warm:warming,pressure:pressure)
        let tick = t*100
        pool.begin(style,pip:pip,warming:warming,pressure:pressure,tick:tick)
        let frame = pool.frame
        if anchor == nil || warming { anchor = tick }
        stats.entered = 0
        stats.continuing = 0
        let ox = (Double(size.width)-scale*1920)/2
        let oy = (Double(size.height)-scale*1080)/2
        defer {
            prefetch(t,from:span.lowerBound,rate:rate,pressure:pressure,warming:warming,
                     config:config,pixels:pixels)
            pool.end(warm:warming,stats:&stats)
        }
        if forward && stableRevision == stateRevision && tick < stableUntil &&
           stablePixels == pixels && stableSpan == span && stats.effective == cap && !warming {
            stats.continuing = visible.count
            stats.limit = style.limit; stats.effective = cap
            for item in visible {
                // A visible tile was pinned on the preceding frame, so it
                // survives a warning. Re-evaluate if that ever changes.
                guard let tile = item.tile, let image = tile.image else {
                    stableUntil = -.infinity
                    continue
                }
                let s = item.cue.s
                let left = s.x+s.dx*((tick-Double(s.v))*speed)
                let rect = CGRect(x:ox+(left-s.pad)*scale,y:oy+(s.y-s.top-s.pad)*scale,
                                  width:Double(image.width)/resolution,height:Double(image.height)/resolution)
                pool.pin(tile)
                item.shown = frame
                emit(item.cue.id,NCOPiPImage(image:image,rect:rect,alpha:s.alpha*opacity))
            }
            return
        }
        var until = Double.infinity
        visible.removeAll(keepingCapacity:true)
        var raw = 0, continuing = 0, pending = 0, ready = 0
        let checkRaw = audit && feed.beforeNG != nil
        for b in span {
            guard let group = groups[b] else { pending += 1; continue }
            group.advance(tick)
            until = min(until,group.nextStart)
            let before = visible.count
            for item in group.current {
                if !item.cue.events.isEmpty { until = -.infinity }
                guard let x = item.cue.s.position(tick:tick,speed:speed,mask:item.cue.mask(tick)) else {
                    until = -.infinity
                    continue
                }
                until = min(until,item.end)
                item.left = x
                visible.append(item)
                if item.epoch != epoch {
                    item.epoch = epoch
                    item.admission = .undecided
                    item.prevented = false
                    item.canRestore = false
                }
                if item.admission == .selected { continuing += 1 }
                if item.tile?.image != nil { ready += 1 }
            }
            if checkRaw, let unfiltered = group.raw {
                until = -.infinity
                for cue in unfiltered where cue.s.position(tick:tick,speed:speed,mask:cue.mask(tick)) != nil { raw += 1 }
            } else { raw += visible.count-before }
        }
        stats.layoutPending = pending
        stats.planningComplete = pending == 0
        stats.beforeNG = pending == 0 && (checkRaw || feed.beforeNG == nil) ? raw : nil
        stats.eligible = pending == 0 ? visible.count : nil
        stats.placed = visible.count
        stats.memoryExcluded = 0; stats.adaptiveExcluded = 0; stats.capExcluded = 0
        stats.drawn = 0; stats.late = 0; stats.rejected = 0
        stats.blockedLate = 0
        stats.limit = style.limit; stats.effective = cap
        // On a cold seek, current and adjacent segments can finish in any
        // order. Commit the restored subset once all relevant groups exist.
        // A normal refresh keeps drawing from the published groups.
        if pending > 0 && anchor?.isFinite == true && !warming {
            stats.generated = ready
            stats.pending = 0
            stableUntil = -.infinity
            return
        }
        var slots = max(0,cap-continuing)
        var normal = max(0,style.limit-continuing)
        for item in visible {
            let existing = item.shown == frame-1
            let s = item.cue.s
            if item.admission == .undecided {
                // No queue: an entry sees capacity once, even if its image
                // was not ready yet. An intentional restore is a new epoch.
                item.canRestore = warming || (anchor.map { item.start <= $0 } ?? false)
                if normal == 0 { item.admission = .limit }
                else if slots == 0 { item.admission = .load }
                else { item.admission = .selected; slots -= 1 }
                normal = max(0,normal-1)
            }
            if item.admission != .selected {
                switch item.admission {
                case .limit: stats.capExcluded += 1
                case .load: stats.adaptiveExcluded += 1
                default: stats.blockedLate += 1
                }
                if !item.prevented && slots > 0 {
                    stats.prevented += 1
                    item.prevented = true
                }
                continue
            }
            // Small grace for a raster job, bounded in both time and
            // distance. A delayed plan can never enter at the centre.
            let delay = max(0,tick-item.start)
            let atEdge = delay <= 4 && (s.dx == 0 || 1920-item.left <= 48)
            if !existing && !item.canRestore && !warming && !atEdge {
                item.admission = .missed
                item.prevented = true
                stats.prevented += 1
                stats.blockedLate += 1
                slots += 1
                normal += 1
                continue
            }
            let tile = pool.tile(item,style:config,pixels:pixels)
            let state: NCOImagePool.Outcome
            if tile.image != nil {
                state = .available
                if item.previous != nil { item.previous = nil }
            } else {
                state = pool.request(tile,s,visible:true)
            }
            let imageTile = tile.image != nil ? tile : item.previous
            guard let imageTile, let image = imageTile.image else {
                switch state {
                case .memory: stats.memoryExcluded += 1
                case .invalid: stats.rejected += 1
                default: stats.late += 1
                }
                continue
            }
            if existing { stats.continuing += 1 }
            else {
                stats.entered += 1
                if item.shown >= 0 { stats.redisplays += 1 }
                if !item.canRestore && !warming {
                    stats.lastDelayMS = delay*10
                    if s.dx < 0 && item.start < priorTick-0.00001 { stats.middleStarts += 1 }
                }
            }
            item.canRestore = false
            if imageTile !== tile { until = -.infinity }
            pool.pin(imageTile)
            item.shown = frame
            let factor = scale/imageTile.key.pixels
            let rect = CGRect(x:ox+(item.left-s.pad)*scale,y:oy+(s.y-s.top-s.pad)*scale,
                              width:Double(image.width)*factor,height:Double(image.height)*factor)
            emit(item.cue.id,NCOPiPImage(image:image,rect:rect,alpha:s.alpha*opacity))
            stats.drawn += 1
        }
        stats.generated = max(ready,stats.drawn)
        stats.pending = stats.late + stats.memoryExcluded
        let empty = stats.drawn == 0 && visible.count > stats.capExcluded+stats.adaptiveExcluded
        if empty && !blank { stats.zeros += 1 }
        blank = empty
        if pending == 0 && !warming { anchor = -.infinity }
        stableUntil = pending == 0 && stats.pending == 0 && stats.rejected == 0 ? until : -.infinity
        // Keep just the admitted subset for the interpolation fast path.
        // Denied items remain in group.current until their actual exit.
        if stats.drawn != visible.count { visible.removeAll { $0.shown != frame } }
        stablePixels = pixels
        stableSpan = span
        stableRevision = stateRevision
    }

    private func prefetch(_ t: Double, from first: Int, rate: Double, pressure: Int, warming: Bool,
                          config: NCOPCOptions, pixels: Double) {
        let tick = t*100
        // Prepare nearby textures, not an entire segment of far-future bitmaps.
        // Each pass is bounded and display work always gets first choice.
        if pool.hasRoom && (warming || t-lastPrefetch > 0.07 || t < lastPrefetch || pool.revision != age) {
            age = pool.revision
            lastPrefetch = t
            let horizon = warming ? 1.1 : max(0.6,2.5-Double(pressure)*0.18)
            let until = tick+horizon*100*max(1,rate)
            for b in first...lastFar where pool.hasRoom {
                guard let group = groups[b] else { continue }
                group.upcoming(until:until) { item in
                    if item.end < tick { return true }
                    let tile = pool.tile(item,style:config,pixels:pixels)
                    if tile.due < tick || tile.due > item.start { tile.due = item.start }
                    tile.lastUse = pool.frame
                    if tile.image == nil { _ = pool.request(tile,item.cue.s,visible:false) }
                    return pool.hasRoom
                }
            }
        }
    }
}
#endif
