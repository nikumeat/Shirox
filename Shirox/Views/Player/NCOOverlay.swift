#if os(iOS)
import SwiftUI
import UIKit
import QuartzCore

private struct NCOAppearance: Equatable {
    let scale: Double
    let speed: Double
    let limit: Int
    let delay: Double
    let filled: Bool
    let overlap: Bool
    let full: Bool
    let spacing: Double
    let adaptive: Bool
}

struct NCOOverlay: View {
    let episode: NCOEpisode
    let engine: any PlaybackEngine
    let filled: Bool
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

    init(episode: NCOEpisode, engine: any PlaybackEngine, filled: Bool) {
        self.episode = episode
        self.engine = engine
        self.filled = filled
        _delay = AppStorage(wrappedValue: 0, episode.delayKey)
        _seriesDelay = AppStorage(wrappedValue: 0, episode.seriesDelayKey)
    }

    var body: some View {
        ZStack {
            if enabled && showHint {
                Text("コメントの候補を確認してください ・ 吹き出しを長押し")
                    .font(.caption).foregroundStyle(.white).padding(8).background(.black.opacity(0.7), in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 60)
            }
            if enabled && !rows.isEmpty {
                NCOCanvas(engine: engine, rows: rows, generation: generation,
                          style: NCOAppearance(scale: scale, speed: speed, limit: max(1, min(1000, limit)),
                                               delay: Double(delay + seriesDelay) / 10, filled: filled,
                                               overlap: overlap, full: full, spacing: spacing, adaptive: adaptive))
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
            var shifts: [String: Double] = [:]
            if saved == nil { for key in info.sources.keys { shifts[key] = 0 } }
            for track in saved?.tracks ?? [] where track.inactive != true {
                let old = "nco.offset." + episode.key + "." + track.candidate.source.rawValue
                let prefs = UserDefaults.standard
                let shift = prefs.object(forKey: track.offsetKey(episode)) as? Int ?? prefs.integer(forKey:old)
                shifts[track.candidate.id] = Double(shift) / 10
            }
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

    nonisolated private static func window(_ url: URL, _ t: Double, _ shifts: [String:Double], _ easy: Bool,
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
        let layer: CATextLayer
        let pixels: Int
    }

    private weak var engine: (any PlaybackEngine)?
    private var link: CADisplayLink?
    private var rows: [NCOComment] = []
    private var generation: UUID?
    private var style: NCOAppearance?
    private var active: [Active] = []
    private var lanes = NCOLanes()
    private var pixelCost = 0
    private var pressure = 0
    private var lastFrame: CFTimeInterval = 0
    private var cursor = 0
    private var last = -Double.infinity
    private var lastSize = CGSize.zero
    private var aspect = 16.0 / 9
    private var checked: CFTimeInterval = 0
    private let viewport = UIView()

    func configure(engine: any PlaybackEngine, rows: [NCOComment], generation: UUID, style: NCOAppearance) {
        guard self.engine !== engine || self.style != style || self.generation != generation else { return }
        self.engine = engine
        self.generation = generation
        self.rows = rows
        self.style = style
        last = -.infinity
        checked = 0
        if viewport.superview == nil {
            viewport.clipsToBounds = true
            addSubview(viewport)
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stop()
        guard window != nil else { return }
        let display = CADisplayLink(target: self, selector: #selector(tick))
        display.preferredFramesPerSecond = 30
        display.add(to: .main, forMode: .common)
        link = display
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        guard let engine, let style, bounds.width > 0, bounds.height > 0 else { return }
        let target = engine.timeControl == .playing ? 30 : 4
        if link?.preferredFramesPerSecond != target { link?.preferredFramesPerSecond = target }
        let t = engine.currentTime - style.delay
        guard t.isFinite else { return }
        let now = CACurrentMediaTime()
        if now - checked >= 1 {
            checked = now
            if let av = engine as? AVPlayerEngine {
                let size = av.presentationSize
                if size.height > 0, size.width > 0 { aspect = size.width / size.height }
            } else if let mpv = engine as? MPVEngine, let ratio = mpv.commentAspect, ratio > 0 {
                aspect = ratio
            }
        }
        let width = style.filled ? bounds.width : min(bounds.width, bounds.height * aspect)
        let height = style.filled ? bounds.height : min(bounds.height, bounds.width / aspect)
        let frame = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        if viewport.frame != frame { viewport.frame = frame }
        let duration = 5.0 / max(0.25, style.speed)
        let size = min(40, max(12, height / 16)) * style.scale
        let pitch = max(6, ceil(size * 1.65) + style.spacing)
        let area = style.full ? height : height * 0.84
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if lastSize != frame.size || t < last || t - last > 0.6 {
            lastSize = frame.size
            cursor = rows.firstIndex(atOrAfter: t - duration)
            for entry in active { entry.layer.removeFromSuperlayer() }
            active.removeAll(keepingCapacity: true)
            pixelCost = 0
            lanes.reset(count: Int(area / pitch))
        } else if t == last && cursor >= rows.firstIndex(atOrAfter: t.nextUp) { return }
        last = t
        if style.adaptive && target == 30 && lastFrame > 0 {
            let cost = now - lastFrame
            if cost > 0.052 { pressure = min(40, pressure + 4) }
            else { pressure = max(0, pressure - 1) }
        } else { pressure = 0 }
        lastFrame = now
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let trim = style.adaptive && (hot || pressure >= 12)
        let cap = trim ? max(1, style.limit / 2) : style.limit
        for i in active.indices.reversed() where active[i].path.start + active[i].path.duration <= t {
            let expired = active.remove(at: i)
            pixelCost -= expired.pixels
            expired.layer.removeFromSuperlayer()
        }
        let end = rows.firstIndex(atOrAfter: t.nextUp)
        cursor = max(cursor, end - max(cap, 100))
        // Limit glyph shaping per tick. Late entries keep their original video timestamps.
        var budget = trim ? 8 : 48
        while cursor < end && active.count < cap && budget > 0 {
            let row = rows[cursor]
            cursor += 1
            let position = row.placement
            let life = position == .scroll ? duration : duration * 0.6
            guard row.time + life > t else { continue }
            budget -= 1
            let layer = makeText(row, size: size, maxWidth: position == .scroll ? width * 2 : width,
                                 height: area, compact: trim || style.limit > 150)
            let pixels = Int(layer.bounds.width * layer.bounds.height * layer.contentsScale * layer.contentsScale)
            // Keep texture memory bounded even for full-screen multi-line art.
            guard pixels + pixelCost < 14_000_000 else { continue }
            let path = NCOTrajectory(start: row.time, duration: life, width: layer.bounds.width, placement: position)
            let span = Int(ceil(layer.bounds.height / pitch))
            guard let lane = lanes.place(path, screen: width, span: span, overlap: style.overlap) else { continue }
            let y = min(max(0, area - layer.bounds.height), Double(lane) * pitch)
            viewport.layer.addSublayer(layer)
            active.append(Active(path: path, y: y, layer: layer, pixels: pixels))
            pixelCost += pixels
        }
        if active.count >= cap { cursor = end }
        for entry in active {
            let x = entry.path.x(at: t, screen: width)
            entry.layer.position = CGPoint(x: x, y: entry.y)
        }
    }

    // Shape only at admission, then move the cached texture through Core Animation.
    private func makeText(_ row: NCOComment, size: CGFloat, maxWidth: CGFloat,
                          height: CGFloat, compact: Bool) -> CATextLayer {
        let factor = row.commands.contains("big") ? 1.3 : row.commands.contains("small") ? 0.76 : 1.0
        var font = UIFont.systemFont(ofSize: size * factor, weight: .heavy)
        let text = row.body as NSString
        let measured = text.size(withAttributes: [.font: font])
        let fit = min(1, (maxWidth - 6) / max(1, measured.width), (height - 6) / max(1, measured.height))
        if fit < 1 { font = font.withSize(max(4, font.pointSize * fit)) }
        let color = Self.color(row.commands)
        let content = NSAttributedString(string: row.body, attributes: [
            .font: font, .foregroundColor: color,
            .strokeColor: color == .black ? UIColor.white : UIColor.black, .strokeWidth: -4.0
        ])
        let bounds = content.boundingRect(with: CGSize(width: maxWidth, height: height),
                                          options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let layer = CATextLayer()
        layer.bounds = CGRect(x: 0, y: 0, width: min(maxWidth, ceil(bounds.width) + 6),
                              height: min(height, ceil(bounds.height) + 4))
        layer.anchorPoint = .zero
        layer.contentsScale = compact ? 1 : 2
        layer.alignmentMode = .center
        layer.string = content
        layer.drawsAsynchronously = true
        return layer
    }

    private static let colors: [String: Int] = [
        "red": 0xff0000, "pink": 0xff8080, "orange": 0xffcc00, "yellow": 0xffff00, "green": 0x00ff00,
        "cyan": 0x00ffff, "blue": 0x0000ff, "purple": 0xc000ff, "black": 0, "white2": 0xcccc99,
        "red2": 0xcc0033, "pink2": 0xff33cc, "orange2": 0xff6600, "yellow2": 0x999900, "green2": 0x00cc66,
        "cyan2": 0x00cccc, "blue2": 0x3399ff, "purple2": 0x6633cc, "black2": 0x666666
    ]

    private static func color(_ commands: [String]) -> UIColor {
        for command in commands {
            let custom = command.hasPrefix("#") && command.count == 7 ? Int(command.dropFirst(), radix: 16) : nil
            if let rgb = colors[command] ?? custom {
                return UIColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                               blue: CGFloat(rgb & 255) / 255, alpha: 1)
            }
        }
        return .white
    }
}
#endif
