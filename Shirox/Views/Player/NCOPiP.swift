#if os(iOS)
import AVFoundation
import QuartzCore
import UIKit

// A separate reader stays alive after SwiftUI dismisses the fullscreen view.
// It uses the same archive windows, source offsets, filters and post IDs.
private struct NCOPiPReader {
    var base: [NCOComment]
    var url: URL?
    var shifts: [String:Double]
    let easy: Bool
    let words: String
    let users: String

    static func open(_ episode: NCOEpisode) async -> Self? {
        let store = NCOStore.shared
        let saved = await store.read(episode)
        let info = await store.archiveInfo(episode)
        guard saved?.legacy != true, saved != nil || info.total > 0 else { return nil }
        if let seconds = episode.duration, seconds > 0, saved?.tracks.contains(where:{
            $0.inactive != true && $0.verified && $0.candidate.source == .video && abs($0.candidate.seconds - seconds) > 15
        }) == true { return nil }
        let prefs = UserDefaults.standard
        let easy = prefs.object(forKey:"nco.easy") as? Bool ?? true
        let words = prefs.string(forKey:"nco.words") ?? ""
        let users = prefs.string(forKey:"nco.users") ?? ""
        let base = saved?.timeline(episode,easy:easy).filtered(words:words,users:users) ?? []
        let url: URL? = info.total > 0 ? await store.archiveURL(episode) : nil
        guard !base.isEmpty || url != nil else { return nil }
        return Self(base:base,url:url,shifts:NCOOverlay.offsets(episode,saved,info),easy:easy,words:words,users:users)
    }

    func window(_ t: Double) async -> [NCOComment] {
        guard let url else { return base }
        return await NCOOverlay.window(url,t,shifts,easy,words,users,base)
    }
}

final class NCOPiPInput: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    func push(_ buffer: CVPixelBuffer) {
        lock.lock()
        latest = buffer
        lock.unlock()
    }
    func take() -> CVPixelBuffer? {
        lock.lock()
        defer { latest = nil; lock.unlock() }
        return latest
    }
}

@MainActor
final class NCOPiPVideo {
    private struct Entry {
        let path: NCOTrajectory
        let y: Double
        let image: CGImage
    }

    private weak var engine: (any PlaybackEngine)?
    private let episode: NCOEpisode
    private let cues: [SubtitleCue]
    private let subtitleDelay: Double
    private let style: NCOAppearance
    private let opacity: Double
    private let textures = NCOTextures()
    private var positions = NCOPlacement()
    private var clock = NCOPlaybackClock()
    private var entries: [Entry] = []
    private var cursor = 0
    private var last = -Double.infinity
    private var lastSize = CGSize.zero
    private var lastCue: String?
    private var cueImage: CGImage?
    private var pixelCost = 0
    private var width = 960.0
    private var reader: NCOPiPReader?
    private var center = -Double.infinity
    private var rows: [NCOComment] = []
    private var reading: Task<Void,Never>?
    private var item: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var restorePolicy: (() -> Void)?
    private var frame: CVPixelBuffer?
    // Only the newest MPV frame waits for the timer. A slow UI cannot accumulate buffers.
    nonisolated let input = NCOPiPInput()
    private var newFrame = false
    private var lastFrameTime = -Double.infinity
    private var lastMedia = -Double.infinity
    private var lastRendered = -Double.infinity
    private var hadOverlays = false
    private let blender = NCOPiPBlender()
    private let queue = DispatchQueue(label:"Shirox.NCO.PiP",qos:.userInitiated)
    private var processing = false
    private var timer: Timer?
    private var generation = 0
    private var failures = 0
    private var deliver: ((CVPixelBuffer) -> Void)?
    private var failed: ((String) -> Void)?

    init(engine: any PlaybackEngine, episode: NCOEpisode, cues: [SubtitleCue], subtitleDelay: Double) {
        self.engine = engine
        self.episode = episode
        self.cues = cues
        self.subtitleDelay = subtitleDelay
        let prefs = UserDefaults.standard
        func value<T>(_ key:String, _ fallback:T) -> T { prefs.object(forKey:"nco." + key) as? T ?? fallback }
        opacity = value("pip.opacity",0.92)
        let placement = NCOPlacementStyle(mode:NCOPlacementMode(rawValue:value("pip.placement",2)) ?? .dense,
                                          randomness:value("randomness",0.8),tolerance:value("tolerance",1.0),
                                          coverage:value("coverage",1.0))
        let fps = value("pip.fps",0)
        let hz = min(UIScreen.main.maximumFramesPerSecond, fps == 30 ? 30 : 60)
        let delay = prefs.integer(forKey:episode.delayKey) + prefs.integer(forKey:episode.seriesDelayKey)
        style = NCOAppearance(scale:value("pip.scale",1.0),speed:value("speed",1.0),limit:min(1000,max(1,value("pip.limit",80))),
                              delay:Double(delay)/10,filled:false,overlap:value("overlap",false),full:value("full",false),
                              spacing:value("spacing",3.0),adaptive:value("adaptive",true),quality:3,fps:hz,
                              showFPS:false,font:value("font",0),weight:value("weight",2),outline:value("outline",6.0),
                              shadow:value("shadow",0.0),placement:placement)
        textures.setBudget(16 * 1024 * 1024)
    }

    func start(deliver: @escaping (CVPixelBuffer) -> Void, failed: @escaping (String) -> Void) {
        self.deliver = deliver
        self.failed = failed
        if let av = engine as? AVPlayerEngine {
            guard let current = av.player.currentItem, !av.player.isExternalPlaybackActive,
                  !av.player.isOutputObscuredDueToInsufficientExternalProtection,
                  !current.asset.hasProtectedContent else {
                failed("保護された映像・外部再生・映像の準備中は合成できません。")
                return
            }
            let video = AVPlayerItemVideoOutput(pixelBufferAttributes:[
                kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA
            ])
            item = current
            output = video
            let oldPolicy = av.player.audiovisualBackgroundPlaybackPolicy
            restorePolicy = { [weak av] in av?.player.audiovisualBackgroundPlaybackPolicy = oldPolicy }
            av.player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            current.add(video)
        }
        let episode = episode
        reading = Task { [weak self] in
            let result = await NCOPiPReader.open(episode)
            guard !Task.isCancelled, let self else { return }
            self.reading = nil
            guard let result else {
                self.failed?("この話の表示可能な保存コメントがありません。コメントを取得してからお試しください。")
                return
            }
            self.reader = result
            self.refreshWindow(at:(self.engine?.currentTime ?? 0) - self.style.delay)
        }
        let ticker = Timer(timeInterval:1 / Double(max(1,style.fps)),repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = ticker
        RunLoop.main.add(ticker,forMode:.common)
    }

    func stop() {
        generation += 1
        timer?.invalidate()
        timer = nil
        reading?.cancel()
        reading = nil
        if let output { item?.remove(output) }
        restorePolicy?()
        restorePolicy = nil
        item = nil
        output = nil
        frame = nil
        _ = input.take()
        deliver = nil
        failed = nil
        entries.removeAll()
        rows = []
        reader = nil
        textures.clear()
    }

    func resize(to width: CGFloat) {
        guard width > 0 else { return }
        self.width = min(1280,max(320,width))
    }

    func seek() {
        generation += 1
        _ = input.take()
        frame = nil
        lastFrameTime = CACurrentMediaTime()
        last = -.infinity
        lastMedia = -.infinity
        lastRendered = -.infinity
        clock = NCOPlaybackClock()
    }

    private func refreshWindow(at t: Double) {
        guard reading == nil, let reader else { return }
        if center.isFinite && (reader.url == nil || (t >= center - 3 && t < center + 24)) { return }
        reading = Task { [weak self] in
            let batch = await reader.window(t)
            guard let self, !Task.isCancelled else { return }
            self.rows = batch
            self.center = t
            self.last = -.infinity
            self.lastRendered = -.infinity
            self.reading = nil
        }
    }

    private func tick() {
        guard !processing, let engine, reader != nil else { return }
        let media = engine.currentTime
        guard media.isFinite else { return }
        let now = CACurrentMediaTime()
        let playing = engine.timeControl == .playing
        let t = clock.sample(media:media,now:now,rate:Double(engine.rate),playing:playing)
        if lastMedia.isFinite && (media < lastMedia - 0.1 || media - lastMedia > 0.7) {
            generation += 1
            last = -.infinity
            if !newFrame { frame = nil }
        }
        lastMedia = media
        refreshWindow(at:t - style.delay)
        guard center.isFinite else { return }
        if let latest = input.take() {
            frame = latest
            newFrame = true
            lastFrameTime = now
        }
        if !playing { lastFrameTime = now }
        if let item, let output {
            let time = item.currentTime()
            if (output.hasNewPixelBuffer(forItemTime:time) || frame == nil),
               let current = output.copyPixelBuffer(forItemTime:time,itemTimeForDisplay:nil) {
                frame = current
                newFrame = true
                lastFrameTime = now
            }
        }
        if playing && lastFrameTime.isFinite && now - lastFrameTime > 4 {
            failed?("映像フレームの出力が途切れたため合成を停止しました。")
            return
        }
        guard let source = frame,
              newFrame || t != lastRendered || cursor < rows.firstIndex(atOrAfter:(t - style.delay).nextUp) else { return }
        let w = Double(CVPixelBufferGetWidth(source)), h = Double(CVPixelBufferGetHeight(source))
        guard w > 0, h > 0 else { return }
        let scale = min(1,width / w,960 / h)
        let size = CGSize(width:max(2,floor(w * scale / 2) * 2),height:max(2,floor(h * scale / 2) * 2))
        let overlays = overlays(at:t,size:size)
        if !newFrame && overlays.isEmpty && !hadOverlays && lastRendered.isFinite { return }
        hadOverlays = !overlays.isEmpty
        newFrame = false
        lastRendered = t
        processing = true
        let token = generation
        let blender = blender
        queue.async { [weak self] in
            let result = autoreleasepool { blender.render(source,target:size,overlays:overlays) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.processing = false
                guard self.generation == token else { return }
                guard let result else {
                    self.failures += 1
                    if self.failures >= 8 { self.failed?("この映像の画素形式またはメモリ容量では合成できません。") }
                    return
                }
                self.failures = 0
                self.deliver?(result)
            }
        }
    }

    private func overlays(at media: Double, size: CGSize) -> [NCOPiPImage] {
        let t = media - style.delay
        let life = 5 / max(0.25,style.speed)
        let fontSize = max(8,size.height / 16 * style.scale)
        let pitch = max(6,ceil(fontSize * 1.65) + style.spacing)
        let area = style.placement.area(size.height,full:style.full)
        if size != lastSize || t < last || t - last > 0.6 {
            lastSize = size
            positions.reset(height:area,pitch:pitch)
            entries.removeAll(keepingCapacity:true)
            pixelCost = 0
            cursor = rows.firstIndex(atOrAfter:t - life)
            lastCue = nil
            cueImage = nil
        }
        last = t
        for i in entries.indices.reversed() where entries[i].path.start + entries[i].path.duration <= t {
            let image = entries.remove(at:i).image
            pixelCost -= image.width * image.height
        }
        let end = rows.firstIndex(atOrAfter:t.nextUp)
        cursor = max(cursor,end - max(style.limit,100))
        let deadline = CACurrentMediaTime() + 0.004
        while cursor < end && entries.count < style.limit && CACurrentMediaTime() < deadline {
            let index = cursor
            cursor += 1
            let row = rows[index]
            let pos = row.placement
            let duration = pos == .scroll ? life : life * 0.6
            guard row.time + duration > t,
                  let image = textures.makeText(row,style:style,pixelScale:1,size:fontSize,
                                                maxWidth:pos == .scroll ? size.width * 2 : size.width,height:area)?.cgImage,
                  pixelCost + image.width * image.height <= 10_000_000 else { continue }
            let path = NCOTrajectory(start:row.time,duration:duration,width:Double(image.width),placement:pos)
            guard let y = positions.y(index:index,rows:rows,path:path,height:Double(image.height),
                                      screen:size.width,area:area,pitch:pitch,overlap:style.overlap,
                                      style:style.placement) else { continue }
            entries.append(Entry(path:path,y:y,image:image))
            pixelCost += image.width * image.height
        }
        if entries.count == style.limit { cursor = end }
        var result = entries.map { entry in
            let rect = CGRect(x:entry.path.x(at:t,screen:size.width).rounded(),y:entry.y.rounded(),
                              width:Double(entry.image.width),height:Double(entry.image.height))
            return NCOPiPImage(image:entry.image,rect:rect,alpha:opacity)
        }
        if !cues.isEmpty {
            let time = media + subtitleDelay
            var lines: [String] = []
            for cue in cues where cue.start <= time && cue.end >= time && !lines.contains(cue.text) {
                lines.append(cue.text)
            }
            let text = lines.joined(separator:"\n")
            if text != lastCue {
                lastCue = text
                let caption = NCOComment(id:"subtitle",time:time,body:text,user:"",commands:[])
                cueImage = text.isEmpty ? nil : textures.makeText(caption,style:style,pixelScale:1,
                    size:max(10,size.height / 16),maxWidth:size.width * 0.95,height:size.height * 0.5)?.cgImage
            }
            if let cueImage {
                let rect = CGRect(x:((size.width - Double(cueImage.width)) / 2).rounded(),
                                  y:(size.height * 0.94 - Double(cueImage.height)).rounded(),
                                  width:Double(cueImage.width),height:Double(cueImage.height))
                result.append(NCOPiPImage(image:cueImage,rect:rect,alpha:1))
            }
        }
        return result
    }
}
#endif
