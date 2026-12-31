#if os(iOS)
import AVFoundation
import QuartzCore
import UIKit

// A weak rendezvous avoids keeping the episode alive or reading the same
// SQLite window a second time while preparing automatic PiP.
@MainActor
final class NCOInlineFeed {
    static weak var current: NCOInlineFeed?
    private(set) var key = ""
    private(set) var feed = NCOFeed()
    func set(key: String, feed: NCOFeed) {
        self.key = key
        self.feed = feed
        Self.current = self
    }
}

// A separate reader stays alive after SwiftUI dismisses the fullscreen view.
// It uses the same archive windows, source offsets, filters and post IDs.
private struct NCOPiPReader {
    var base: [NCOComment]
    var url: URL?
    var shifts: [String:Double]
    let easy: Bool
    let words: String
    let users: String
    let total: Int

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
        let base = saved?.timeline(episode,easy:easy) ?? []
        let url: URL? = info.total > 0 ? await store.archiveURL(episode) : nil
        guard !base.isEmpty || url != nil else { return nil }
        return Self(base:base,url:url,shifts:NCOOverlay.offsets(episode,saved,info),easy:easy,words:words,users:users,total:base.count+info.total)
    }

    func window(_ t: Double) async -> NCOFeed? {
        guard let url else { return NCOFeed.merge(base,words:words,users:users,total:total) }
        return await NCOFeed.load(url:url,at:t,shifts:shifts,easy:easy,words:words,users:users,base:base,total:total)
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
        let id: String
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
    static var inlineFontRatio = 1.0 / 16
    private let inherits: Bool
    private let pc = NCOPCScene(pip:true)
    private var pcRevision = -1
    private var warming = false
    private var capturing = false
    private var positions = NCOPlacement()
    private var clock = NCOPlaybackClock()
    private var entries: [Entry] = []
    private var entryIDs = Set<String>()
    private var lastRevision: UUID?
    private var load = NCOLoadControl()
    private var lastTick = 0.0
    private var meter = NCOFrameMeter()
    private var retryAfter = -Double.infinity
    private var warning: NSObjectProtocol?
    private var cursor = 0
    private var customRestoreThrough = -Double.infinity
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
        let inherit = value("pip.inherit",true)
        inherits = inherit
        opacity = inherit ? value("opacity",0.9) : value("pip.opacity",0.92)
        let mode = inherit ? value("v7.placement",4) : value("pip.placement",2)
        let count = inherit ? value("limit",50) : value("pip.limit",80)
        let scale = inherit ? value("scale",1.0) : value("pip.scale",1.0)
        let placement = NCOPlacementStyle(mode:NCOPlacementMode(rawValue:mode) ?? .dense,
                                          randomness:value("randomness",0.8),tolerance:value("tolerance",1.0),
                                          coverage:value("coverage",1.0),upper:value("upper",0.22),
                                          lower:value("lower",0.22),fixedOverlap:value("fixedOverlap",true))
        let fps = value("pip.fps",0)
        let hz = min(UIScreen.main.maximumFramesPerSecond, fps == 30 ? 30 : 60)
        let delay = prefs.integer(forKey:episode.delayKey) + prefs.integer(forKey:episode.seriesDelayKey)
        style = NCOAppearance(scale:scale,speed:value("speed",1.0),limit:min(1000,max(1,count)),
                              delay:Double(delay)/10,filled:false,overlap:value("overlap",false),full:value("full",false),
                              spacing:value("spacing",3.0),adaptive:value("adaptive",true),quality:inherit ? value("quality",3) : 3,fps:hz,
                              showFPS:false,font:value("font",0),weight:value("weight",2),outline:value("outline",6.0),
                              shadow:value("shadow",0.0),placement:placement,keepCA:value("keepCA",false),
                              stroke:value("stroke",0.35),priority:value("v8.policy",0),
                              memoryMode:value("v8.memory",0),memoryMB:value("v8.mb",128),
                              monitor:value("v8.monitor",value("showFPS",false) ? 1 : 0))
        textures.setBudget(16 * 1024 * 1024)
    }

    private var connecting: Task<Void,Never>?
    private var waitingReason: String?
    private var sampled = 0
    private var outputRetries = 0
    private var restoreNext = true

    var timeoutReason: String {
        if let waitingReason { return waitingReason }
        if reader == nil { return "保存コメントの読み込みが完了しませんでした。" }
        if !center.isFinite { return "現在の再生位置のコメントを準備できませんでした。" }
        if sampled == 0 {
            return engine is AVPlayerEngine ? "映像出力は接続済みですがAVPlayerから映像フレームを取得できません。" :
                "MPVからPiP用の映像フレームを取得できません。"
        }
        if pc.isPreparing { return "コメントの配置または画像の準備が完了しませんでした。" }
        return "合成映像をPiPに引き渡せませんでした。"
    }

    func matches(_ other: NCOPiPVideo) -> Bool {
        guard episode.key == other.episode.key, style == other.style, opacity == other.opacity,
              subtitleDelay == other.subtitleDelay, cues.first?.id == other.cues.first?.id else { return false }
        if let av = engine as? AVPlayerEngine { return validOutput(av) }
        return engine is MPVEngine
    }

    private func observe(_ av: AVPlayerEngine, protection: NCOPiPStatus.Protection?) -> NCOPiPStatus.Gate {
        let player = av.player
        let state: NCOPiPStatus.Item
        if let current = player.currentItem {
            switch current.status {
            case .readyToPlay: state = .ready
            case .failed: state = .failed
            default: state = .waiting
            }
        } else { state = .absent }
        let diag = NCODiagnostics.shared
        diag.picture.item = state
        diag.picture.external = player.isExternalPlaybackActive
        diag.picture.obscured = player.isOutputObscuredDueToInsufficientExternalProtection
        diag.picture.protection = protection
        return diag.picture.gate
    }

    private func detach() {
        if let item, let output, item.outputs.contains(where:{ $0 === output }) { item.remove(output) }
        output = nil
        item = nil
        NCODiagnostics.shared.picture.connected = false
    }

    // Never attach to an unverified asset. Recheck identity after every await.
    private func connect(_ av: AVPlayerEngine) {
        guard connecting == nil else { return }
        waitingReason = "AVPlayerの映像出力を準備中です。"
        connecting = Task { [weak self,weak av] in
            guard let self, let av else { return }
            defer { self.connecting = nil }
            for attempt in 0...23 {
                guard !Task.isCancelled, self.failed != nil else { return }
                if attempt > 0 {
                    NCODiagnostics.shared.picture.retries += 1
                    do { try await Task.sleep(nanoseconds:250_000_000) } catch { return }
                }
                let current = av.player.currentItem
                var gate = self.observe(av,protection:.checking)
                if let current, current.status == .readyToPlay, case .retry = gate {
                    let result: NCOPiPStatus.Protection
                    do {
                        let protected = try await current.asset.load(.hasProtectedContent)
                        result = protected ? .protected : .clear
                    } catch { result = .unavailable }
                    guard !Task.isCancelled else { return }
                    guard av.player.currentItem === current else { continue }
                    gate = self.observe(av,protection:result)
                }
                switch gate {
                case .refuse(let reason):
                    self.failed?(reason)
                    return
                case .retry(let reason):
                    self.waitingReason = reason
                    NCODiagnostics.shared.picture.composition = reason
                    continue
                case .allow: break
                }
                guard let current, current === av.player.currentItem else { continue }
                let video = AVPlayerItemVideoOutput(pixelBufferAttributes:[
                    kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA
                ])
                current.add(video)
                guard current.outputs.contains(where:{ $0 === video }) else {
                    self.waitingReason = "AVPlayerItemに映像出力を接続できません。"
                    continue
                }
                self.item = current
                self.output = video
                if self.restorePolicy == nil {
                    let policy = av.player.audiovisualBackgroundPlaybackPolicy
                    self.restorePolicy = { [weak av] in av?.player.audiovisualBackgroundPlaybackPolicy = policy }
                    av.player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
                }
                self.waitingReason = nil
                self.lastFrameTime = CACurrentMediaTime()
                NCODiagnostics.shared.picture.connected = true
                NCODiagnostics.shared.picture.composition = "映像待ち"
                return
            }
            self.failed?(self.timeoutReason)
        }
    }

    private func validOutput(_ av: AVPlayerEngine) -> Bool {
        guard let item, item === av.player.currentItem, let output,
              item.outputs.contains(where:{ $0 === output }) else { return false }
        return observe(av,protection:item.asset.hasProtectedContent ? .protected : .clear) == .allow
    }

    // Revalidate during capture and immediately before a queued frame leaves.
    func canDeliver() -> Bool {
        guard failed != nil, let engine else { return false }
        guard let av = engine as? AVPlayerEngine else { return engine is MPVEngine }
        if connecting != nil { return false }
        if validOutput(av) { return true }
        if let item, let replacement = av.player.currentItem, item !== replacement {
            _ = observe(av,protection:.checking)
            failed?("再生項目が切り替わったため、前のPiPを終了しました。")
            return false
        }
        if let item, item === av.player.currentItem, case .refuse(let reason) = NCODiagnostics.shared.picture.gate {
            failed?(reason)
            return false
        }
        generation += 1
        frame = nil
        detach()
        connect(av)
        return false
    }

    func start(warming: Bool, deliver: @escaping (CVPixelBuffer) -> Void, failed: @escaping (String) -> Void) {
        warning = NotificationCenter.default.addObserver(forName:UIApplication.didReceiveMemoryWarningNotification,
            object:nil,queue:.main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pc.memoryWarning()
                self?.textures.clear()
            }
        }
        self.deliver = deliver
        self.failed = failed
        if let av = engine as? AVPlayerEngine { connect(av) }
        else if engine is MPVEngine { NCODiagnostics.shared.picture.connected = true }
        else { failed("再生エンジンが映像合成に対応していません。"); return }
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
        setWarm(warming)
    }

    func setWarm(_ warm: Bool) {
        if warming != warm {
            generation += 1
            restoreNext = true
            clock = NCOPlaybackClock()
            pc.reconstruct("PiP移行")
        }
        warming = warm
        meter = NCOFrameMeter()
        lastTick = 0
        timer?.invalidate()
        lastFrameTime = CACurrentMediaTime()
        lastRendered = -.infinity
        lastMedia = -.infinity
        let ticker = Timer(timeInterval:warm ? 0.65 : 1 / Double(max(1,style.fps)),repeats:true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer = ticker
        RunLoop.main.add(ticker,forMode:.common)
    }

    func stop() {
        if let warning { NotificationCenter.default.removeObserver(warning) }
        warning = nil
        generation += 1
        timer?.invalidate()
        timer = nil
        reading?.cancel()
        reading = nil
        connecting?.cancel()
        connecting = nil
        detach()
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
        pc.reset()
    }

    func resize(to width: CGFloat) {
        guard width > 0 else { return }
        self.width = min(style.quality == 3 ? 1920 : 1280,max(320,width))
        lastRendered = -.infinity
    }

    func seek() {
        pc.reconstruct("PiPシーク")
        restoreNext = true
        generation += 1
        _ = input.take()
        frame = nil
        lastFrameTime = CACurrentMediaTime()
        last = -.infinity
        lastMedia = -.infinity
        lastRendered = -.infinity
        clock = NCOPlaybackClock()
    }

    private func apply(_ feed: NCOFeed, at t: Double) {
        guard lastRevision != feed.revision else { return }
        lastRevision = feed.revision
        rows = feed.rows
        pc.update(feed)
        center = feed.center ?? t
        if style.placement.mode != .pc {
            let ids = Set(rows.map(\.id))
            entries.removeAll { !ids.contains($0.id) }
            entryIDs = Set(entries.map(\.id))
            pixelCost = entries.reduce(0) { $0 + $1.image.width * $1.image.height }
            cursor = rows.firstIndex(atOrAfter:last.nextUp)
        }
        lastRendered = -.infinity
    }

    private func refreshWindow(at t: Double) {
        guard reading == nil, let reader else { return }
        if warming, let live = NCOInlineFeed.current, live.key == episode.key,
           live.feed.total > 0, !NCOFeed.needsWindow(t,live.feed.center ?? t) {
            apply(live.feed,at:t)
            return
        }
        guard CACurrentMediaTime() >= retryAfter else { return }
        if center.isFinite && (reader.url == nil || !NCOFeed.needsWindow(t,center)) { return }
        reading = Task { [weak self] in
            let batch = await reader.window(t)
            guard let self, !Task.isCancelled else { return }
            self.reading = nil
            guard let batch else {
                self.retryAfter = CACurrentMediaTime()+1
                if !self.center.isFinite { self.failed?("保存コメントを読み込めませんでした。") }
                return
            }
            let current = (self.engine?.currentTime ?? t)-self.style.delay
            if !NCOFeed.needsWindow(current,t) { self.apply(batch,at:t) }
        }
    }

    // Keep MPV on Metal during inline playback. The low-rate preview is
    // in-memory only. Live software output takes over before backgrounding.
    private func preview(_ mpv: MPVEngine) {
        guard !capturing, mpv.softwareOutput == nil else { return }
        capturing = true
        let token = generation
        mpv.captureCurrentFrame { [weak self] image in
            guard let self else { return }
            guard let image = image?.cgImage, self.warming, token == self.generation else {
                self.capturing = false
                return
            }
            self.queue.async { [weak self] in
                let width = 480
                let height = max(2,min(960,width * image.height / max(1,image.width)))
                var output: CVPixelBuffer?
                CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_32BGRA,nil,&output)
                if let buffer = output, CVPixelBufferLockBaseAddress(buffer,[]) == kCVReturnSuccess {
                    let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
                    let context = CGContext(data:CVPixelBufferGetBaseAddress(buffer),width:width,height:height,
                                            bitsPerComponent:8,bytesPerRow:CVPixelBufferGetBytesPerRow(buffer),
                                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:flags)
                    context?.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
                    CVPixelBufferUnlockBaseAddress(buffer,[])
                    if context == nil { output = nil }
                }
                let result = output
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.capturing = false
                    if let result, self.warming, token == self.generation {
                        self.input.push(result)
                        self.tick(previewReady:true)
                    }
                }
            }
        }
    }

    private func tick(previewReady: Bool = false) {
        guard !processing, let engine, reader != nil, canDeliver() else { return }
        let media = engine.currentTime
        guard media.isFinite, abs(media)<1000000 else { return }
        let now = CACurrentMediaTime()
        let playing = engine.timeControl == .playing
        if warming && !playing && media == lastMedia && lastRendered.isFinite && pcRevision == pc.revision { return }
        if warming, !previewReady, let mpv = engine as? MPVEngine, playing || frame == nil {
            preview(mpv)
            return
        }
        let t = clock.sample(media:media,now:now,rate:Double(engine.rate),playing:playing)
        if !warming && clock.jumped && lastMedia.isFinite { pc.reconstruct("PiPシーク") }
        if lastMedia.isFinite && (media < lastMedia - 0.1 || media - lastMedia > (warming ? 4 : 0.7)) {
            generation += 1
            last = -.infinity
            if !newFrame { frame = nil }
        }
        lastMedia = media
        refreshWindow(at:t - style.delay)
        guard center.isFinite else { return }
        if let latest = input.take() {
            sampled += 1
            frame = latest
            newFrame = true
            lastFrameTime = now
        }
        if !playing { lastFrameTime = now }
        if let item, let output {
            let time = item.currentTime()
            if (output.hasNewPixelBuffer(forItemTime:time) || frame == nil),
               let current = output.copyPixelBuffer(forItemTime:time,itemTimeForDisplay:nil) {
                sampled += 1
                frame = current
                newFrame = true
                lastFrameTime = now
            }
        }
        NCODiagnostics.shared.picture.frames = sampled
        if playing && now-lastFrameTime > 1.6, let av = engine as? AVPlayerEngine, outputRetries < 2 {
            outputRetries += 1
            NCODiagnostics.shared.picture.retries += 1
            generation += 1
            frame = nil
            detach()
            connect(av)
            return
        }
        if playing && lastFrameTime.isFinite && now - lastFrameTime > 4 {
            failed?("映像フレームの出力が途切れたため合成を停止しました。")
            return
        }
        guard let source = frame,
              newFrame || t != lastRendered || (style.placement.mode == .pc ? pcRevision != pc.revision : cursor < rows.firstIndex(atOrAfter:(t - style.delay).nextUp)) else { return }
        let w = Double(CVPixelBufferGetWidth(source)), h = Double(CVPixelBufferGetHeight(source))
        guard w > 0, h > 0 else { return }
        let renderWidth = warming ? 480.0 : width
        let scale = min(1,renderWidth / w,(style.quality == 3 ? 1440.0 : 960.0) / h)
        let size = CGSize(width:max(2,floor(w * scale / 2) * 2),height:max(2,floor(h * scale / 2) * 2))
        let start = CACurrentMediaTime()
        if !warming {
            load.sample(interval:now-lastTick,hz:style.fps,thermal:ProcessInfo.processInfo.thermalState.rawValue,
                        policy:style.policy,playing:playing)
            lastTick = now
        }
        let overlays = overlays(at:t,size:size)
        // Never arm the automatic controller with a placeholder frame
        // while the PC layout for this point in the episode is pending.
        if (warming || restoreNext) && style.placement.mode == .pc && pc.isPreparing {
            NCODiagnostics.shared.picture.composition = "配置・画像待ち"
            return
        }
        restoreNext = false
        NCODiagnostics.shared.picture.composition = "合成中"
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
                guard self.generation == token, self.canDeliver() else { return }
                guard let result else {
                    self.failures += 1
                    if self.failures >= 8 { self.failed?("この映像の画素形式またはメモリ容量では合成できません。") }
                    return
                }
                self.failures = 0
                let completed = CACurrentMediaTime()
                let elapsed = (completed-start)*1000
                if self.warming {
                    NCODiagnostics.shared.warmCost = elapsed
                    NCODiagnostics.shared.warmFrames += 1
                } else if self.style.monitor > 0 {
                    self.meter.recordRender(elapsed)
                    var stats = self.pc.stats
                    if self.meter.update(completed,target:self.style.fps,stats:&stats) {
                        stats.clockErrorMS = self.clock.errorMS
                        stats.media = t
                        stats.rate = Double(self.engine?.rate ?? 0)
                        stats.target = self.style.fps
                        stats.thermal = ProcessInfo.processInfo.thermalState.rawValue
                        stats.load = self.load.level
                        stats.policy = self.style.policy
                        if self.style.placement.mode != .pc { stats.drawn = self.entries.count }
                        NCODiagnostics.shared.append(stats)
                    }
                }
                NCODiagnostics.shared.picture.composition = "合成済"
                self.deliver?(result)
            }
        }
    }

    private func overlays(at media: Double, size: CGSize) -> [NCOPiPImage] {
        let t = media - style.delay
        var result: [NCOPiPImage]
        if style.placement.mode == .pc {
            let quality = style.quality == 0 ? 0.6 : style.quality == 1 ? 0.85 : 1.0
            let cap = load.admission(style.limit,policy:style.policy)
            result = []
            result.reserveCapacity(min(cap,max(16,pc.stats.drawn)))
            pc.render(at:t,size:size,style:style,resolution:quality,cap:cap,opacity:opacity,
                      rate:Double(engine?.rate ?? 1),pressure:load.level,warming:warming) { _,image in
                result.append(image)
            }
            pcRevision = pc.revision
            if size != lastSize { lastSize = size; lastCue = nil }
        } else {
            result = customOverlays(at:t,size:size)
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

    private func customOverlays(at t: Double, size: CGSize) -> [NCOPiPImage] {
        let life = 5 / max(0.25,style.speed)
        let fontSize: Double = inherits ? Double(size.height) * Self.inlineFontRatio * style.scale :
            max(8, Double(size.height) / 16 * style.scale)
        let pitch = max(6,ceil(fontSize * 1.65) + style.spacing)
        let area = style.placement.area(size.height,full:style.full)
        let reconstructing = size != lastSize || t < last || t - last > 0.6
        if reconstructing {
            customRestoreThrough = t
            lastSize = size
            positions.reset(height:area,pitch:pitch)
            entries.removeAll(keepingCapacity:true)
            entryIDs.removeAll(keepingCapacity:true)
            pixelCost = 0
            cursor = rows.firstIndex(atOrAfter:t - life)
            lastCue = nil
            cueImage = nil
        }
        last = t
        for i in entries.indices.reversed() where entries[i].path.start + entries[i].path.duration <= t {
            let expired = entries.remove(at:i)
            entryIDs.remove(expired.id)
            let image = expired.image
            pixelCost -= image.width * image.height
        }
        let end = rows.firstIndex(atOrAfter:t.nextUp)
        cursor = max(cursor,end - max(style.limit,100))
        let deadline = CACurrentMediaTime() + 0.004
        let cap = load.admission(style.limit,policy:style.policy)
        while cursor < end && entries.count < cap && CACurrentMediaTime() < deadline {
            let index = cursor
            cursor += 1
            let row = rows[index]
            guard !entryIDs.contains(row.id) else { continue }
            if row.time > customRestoreThrough && !warming && t-row.time > 0.09 { continue }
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
            entryIDs.insert(row.id)
            entries.append(Entry(id:row.id,path:path,y:y,image:image))
            pixelCost += image.width * image.height
        }
        if entries.count >= cap { cursor = end }
        let result = entries.map { entry in
            let rect = CGRect(x:entry.path.x(at:t,screen:size.width).rounded(),y:entry.y.rounded(),
                              width:Double(entry.image.width),height:Double(entry.image.height))
            return NCOPiPImage(image:entry.image,rect:rect,alpha:opacity)
        }
        return result
    }
}
#endif

#if os(iOS)
import SwiftUI

// This lives alongside the episode view, never inside an extension web view.
// Avoid reopening an archive on each display refresh or while another PiP owns it.
struct NCOAutoPiP: View {
    let episode: NCOEpisode
    let engine: any PlaybackEngine
    let cues: [SubtitleCue]
    let subtitleDelay: Double
    let available: Bool
    @AppStorage("nco.pip.enabled") private var enabled = true
    @AppStorage("nco.pip.auto") private var auto = true
    @AppStorage("nco.pip.inherit") private var inherit = true
    @AppStorage("nco.pip.scale") private var size = 1.0
    @AppStorage("nco.pip.opacity") private var alpha = 0.92
    @AppStorage("nco.pip.limit") private var limit = 80
    @AppStorage("nco.pip.placement") private var placement = 2
    @AppStorage("nco.pip.fps") private var fps = 0
    let style: NCOAppearance
    let opacity: Double
    let filters: [String]

    private struct Key: Equatable {
        let engine: ObjectIdentifier
        let episode: NCOEpisode
        let cue: UUID?
        let offset: Double
        let active, inherit: Bool
        let size, alpha, opacity: Double
        let limit, placement, fps: Int
        let style: NCOAppearance
        let filters: [String]
    }

    var body: some View {
        let key = Key(engine:ObjectIdentifier(engine),episode:episode,cue:cues.first?.id,offset:subtitleDelay,
                      active:available && enabled && auto,inherit:inherit,size:size,alpha:alpha,opacity:opacity,
                      limit:limit,placement:placement,fps:fps,style:style,filters:filters)
        Color.clear.task(id:key) { @MainActor in
            guard !Task.isCancelled else { return }
            let pip = MPVPictureInPicture.shared
            pip.disarm()
            guard key.active else { return }
            try? await Task.sleep(nanoseconds:350_000_000)
            while !Task.isCancelled {
                if !pip.ready, UIApplication.shared.applicationState == .active, engine.timeControl == .playing {
                    let video = NCOPiPVideo(engine:engine,episode:episode,cues:cues,subtitleDelay:subtitleDelay)
                    pip.prepare(engine:engine,video:video,speed:engine.rate)
                }
                try? await Task.sleep(nanoseconds:2_000_000_000)
            }
        }.onDisappear { MPVPictureInPicture.shared.disarm() }
    }
}
#endif
