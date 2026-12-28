#if os(iOS)
import SwiftUI
import UIKit

private struct NCOAppearance: Equatable {
    let scale: Double
    let speed: Double
    let limit: Int
    let delay: Double
    let filled: Bool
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
    @AppStorage("nco.limit") private var limit = 32
    @AppStorage("nco.words") private var words = ""
    @AppStorage("nco.users") private var users = ""
    @AppStorage("nco.revision") private var revision = 0
    @AppStorage private var delay: Int
    @AppStorage private var seriesDelay: Int
    @State private var record: NCORecord?
    @State private var rows: [NCOComment] = []
    @State private var generation = UUID()

    init(episode: NCOEpisode, engine: any PlaybackEngine, filled: Bool) {
        self.episode = episode
        self.engine = engine
        self.filled = filled
        _delay = AppStorage(wrappedValue: 0, episode.delayKey)
        _seriesDelay = AppStorage(wrappedValue: 0, episode.seriesDelayKey)
    }

    var body: some View {
        ZStack {
            if enabled && !rows.isEmpty {
                NCOCanvas(engine: engine, rows: rows, generation: generation,
                          style: NCOAppearance(scale: scale, speed: speed, limit: limit,
                                               delay: Double(delay + seriesDelay) / 10, filled: filled))
                    .opacity(opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: "\(enabled)-\(auto)-\(source.rawValue)-\(revision)") {
            guard enabled else { return }
            let store = NCOStore.shared
            let cached = await store.read(episode)
            guard !Task.isCancelled else { return }
            record = cached
            guard auto else { return }
            if let cached {
                guard cached.candidate.when == nil, cached.candidate.source == .video,
                      Date().timeIntervalSince(cached.saved) >= 86400 else { return }
            }
            if let fresh = try? await store.refresh(episode, source: source), !Task.isCancelled {
                record = fresh
            }
        }
        .task(id: FilterKey(date: record?.saved, words: words, users: users)) {
            let filtered = await Self.filter(record?.comments ?? [], words, users)
            guard !Task.isCancelled else { return }
            rows = filtered
            generation = UUID()
        }
    }

    private struct FilterKey: Equatable {
        let date: Date?
        let words: String
        let users: String
    }

    nonisolated private static func filter(_ rows: [NCOComment], _ words: String, _ users: String) async -> [NCOComment] {
        rows.filtered(words: words, users: users)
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
        let lane: Int
        let label: UILabel
    }

    private weak var engine: (any PlaybackEngine)?
    private var link: CADisplayLink?
    private var rows: [NCOComment] = []
    private var generation: UUID?
    private var style: NCOAppearance?
    private var active: [Active] = []
    private var pool: [UILabel] = []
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
        if lastSize != frame.size || t < last || t - last > 0.6 {
            lastSize = frame.size
            cursor = rows.firstIndex(atOrAfter: t - duration)
            for entry in active { recycle(entry.label) }
            active.removeAll(keepingCapacity: true)
        } else if t == last { return }
        last = t
        for i in active.indices.reversed() where active[i].path.start + active[i].path.duration <= t {
            recycle(active.remove(at: i).label)
        }

        let size = min(40, max(12, height / 16)) * style.scale
        let pitch = ceil(size * 1.75) + 6
        // Leave space for subtitles even when many bottom-fixed posts arrive at once.
        let lanes = max(1, Int(height * 0.84 / pitch))
        let end = rows.firstIndex(atOrAfter: t.nextUp)
        // Bound work even on a seek into a burst of thousands of comments.
        cursor = max(cursor, end - 100)
        while cursor < end && active.count < style.limit {
            let row = rows[cursor]
            cursor += 1
            let position: NCOPosition = row.commands.contains("ue") ? .top : row.commands.contains("shita") ? .bottom : .scroll
            let life = position == .scroll ? duration : duration * 0.7
            if row.time + life <= t { continue }
            let label = makeLabel(row, size: size, maxWidth: position == .scroll ? width * 2 : width)
            let path = NCOTrajectory(start: row.time, duration: life, width: label.bounds.width, placement: position)
            let lane = (0..<lanes).lazy.map { position == .bottom ? lanes - $0 - 1 : $0 }.first { lane in
                self.active.allSatisfy { $0.lane != lane || path.canFollow($0.path, screen: width) }
            }
            guard let lane else { recycle(label); continue }
            viewport.addSubview(label)
            active.append(Active(path: path, lane: lane, label: label))
        }
        cursor = end
        for entry in active {
            let x = entry.path.x(at: t, screen: width)
            entry.label.center = CGPoint(x: x + entry.label.bounds.width / 2, y: pitch * (Double(entry.lane) + 0.5))
        }
    }

    private func recycle(_ label: UILabel) {
        label.removeFromSuperview()
        if pool.count < 64 { pool.append(label) }
    }

    private func makeLabel(_ row: NCOComment, size: CGFloat, maxWidth: CGFloat) -> UILabel {
        let label = pool.popLast() ?? UILabel()
        let scale = row.commands.contains("big") ? 1.3 : row.commands.contains("small") ? 0.76 : 1
        let text = row.body.components(separatedBy: .newlines).joined(separator: " ")
        label.attributedText = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: size * scale, weight: .heavy),
            .foregroundColor: Self.color(row.commands),
            .strokeColor: UIColor.black, .strokeWidth: -4.0
        ])
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.4
        label.sizeToFit()
        label.bounds.size.width = min(maxWidth, label.bounds.width + 4)
        return label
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
