#if os(iOS)
import SwiftUI
import UIKit
import QuartzCore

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
}

struct NCOOverlay: View {
    let episode: NCOEpisode
    let engine: any PlaybackEngine
    let filled: Bool
    let cues: [SubtitleCue]
    let subtitleDelay: Double
    @AppStorage("nco.on") private var enabled = true
    @AppStorage("nco.auto") private var auto = true
    @AppStorage("nco.source") private var source = NCOSource.video
    @AppStorage("nco.opacity") private var opacity = 0.9
    @AppStorage("nco.scale") private var scale = 1.0
    @AppStorage("nco.speed") private var speed = 1.0
    @AppStorage("nco.limit") private var limit = 50
    @AppStorage("nco.overlap") private var overlap = false
    @AppStorage("nco.full") private var full = false
    @AppStorage("nco.spacing") private var spacing = 3.0
    @AppStorage("nco.quality") private var quality = 3
    @AppStorage("nco.fps") private var fps = 0
    @AppStorage("nco.showFPS") private var showFPS = false
    @AppStorage("nco.font") private var font = 0
    @AppStorage("nco.weight") private var weight = 2
    @AppStorage("nco.outline") private var outline = 6.0
    @AppStorage("nco.shadow") private var shadow = 0.0

    @AppStorage("nco.v7.placement") private var mode = NCOPlacementMode.pc
    @AppStorage("nco.upper") private var upper = 0.22
    @AppStorage("nco.lower") private var lower = 0.22
    @AppStorage("nco.fixedOverlap") private var fixedOverlap = true
    @AppStorage("nco.bars") private var bars = false
    @AppStorage("nco.keepCA") private var keepCA = false
    @AppStorage("nco.stroke") private var stroke = 0.35
    @AppStorage("nco.randomness") private var randomness = 0.8
    @AppStorage("nco.tolerance") private var tolerance = 1.0
    @AppStorage("nco.coverage") private var coverage = 1.0
    @AppStorage("nco.adaptive") private var adaptive = true
    @AppStorage("nco.easy") private var easy = true
    @AppStorage("nco.words") private var words = ""
    @AppStorage("nco.users") private var users = ""
    @AppStorage("nco.revision") private var revision = 0
    @AppStorage private var delay: Int
    @AppStorage private var seriesDelay: Int
    @AppStorage("nco.shiftRevision") private var shiftRevision = 0
    @State private var showHint = false
    @State private var record: NCORecord?
    @State private var rows: [NCOComment] = []
    @State private var generation = UUID()
    @State private var archiveRevision = 0

    init(episode: NCOEpisode, engine: any PlaybackEngine, filled: Bool, cues: [SubtitleCue], subtitleDelay: Double) {
        self.cues = cues
        self.subtitleDelay = subtitleDelay
        self.episode = episode
        self.engine = engine
        self.filled = filled
        _delay = AppStorage(wrappedValue: 0, episode.delayKey)
        _seriesDelay = AppStorage(wrappedValue: 0, episode.seriesDelayKey)
    }

    private var placement: NCOPlacementStyle {
        NCOPlacementStyle(mode:mode,randomness:randomness,tolerance:tolerance,coverage:coverage,
                          upper:upper,lower:lower,fixedOverlap:fixedOverlap)
    }

    private var appearance: NCOAppearance {
        NCOAppearance(scale: scale, speed: speed, limit: max(1, min(1000, limit)),
                      delay: Double(delay + seriesDelay) / 10, filled: filled || (bars && mode != .pc),
                      overlap: overlap, full: full, spacing: spacing, adaptive: adaptive,
                      quality: quality, fps: fps, showFPS: showFPS, font: font,
                      weight: weight, outline: outline, shadow: shadow, placement: placement,
                      keepCA:keepCA,stroke:stroke)
    }

    var body: some View {
        ZStack {
            NCOAutoPiP(episode:episode,engine:engine,cues:cues,subtitleDelay:subtitleDelay,
                       available:enabled && (record != nil || !rows.isEmpty),style:appearance,opacity:opacity,
                       filters:[words,users,String(easy),String(revision),String(shiftRevision),source.rawValue])
            if enabled && showHint {
                Text("コメントの候補を確認してください ・ 吹き出しを長押し")
                    .font(.caption).foregroundStyle(.white).padding(8).background(.black.opacity(0.7), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 60)
            }
            if enabled && (showFPS || !rows.isEmpty) {
                NCOCanvas(engine: engine, rows: rows, generation: generation,
                          style: appearance)
                    .opacity(opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: "\(episode.duration ?? 0)-\(enabled)-\(auto)-\(source.rawValue)-\(revision)") {
            showHint = false
            guard enabled else { return }
            let store = NCOStore.shared
            let cached = await store.read(episode)
            guard !Task.isCancelled else { return }
            let durationConflict = cached?.tracks.contains { track in
                guard track.inactive != true, track.verified, track.candidate.source == .video, let seconds = episode.duration else { return false }
                return abs(track.candidate.seconds - seconds) > 15
            } ?? false
            let recheck = cached?.legacy == true || durationConflict
            record = recheck ? nil : cached
            guard auto else { return }
            if let cached, !recheck {
                guard cached.candidate.when == nil, cached.candidate.source == .video,
                      cached.needsUpgrade || Date().timeIntervalSince(cached.saved) >= 86400 else { return }
            }
            if episode.duration == nil { try? await Task.sleep(nanoseconds: 2_000_000_000) }
            guard !Task.isCancelled else { return }
            let monitor = Task {
                guard NCOFetchOptions.preferences.boost else { return }
                var pages = -1
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    let state = await store.state(episode)
                    guard state.running else { return }
                    if state.total > 0 && (pages < 0 || state.pages - pages >= 10) {
                        if pages < 0 { record = await store.read(episode) }
                        pages = state.pages
                        archiveRevision += 1
                    }
                }
            }
            defer { monitor.cancel() }
            if let fresh = try? await store.refresh(episode, source: source, rematch: recheck), !Task.isCancelled {
                archiveRevision += 1
                record = fresh
            } else if !Task.isCancelled, record == nil {
                let status = await store.status(episode)
                if !status.1.isEmpty {
                    showHint = true
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    showHint = false
                }
            }
        }
        .task(id: FilterKey(date: record?.saved, words: words, users: users, revision: shiftRevision,
                            easy: easy, refresh: revision, archive: archiveRevision, enabled: enabled)) {
            guard enabled else { rows = []; return }
            let saved = record
            let filtered = await Self.filter(saved, episode, easy, words, users)
            guard !Task.isCancelled else { return }
            rows = filtered
            generation = UUID()
            let store = NCOStore.shared
            let info = await store.archiveInfo(episode)
            guard info.total > 0 else { return }
            let url = await store.archiveURL(episode)
            let shifts = Self.offsets(episode,saved,info)
            var center = -Double.infinity
            while !Task.isCancelled {
                let t = engine.currentTime - Double(delay + seriesDelay) / 10
                if t.isFinite && abs(t) < 1000000 && (t < center - 3 || t > center + 24) {
                    center = t
                    let window = await Self.window(url, t, shifts, easy, words, users, filtered)
                    guard !Task.isCancelled else { return }
                    rows = window
                    generation = UUID()
                }
                try? await Task.sleep(nanoseconds:250_000_000)
            }
        }
    }

    nonisolated static func offsets(_ episode: NCOEpisode, _ saved: NCORecord?, _ info: NCOArchiveInfo) -> [String:Double] {
        var shifts: [String: Double] = [:]
        if saved == nil { for key in info.sources.keys { shifts[key] = 0 } }
        for track in saved?.tracks ?? [] where track.inactive != true {
            let old = "nco.offset." + episode.key + "." + track.candidate.source.rawValue
            let prefs = UserDefaults.standard
            let shift = prefs.object(forKey: track.offsetKey(episode)) as? Int ?? prefs.integer(forKey:old)
            shifts[track.candidate.id] = Double(shift) / 10
        }
        return shifts
    }

    nonisolated static func window(_ url: URL, _ t: Double, _ shifts: [String:Double], _ easy: Bool,
                                            _ words: String, _ users: String, _ base: [NCOComment]) async -> [NCOComment] {
        guard FileManager.default.fileExists(atPath:url.path),
              let extra = try? NCOArchive(url).window(time:t,shifts:shifts,easy:easy) else { return base }
        let segment = base[base.firstIndex(atOrAfter:t-24)..<base.firstIndex(atOrAfter:t+38)]
        var ids = Set(segment.map(\.postKey))
        let unique = extra.filter { ids.insert($0.postKey).inserted }
        return (Array(segment) + unique.filtered(words: words, users: users)).sorted { ($0.time,$0.id) < ($1.time,$1.id) }
    }

    private struct FilterKey: Equatable {
        let date: Date?
        let words: String
        let users: String
        let revision: Int
        let easy: Bool
        let refresh: Int
        let archive: Int
        let enabled: Bool
    }

    nonisolated private static func filter(_ record: NCORecord?, _ episode: NCOEpisode, _ easy: Bool, _ words: String, _ users: String) async -> [NCOComment] {
        record?.timeline(episode, easy: easy).filtered(words: words, users: users) ?? []
    }
}

private struct NCOCanvas: UIViewRepresentable {
    let engine: any PlaybackEngine
    let rows: [NCOComment]
    let generation: UUID
    let style: NCOAppearance

    func makeUIView(context: Context) -> NCOSurface { NCOSurface() }

    func updateUIView(_ view: NCOSurface, context: Context) {
        view.configure(engine: engine, rows: rows, generation: generation, style: style)
    }

    static func dismantleUIView(_ view: NCOSurface, coordinator: ()) { view.stop() }
}

private final class NCOSurface: UIView {
    private struct Active {
        let path: NCOTrajectory
        let y: CGFloat
        let layer: CALayer
        let pixels: Int
    }

    private weak var engine: (any PlaybackEngine)?
    private var link: CADisplayLink?
    private var rows: [NCOComment] = []
    private var generation: UUID?
    private var style: NCOAppearance?
    private var active: [Active] = []
    private var positions = NCOPlacement()
    private let pc = NCOPCScene()
    private var pcLayers: [Int:CALayer] = [:]
    private var pcRevision = -1
    private var pixelCost = 0
    private var pressure = 0
    private var lastFrame: CFTimeInterval = 0
    private var cursor = 0
    private var last = -Double.infinity
    private var lastSize = CGSize.zero
    private var aspect = 16.0 / 9
    private var checked: CFTimeInterval = 0
    private let viewport = UIView()
    private let counter = UILabel()
    private var frames = 0
    private var period: CFTimeInterval = 0
    private var requested = 0
    private var clock = NCOPlaybackClock()
    private var pixelScale: CGFloat = 1
    private var pool: [CALayer] = []
    private let textures = NCOTextures()
    private let pixelLimit = ProcessInfo.processInfo.physicalMemory >= 7_000_000_000 ? 28_000_000 : 14_000_000

    private func recycle(_ layer: CALayer) {
        layer.removeFromSuperlayer()
        layer.contents = nil
        layer.opacity = 1
        if pool.count < 256 { pool.append(layer) }
    }

    @objc private func lowMemory() {
        textures.clear()
        pc.reset()
        pool.removeAll()
        pressure = 40
    }

    func configure(engine: any PlaybackEngine, rows: [NCOComment], generation: UUID, style: NCOAppearance) {
        guard self.engine !== engine || self.style != style || self.generation != generation else { return }
        if self.engine !== engine { clock = NCOPlaybackClock() }
        if self.style != style { textures.clear() }
        pc.reset()
        for layer in pcLayers.values { recycle(layer) }
        pcLayers.removeAll()
        for item in active { recycle(item.layer) }
        active.removeAll()
        self.engine = engine
        self.generation = generation
        self.rows = rows
        self.style = style
        last = -.infinity
        checked = 0
        counter.isHidden = !style.showFPS
        if viewport.superview == nil {
            viewport.clipsToBounds = true
            addSubview(viewport)
            textures.setBudget(pixelLimit * 2)
            counter.font = .monospacedDigitSystemFont(ofSize:12,weight:.semibold)
            counter.textColor = .white
            counter.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            counter.textAlignment = .center
            counter.layer.cornerRadius = 6
            counter.clipsToBounds = true
            addSubview(counter)
            NotificationCenter.default.addObserver(self,selector:#selector(lowMemory),
                name:UIApplication.didReceiveMemoryWarningNotification,object:nil)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stop()
        guard window != nil else { return }
        let display = CADisplayLink(target: self, selector: #selector(tick))
        requested = 0
        period = 0
        display.add(to: .main, forMode: .common)
        link = display
    }

    func stop() {
        link?.invalidate()
        link = nil
        pc.reset()
    }

    private func displayPC(_ t: Double, _ style: NCOAppearance, _ cap: Int) {
        if t == last, pcRevision == pc.revision, lastSize == viewport.bounds.size { return }
        last = t
        lastSize = viewport.bounds.size
        let parts = pc.parts(rows,at:t,size:lastSize,style:style,resolution:pixelScale,cap:cap,opacity:1)
        pcRevision = pc.revision
        let ids = Set(parts.map(\.id))
        for id in pcLayers.keys where !ids.contains(id) {
            if let layer = pcLayers.removeValue(forKey:id) { recycle(layer) }
        }
        for part in parts {
            let image = part.value
            let layer: CALayer
            if let current = pcLayers[part.id] {
                layer = current
            } else {
                layer = pool.popLast() ?? CALayer()
                layer.anchorPoint = .zero
                layer.contents = image.image
                layer.contentsScale = pixelScale
                layer.bounds = CGRect(origin:.zero,size:image.rect.size)
                layer.opacity = Float(image.alpha)
                viewport.layer.addSublayer(layer)
                pcLayers[part.id] = layer
            }
            if layer.position != image.rect.origin { layer.position = image.rect.origin }
        }
    }

    @objc private func tick() {
        guard let engine, let style, bounds.width > 0, bounds.height > 0 else { return }
        guard let link, let screen = window?.screen else { return }
        let playing = engine.timeControl == .playing
        let target = playing ? NCODisplayPolicy.fps(style.fps,maximum:screen.maximumFramesPerSecond) : 10
        if requested != target {
            requested = target
            let hz = Float(target)
            link.preferredFrameRateRange = CAFrameRateRange(minimum:min(30,hz),maximum:hz,preferred:hz)
            frames = 0
            period = link.timestamp
        }
        if style.showFPS {
            counter.frame = CGRect(x:safeAreaInsets.left + 10,y:safeAreaInsets.top + 8,width:146,height:25)
            frames += 1
            let elapsed = link.timestamp - period
            if elapsed >= 1 {
                let value = Int((Double(frames - 1) / elapsed).rounded())
                counter.text = "\(value) fps  •  \(active.count + pcLayers.count) 件"
                frames = 1
                period = link.timestamp
            }
        }
        let media = engine.currentTime
        guard media.isFinite else { return }
        let now = link.targetTimestamp
        let t = clock.sample(media:media,now:now,rate:Double(engine.rate),playing:playing) - style.delay
        let scale = NCODisplayPolicy.scale(style.quality,display:traitCollection.displayScale,native:screen.nativeScale)
        if scale != pixelScale {
            pixelScale = scale
            textures.clear()
            last = -.infinity
        }
        if now - checked >= 1 {
            checked = now
            if let av = engine as? AVPlayerEngine {
                let size = av.presentationSize
                if size.height > 0, size.width > 0 { aspect = size.width / size.height }
            } else if let mpv = engine as? MPVEngine, let ratio = mpv.commentAspect, ratio > 0 {
                aspect = ratio
            }
        }
        var width = style.filled ? bounds.width : min(bounds.width, bounds.height * aspect)
        var height = style.filled ? bounds.height : min(bounds.height, bounds.width / aspect)
        if style.placement.mode == .pc {
            // Like the 1920x1080 canvas with object-fit:contain, clip at
            // the stage boundary even if the video is wider than 16:9.
            let k = min(width / 1920,height / 1080)
            width = 1920 * k
            height = 1080 * k
        }
        let frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        if viewport.frame != frame { viewport.frame = frame }
        let duration = 5.0 / max(0.25, style.speed)
        let base = min(40, max(12, height / 16))
        if height > 0 { NCOPiPVideo.inlineFontRatio = Double(base / height) }
        let size = base * style.scale
        let pitch = max(6, ceil(size * 1.65) + style.spacing)
        let area = style.placement.area(height,full:style.full)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if style.adaptive && playing && lastFrame > 0 {
            let cost = now - lastFrame
            if cost > 1.8 / Double(target) { pressure = min(40, pressure + 4) }
            else { pressure = max(0, pressure - 1) }
        } else { pressure = 0 }
        lastFrame = now
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let trim = style.adaptive && (hot || pressure >= 12)
        let cap = trim ? max(1, style.limit / 2) : style.limit
        if style.placement.mode == .pc {
            displayPC(t,style,cap)
            return
        }
        if clock.jumped || lastSize != frame.size || t < last || t - last > 0.6 {
            lastSize = frame.size
            cursor = rows.firstIndex(atOrAfter: t - duration)
            for entry in active { recycle(entry.layer) }
            active.removeAll(keepingCapacity: true)
            pixelCost = 0
            positions.reset(height:area,pitch:pitch)
        } else if t == last && cursor >= rows.firstIndex(atOrAfter: t.nextUp) { return }
        last = t
        for i in active.indices.reversed() where active[i].path.start + active[i].path.duration <= t {
            let expired = active.remove(at: i)
            pixelCost -= expired.pixels
            recycle(expired.layer)
        }
        let end = rows.firstIndex(atOrAfter: t.nextUp)
        cursor = max(cursor, end - max(cap, 100))
        // Limit glyph shaping per tick. Late entries keep their original video timestamps.
        let deadline = CACurrentMediaTime() + (trim ? 0.18 : 0.38) / Double(max(30,target))
        var budget = trim ? 8 : 48
        while cursor < end && active.count < cap && budget > 0 && CACurrentMediaTime() < deadline {
            let row = rows[cursor]
            cursor += 1
            let position = row.placement
            let life = position == .scroll ? duration : duration * 0.6
            guard row.time + life > t else { continue }
            budget -= 1
            guard let image = textures.makeText(row, style:style, pixelScale:pixelScale, size:size,
                                       maxWidth:position == .scroll ? width * 2 : width, height:area),
                  let texture = image.cgImage else { continue }
            let pixels = texture.width * texture.height
            guard pixels + pixelCost <= pixelLimit else { continue }
            let path = NCOTrajectory(start:row.time,duration:life,width:image.size.width,placement:position)
            guard let y = positions.y(index:cursor - 1,rows:rows,path:path,height:image.size.height,
                                      screen:width,area:area,pitch:pitch,overlap:style.overlap,
                                      style:style.placement) else { continue }
            let layer = pool.popLast() ?? CALayer()
            layer.anchorPoint = .zero
            layer.bounds = CGRect(origin:.zero,size:image.size)
            layer.contentsScale = image.scale
            layer.contents = texture
            layer.minificationFilter = .linear
            layer.magnificationFilter = .linear
            viewport.layer.addSublayer(layer)
            active.append(Active(path: path, y: y, layer: layer, pixels: pixels))
            pixelCost += pixels
        }
        if active.count >= cap { cursor = end }
        for entry in active {
            let x = entry.path.x(at: t, screen: width)
            let origin = viewport.frame.origin
            let alignedY = min(height - entry.layer.bounds.height,
                               max(0, ((entry.y + origin.y) * pixelScale).rounded() / pixelScale - origin.y))
            let alignedX = ((x + origin.x) * pixelScale).rounded() / pixelScale - origin.x
            entry.layer.position = CGPoint(x:alignedX, y:alignedY)
        }
    }

}

@MainActor
final class NCOTextures {
    private let glyphs = NSCache<NSString, UIImage>()
    func clear() { glyphs.removeAllObjects() }
    func setBudget(_ bytes: Int) {
        glyphs.totalCostLimit = bytes
        glyphs.countLimit = 1024
    }

    // Paint edges once at device resolution. Identical posts can share a texture
    // while keeping independent timings, positions, IDs and visibility.
    func makeText(_ row: NCOComment, style: NCOAppearance, pixelScale: CGFloat, size: CGFloat,
                          maxWidth: CGFloat, height: CGFloat) -> UIImage? {
        let factor = row.commands.contains("big") ? 1.3 : row.commands.contains("small") ? 0.76 : 1.0
        let point = size * factor
        let rgb = Self.rgb(row.commands)
        // Font and stroke settings invalidate the cache in configure().
        let key = "\(point)|\(rgb)|\(maxWidth)|\(height)|\(row.body)" as NSString
        if let cached = glyphs.object(forKey:key) { return cached }
        let weight = max(0,min(2,style.weight))
        var font = UIFont.systemFont(ofSize:point,weight:[UIFont.Weight.regular,.bold,.heavy][weight])
        if style.font == 1, let rounded = font.fontDescriptor.withDesign(.rounded) {
            font = UIFont(descriptor:rounded,size:point)
        } else if style.font == 2 || style.font == 3 {
            let names = style.font == 2 ? ["HiraginoSans-W3","HiraginoSans-W6","HiraginoSans-W8"] :
                                          ["HiraginoMinchoProN-W3","HiraginoMinchoProN-W6","HiraMinProN-W6"]
            font = UIFont(name:names[weight],size:point) ?? font
        }
        let color = UIColor(red:CGFloat((rgb >> 16) & 255)/255, green:CGFloat((rgb >> 8) & 255)/255,
                            blue:CGFloat(rgb & 255)/255,alpha:1)
        let edge: UIColor = rgb == 0 ? .white : .black
        let text = row.body as NSString
        let pad = ceil(1 + point * style.outline / 200 + style.shadow * 2)
        let space = CGSize(width:maxWidth - pad * 2,height:height - pad * 2)
        guard space.width > 0, space.height > 0 else { return nil }
        let options: NSStringDrawingOptions = [.usesLineFragmentOrigin,.usesFontLeading]
        func measure(_ font: UIFont) -> CGSize {
            text.boundingRect(with:CGSize(width:CGFloat.greatestFiniteMagnitude,height:CGFloat.greatestFiniteMagnitude),
                              options:options,attributes:[.font:font],context:nil).size
        }
        var bounds = measure(font)
        let fit = min(1, space.width / max(1,bounds.width),space.height / max(1,bounds.height))
        if fit < 1 {
            font = font.withSize(max(4,point * fit))
            bounds = measure(font)
        }
        let rect = CGRect(x:pad,y:pad,width:min(space.width,ceil(bounds.width)+1),height:min(space.height,ceil(bounds.height)))
        let extent = CGSize(width:ceil(rect.width + 2 * pad),height:ceil(rect.height + 2 * pad))
        guard extent.width * pixelScale <= 8192, extent.height * pixelScale <= 8192,
              extent.width * extent.height * pixelScale * pixelScale <= 4_000_000 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = pixelScale
        format.opaque = false
        format.preferredRange = .standard
        let image = UIGraphicsImageRenderer(size:extent,format:format).image { renderer in
            let context = renderer.cgContext
            context.setAllowsAntialiasing(true)
            context.setShouldAntialias(true)
            context.setLineJoin(.round)
            let fill: [NSAttributedString.Key:Any] = [.font:font,.foregroundColor:color]
            if style.outline > 0 || style.shadow > 0 {
                context.saveGState()
                if style.shadow > 0 {
                    context.setShadow(offset:CGSize(width:0,height:style.shadow),blur:style.shadow,
                                      color:UIColor.black.withAlphaComponent(0.8).cgColor)
                }
                var stroke = fill
                stroke[.strokeColor] = edge
                stroke[.strokeWidth] = style.outline
                text.draw(with:rect,options:options,attributes:stroke,context:nil)
                context.restoreGState()
            }
            text.draw(with:rect,options:options,attributes:fill,context:nil)
        }
        if let data = image.cgImage { glyphs.setObject(image,forKey:key,cost:data.bytesPerRow * data.height) }
        return image
    }

    private static let colors: [String: Int] = [
        "red": 0xff0000, "pink": 0xff8080, "orange": 0xffcc00, "yellow": 0xffff00, "green": 0x00ff00,
        "cyan": 0x00ffff, "blue": 0x0000ff, "purple": 0xc000ff, "black": 0, "white2": 0xcccc99,
        "red2": 0xcc0033, "pink2": 0xff33cc, "orange2": 0xff6600, "yellow2": 0x999900, "green2": 0x00cc66,
        "cyan2": 0x00cccc, "blue2": 0x3399ff, "purple2": 0x6633cc, "black2": 0x666666
    ]

    private static func rgb(_ commands: [String]) -> Int {
        for command in commands {
            let custom = command.hasPrefix("#") && command.count == 7 ? Int(command.dropFirst(), radix: 16) : nil
            if let rgb = colors[command] ?? custom {
                return rgb
            }
        }
        return 0xffffff
    }
}
#endif
