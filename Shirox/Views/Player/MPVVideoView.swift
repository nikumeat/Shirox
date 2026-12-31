import QuartzCore
import SwiftUI

#if os(iOS) || os(tvOS)
import UIKit

/// The MPV engine's picture: its Metal layer, kept the size of the view.
struct MPVVideoView: UIViewRepresentable {
    let engine: MPVEngine
    /// Crop to fill the screen rather than fit the whole picture.
    var filled = false
    #if os(iOS)
    /// Off on a mirrored TV: Picture in Picture belongs to the phone's player.
    var hostsPictureInPicture = true
    #endif

    func makeUIView(context: Context) -> MPVLayerHostView {
        #if os(iOS)
        MPVLayerHostView(hosting: engine.layer, hostsPictureInPicture: hostsPictureInPicture)
        #else
        MPVLayerHostView(hosting: engine.layer)
        #endif
    }

    func updateUIView(_ view: MPVLayerHostView, context: Context) {
        view.hosted = engine.layer
        engine.setFillsScreen(filled)
    }
}

final class MPVLayerHostView: UIView {
    /// A new engine (a rebuild or a fallback) brings a new layer.
    var hosted: CALayer {
        didSet {
            guard oldValue !== hosted else { return }
            oldValue.removeFromSuperlayer()
            attach()
        }
    }

    private var hostsPictureInPicture = false

    init(hosting layer: CALayer, hostsPictureInPicture: Bool = true) {
        hosted = layer
        super.init(frame: .zero)
        backgroundColor = .black
        attach()
        #if os(iOS)
        // Picture in Picture's layer, over the Metal one.
        self.hostsPictureInPicture = hostsPictureInPicture
        if hostsPictureInPicture { MPVPictureInPicture.shared.attach(to: self.layer) }
        #endif
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func attach() {
        hosted.contentsScale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        // Under Picture in Picture's layer.
        layer.insertSublayer(hosted, at: 0)
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let screen = window?.screen { hosted.contentsScale = screen.nativeScale }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // No implicit animation: the picture follows rotation and Fill at once.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        #if os(iOS)
        if hostsPictureInPicture { MPVPictureInPicture.shared.layout(in: layer, bounds: bounds) }
        #endif
        CATransaction.commit()
    }
}

#elseif os(macOS)
import AppKit

/// The MPV engine's picture: its Metal layer, kept the size of the view.
struct MPVVideoView: NSViewRepresentable {
    let engine: MPVEngine
    var filled = false

    func makeNSView(context: Context) -> MPVLayerHostView {
        MPVLayerHostView(hosting: engine.layer)
    }

    func updateNSView(_ view: MPVLayerHostView, context: Context) {
        view.hosted = engine.layer
        engine.setFillsScreen(filled)
    }
}

final class MPVLayerHostView: NSView {
    var hosted: CALayer {
        didSet {
            guard oldValue !== hosted else { return }
            oldValue.removeFromSuperlayer()
            attach()
        }
    }

    init(hosting layer: CALayer) {
        hosted = layer
        super.init(frame: .zero)
        wantsLayer = true
        self.layer?.backgroundColor = NSColor.black.cgColor
        attach()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func attach() {
        hosted.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        layer?.addSublayer(hosted)
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { hosted.contentsScale = window.backingScaleFactor }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hosted.frame = bounds
        CATransaction.commit()
    }
}
#endif

#if os(iOS)
import AVKit
import CoreMedia

// One foreground policy for both AVPlayerLayer and sample-buffer PiP. It
// outlives SwiftUI's onDisappear when a manually started PiP puts the player away.
@MainActor
final class NCOPiPLifecycle: NSObject {
    static let shared = NCOPiPLifecycle()
    static let visibilityChanged = Notification.Name("Shirox.NCOInlineVisibility")
    private(set) weak var window: UIWindow?
    private weak var owner: AVPictureInPictureController?
    private var state = NCOPiPReturn()
    private var check: Task<Void,Never>?
    var hasTrip: Bool { state.trip }
    var hidesInline: Bool { state.hidesInline || MPVPictureInPicture.shared.waitingForMetal }
    var ownsPlayback: Bool { state.phase != .idle }

    override private init() {
        super.init()
        let center = NotificationCenter.default
        for name in [UIScene.didEnterBackgroundNotification, UIApplication.didEnterBackgroundNotification] {
            center.addObserver(self,selector:#selector(background(_:)),name:name,object:nil)
        }
        for name in [UIScene.didActivateNotification, UIApplication.didBecomeActiveNotification] {
            center.addObserver(self,selector:#selector(activated(_:)),name:name,object:nil)
        }
    }

    func bind(_ window: UIWindow?) {
        guard let window else { return }
        self.window = window
        if owner == nil {
            // Teardown may have released a native coordinator before didStop.
            state.end()
            state.didActivate()
            publish()
        }
    }

    // The player can be detached during PiP. Keep its original window, never
    // the first connected scene (which may belong to another iPad window).
    private func belongs(_ note: Notification) -> Bool {
        guard let window else { return false }
        if let scene = note.object as? UIScene { return window.windowScene === scene }
        return true
    }
    private var foreground: Bool {
        guard let window, !window.isHidden, window.alpha > 0, window.rootViewController != nil,
              UIApplication.shared.applicationState == .active else { return false }
        if let scene = window.windowScene {
            guard scene.activationState == .foregroundActive else { return false }
            if let key = scene.windows.first(where: { $0.isKeyWindow && $0.windowLevel == .normal }),
               key !== window { return false }
        }
        return true
    }

    @objc private func background(_ note: Notification) {
        guard belongs(note) else { return }
        state.didEnterBackground()
        check?.cancel()
        check = nil
    }
    @objc private func activated(_ note: Notification) {
        guard belongs(note) else { return }
        if let scene = window?.windowScene, scene.activationState == .background { return }
        state.didActivate()
        schedule()
    }

    func beginning(_ controller: AVPictureInPictureController) {
        if owner === controller { return }
        guard owner == nil else { return }
        if state.phase != .idle {
            state.end()
            publish()
        }
        owner = controller
        state.begin()
    }
    func started(_ controller: AVPictureInPictureController) {
        beginning(controller)
        guard owner === controller, state.phase == .starting else { return }
        state.didStart()
        publish()
        if !state.trip && foreground { PlayerPresenter.shared.hidePlayerForPictureInPicture() }
        schedule()
    }
    func stopping(_ controller: AVPictureInPictureController) {
        guard owner === controller else { return }
        state.willStop()
        check?.cancel()
        check = nil
    }
    func ended(_ controller: AVPictureInPictureController) {
        guard owner === controller else { return }
        owner = nil
        check?.cancel()
        check = nil
        state.end()
        publish()
    }
    func publish() {
        NotificationCenter.default.post(name:Self.visibilityChanged,object:nil)
    }

    private func schedule() {
        guard state.trip, state.phase == .playing, !state.background, let controller = owner else { return }
        let token = state.generation
        check?.cancel()
        check = Task { @MainActor [weak self, weak controller] in
            // Scene activation can precede the window becoming key or the
            // AVKit start animation finishing. Never stop on a stale timer.
            for _ in 0..<25 {
                do { try await Task.sleep(nanoseconds:60_000_000) } catch { return }
                guard let self, let controller, self.owner === controller,
                      self.state.generation == token, self.state.phase == .playing else { return }
                guard self.foreground, controller.isPictureInPictureActive else { continue }
                let enabled = UserDefaults.standard.object(forKey:"nco.pip.autoReturn") as? Bool ?? true
                guard self.state.claim(enabled:enabled,foreground:true) else { return }
                // Retain the same hosting controller. Calling stop first can
                // otherwise be interpreted as closing the episode altogether.
                PlayerPresenter.shared.restorePlayerFromPictureInPicture(automatic:true) { [weak self,weak controller] ok in
                    guard let self, let controller, self.owner === controller else { return }
                    let active = self.foreground
                    if self.state.restored(token,success:ok,foreground:active) {
                        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
                    } else if self.state.trip {
                        self.schedule()
                    }
                }
                return
            }
        }
    }
}

/// Picture in Picture for the MPV engine. iOS takes only AVPlayer's picture or frames handed to an
/// `AVSampleBufferDisplayLayer`, and mpv draws straight into Metal, so for Picture in Picture mpv
/// moves to its software renderer, whose frames go into that layer, and back to Metal after.
///
/// Drawing on the CPU costs far more than Metal — about 12 ms a 1080p frame on an iPhone 16 — so it
/// lasts only as long as Picture in Picture does, at no more than its window's size.
@MainActor
final class MPVPictureInPicture: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate,
    AVPictureInPictureControllerDelegate {
    static let shared = MPVPictureInPicture()

    /// Over mpv's own picture: shown while it's fed, and until mpv's picture is back under it.
    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private weak var engine: (any PlaybackEngine)?
    private var composite: NCOPiPVideo?
    private var report: ((String) -> Void)?
    private var playbackRate: Float = 1
    private var sessionState = NCOPiPSession()
    private var request: UUID { sessionState.token }
    private var nextWarm = 0.0
    private var attempts = 0
    private var lastSample = -Double.infinity
    private var requestedStart = false
    private weak var inlinePlayer: AVPlayerLayer?
    private weak var detached: AVPlayerLayer?
    private var interrupted: String?
    // Prepared never calls startPictureInPicture(). Only iOS can initiate
    // an automatic transition. Both paths promote the same display layer.
    private var prepared: Bool { get { sessionState.prepared } set { sessionState.prepared = newValue } }
    private var leaving: Bool { get { sessionState.leaving } set { sessionState.leaving = newValue } }
    private var native: Bool { get { sessionState.native } set { sessionState.native = newValue } }
    var busy: Bool { sessionState.busy }
    var ready: Bool { prepared || busy || native || isReturning }

    @discardableResult
    func setNative(_ value: Bool) -> Bool {
        if value {
            guard !busy, !native else { return false }
            disarm()
            NCODiagnostics.shared.picture.begin(engine:"AVPlayer",source:"通常")
        } else if native { NCODiagnostics.shared.picture.controller = "通常終了" }
        native = value
        return true
    }

    func disarm() {
        if prepared && !busy { finish() }
        attempts = 0
        nextWarm = 0
    }

    func prepare(engine: any PlaybackEngine, video: NCOPiPVideo, speed: Float) {
        guard !ready, CACurrentMediaTime() >= nextWarm, UIApplication.shared.applicationState == .active else { return }
        toggle(engine:engine,video:video,speed:speed,warming:true)
    }

    func leavingInline() {
        guard prepared, !leaving, hasFrame, let engine, engine.timeControl == .playing else { return }
        guard composite?.canDeliver() == true, CACurrentMediaTime()-lastSample < 3 else {
            if prepared { fail("自動PiPの合成映像が更新されていません。") }
            return
        }
        if let controller { NCOPiPLifecycle.shared.beginning(controller) }
        leaving = true
        NCODiagnostics.shared.picture.controller = "自動移行中"
        if engine.rate > 0 { playbackRate = engine.rate }
        composite?.setWarm(false)
        guard enableLiveMPV() else { fail("MPVの自動PiP映像出力を開始できません。"); return }
        syncTimebase()
        controller?.invalidatePlaybackState()
        let session = request
        // App switching, Control Center or a disabled system option can
        // produce a resign-active without any PiP delegate callbacks.
        DispatchQueue.main.asyncAfter(deadline:.now()+2.5) { [weak self] in
            guard let self, session == self.request, self.prepared && self.leaving else { return }
            let background = UIApplication.shared.applicationState == .background
            self.fail("iOSから自動PiPの開始通知が届きませんでした。")
            if background && !UserDefaults.standard.bool(forKey:"playerPlayInBackground") { engine.pause() }
        }
    }

    func becameActive() {
        if prepared && leaving && !NCOPiPLifecycle.shared.hasTrip { finish() }
    }

    private func enableLiveMPV() -> Bool {
        guard let mpv = engine as? MPVEngine, let input = composite?.input else { return true }
        guard let output = mpv.beginSoftwareOutput({ buffer in input.push(buffer) }) else { return false }
        output.setMaxWidth(960)
        return true
    }

    private func promote() {
        guard prepared else { return }
        prepared = false
        isStarting = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.zPosition = 1
        CATransaction.commit()
        if let rate = engine?.rate, rate > 0 { playbackRate = rate }
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        if !leaving { composite?.setWarm(false) }
        leaving = false
        guard enableLiveMPV() else {
            fail("MPVのPiP映像出力を開始できませんでした。")
            return
        }
        syncTimebase()
    }
    func holds(_ layer: AVPlayerLayer) -> Bool { detached === layer }
    private var timebase: CMTimebase?
    private var possibleObservation: NSKeyValueObservation?
    private var syncTimer: Timer?
    private var hasFrame = false
    private var isStarting: Bool { get { sessionState.starting } set { sessionState.starting = newValue } }
    private(set) var isActive: Bool { get { sessionState.active } set { sessionState.active = newValue } }
    /// mpv is on its way back to Metal and the layer is waiting for its picture.
    private var isReturning = false
    var waitingForMetal: Bool { isReturning }

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.black.cgColor
        displayLayer.isHidden = true
        var created: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(),
                                        timebaseOut: &created)
        if let created {
            CMTimebaseSetTime(created, time: .zero)
            CMTimebaseSetRate(created, rate: 0)
            displayLayer.controlTimebase = created
            timebase = created
        }
    }

    /// Picture in Picture can only be made for a layer that's in a window.
    func attach(to host: CALayer, player: AVPlayerLayer? = nil) {
        inlinePlayer = player
        if displayLayer.superlayer !== host {
            displayLayer.removeFromSuperlayer()
            host.addSublayer(displayLayer)
        }
    }

    private func setupController() {
        guard controller == nil, displayLayer.superlayer != nil,
              AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer,
                                                                playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        self.controller = controller
    }

    func layout(in host: CALayer, bounds: CGRect) {
        guard displayLayer.superlayer === host else { return }
        displayLayer.frame = bounds
    }

    func toggle(engine: any PlaybackEngine, video: NCOPiPVideo? = nil, speed: Float, warming: Bool = false,
                onFailure: ((String) -> Void)? = nil) {
        let status = NCODiagnostics.shared
        let reusable = !warming && hasFrame && self.engine === engine &&
            CACurrentMediaTime()-lastSample < 2 && (video.map { composite?.matches($0) == true } ?? false)
        switch sessionState.action(warm:warming,reusable:reusable) {
        case .stop: controller?.stopPictureInPicture(); return
        case .reject:
            if !warming { onFailure?(native ? "通常PiPが使用中です。" : "PiPの開始処理中です。") }
            return
        case .promote:
            report = onFailure
            status.picture.source = "手動"
            status.picture.controller = "自動準備から手動へ"
            playbackRate = speed > 0 ? speed : 1
            promote()
            guard isStarting else { return }
            startIfReady()
            scheduleTimeout(request)
            return
        case .replace: finish()
        case .start: break
        }
        status.picture.begin(engine:engine is AVPlayerEngine ? "AVPlayer" : "MPV",
                             source:video == nil ? "通常" : (warming ? "自動" : "手動"))
        if warming { status.picture.retries = attempts }
        setupController()
        guard let controller, displayLayer.superlayer != nil else {
            let reason = displayLayer.superlayer == nil ? "映像レイヤーが画面に接続されていません。" :
                "この環境ではサンプルバッファのPiPが利用できません。"
            status.picture.fail(reason)
            onFailure?(reason)
            return
        }
        sessionState.begin(warm:warming)
        let session = request
        self.engine = engine
        playbackRate = speed > 0 ? speed : 1
        report = onFailure
        composite = video
        interrupted = nil
        requestedStart = false
        hasFrame = false
        syncTimebase()
        let layer = displayLayer
        let timebase = timebase
        // Keep a full-sized, opaque sample buffer layer mounted below the
        // inline picture. A hidden/transparent layer is not a reliable source.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.zPosition = warming ? -1 : 1
        layer.isHidden = false
        CATransaction.commit()
        if !warming, let mpv = engine as? MPVEngine {
            let input = video?.input
            let output = mpv.beginSoftwareOutput { buffer in
                if let input {
                    input.push(buffer)
                } else {
                    Self.enqueue(buffer,on:layer,timebase:timebase,session:session)
                }
            }
            guard let output else {
                fail("MPVのソフトウェア映像出力を開始できませんでした。")
                return
            }
            output.setMaxWidth(video == nil ? UIScreen.main.nativeBounds.width : 960)
        }
        if let video {
            video.start(warming:warming,deliver:{ [weak self] buffer in
                guard let self, self.request == session else { return }
                Self.enqueue(buffer,on:layer,timebase:timebase,session:session)
            },failed:{ [weak self] message in
                guard let self, self.request == session else { return }
                self.fail(message)
            })
            guard isStarting || prepared else { return }
        }
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options:[.initial,.new]) { _,_ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let pip = MPVPictureInPicture.shared
                    if pip.request == session { pip.startIfReady() }
                }
            }
        }
        startSyncTimer()
        scheduleTimeout(session)
    }

    private func scheduleTimeout(_ session: UUID) {
        let deadline = sessionState.nextDeadline()
        DispatchQueue.main.asyncAfter(deadline:.now() + 12) { [weak self] in
            guard let self, self.request == session, self.sessionState.deadline == deadline,
                  self.isStarting || (self.prepared && !self.hasFrame) else { return }
            self.fail(self.hasFrame ? "iOSのPiPコントローラーが開始可能になりませんでした。" :
                      self.composite?.timeoutReason ?? "MPVから映像フレームが届きませんでした。")
        }
    }

    private func receivedFrame(_ session: UUID) {
        guard session == request else { return }
        lastSample = CACurrentMediaTime()
        guard !hasFrame else { return }
        attempts = 0
        nextWarm = 0
        NCODiagnostics.shared.picture.controller = controller?.isPictureInPicturePossible == true ? "開始可能" : "iOS待ち"
        hasFrame = true
        if prepared {
            controller?.canStartPictureInPictureAutomaticallyFromInline = true
            controller?.invalidatePlaybackState()
        } else {
            startIfReady()
        }
    }

    private func fail(_ message: String) {
        NCODiagnostics.shared.picture.fail(message)
        if prepared {
            attempts = min(12,attempts+1)
            nextWarm = CACurrentMediaTime() + min(30,Double(attempts)*2)
        }
        if isActive {
            guard interrupted == nil else { return }
            interrupted = message
            if UIApplication.shared.applicationState == .active {
                PlayerPresenter.shared.restorePlayerFromPictureInPicture { [weak self] _ in
                    self?.controller?.stopPictureInPicture()
                }
            } else {
                // Don't close the retained player while backgrounded. Restore the
                // UI and offer native PiP as soon as foreground presentation is legal.
                NotificationCenter.default.addObserver(self,selector:#selector(resumeAfterFailure),
                    name:UIApplication.didBecomeActiveNotification,object:nil)
            }
            return
        }
        let notify = report
        finish()
        notify?(message)
    }

    @objc private func resumeAfterFailure() {
        guard isActive, interrupted != nil else { return }
        PlayerPresenter.shared.restorePlayerFromPictureInPicture { [weak self] _ in
            self?.controller?.stopPictureInPicture()
        }
    }

    /// Ends Picture in Picture for a player that's closing, so its window doesn't stay frozen.
    func stop() {
        native = false
        if isActive { controller?.stopPictureInPicture() }
        if isStarting || isActive || prepared { finish() }
    }

    private func startIfReady() {
        guard hasFrame, let controller else { return }
        if prepared {
            NCODiagnostics.shared.picture.controller = controller.isPictureInPicturePossible ? "自動待機" : "iOS待ち"
            return
        }
        guard isStarting, !requestedStart, controller.isPictureInPicturePossible else { return }
        NCODiagnostics.shared.picture.controller = "起動中"
        requestedStart = true
        possibleObservation = nil
        NCOPiPLifecycle.shared.beginning(controller)
        controller.startPictureInPicture()
    }

    /// Back to Metal, whatever state Picture in Picture got to.
    private func finish() {
        NotificationCenter.default.removeObserver(self,name:UIApplication.didBecomeActiveNotification,object:nil)
        sessionState.end()
        if NCODiagnostics.shared.picture.failure == nil { NCODiagnostics.shared.picture.controller = "終了" }
        requestedStart = false
        hasFrame = false
        controller?.canStartPictureInPictureAutomaticallyFromInline = false
        possibleObservation = nil
        controller?.delegate = nil
        let finished = controller
        controller = nil
        composite?.stop()
        composite = nil
        report = nil
        restoreVideoLayer()
        isStarting = false
        isActive = false
        possibleObservation = nil
        syncTimer?.invalidate()
        syncTimer = nil
        returnToMetal()
        engine = nil
        if let finished { NCOPiPLifecycle.shared.ended(finished) }
    }

    /// mpv back on Metal, and this layer gone once mpv's picture is back under it: gone at once,
    /// it showed whatever the Metal layer last held — a flash of an old frame, or black.
    private func restoreVideoLayer() {
        if let detached, let av = engine as? AVPlayerEngine {
            detached.player = av.player
        }
        detached = nil
    }

    private func returnToMetal() {
        guard !isReturning else { return }
        guard let engine = engine as? MPVEngine, engine.softwareOutput != nil else {
            hideLayer()
            return
        }
        isReturning = true
        engine.endSoftwareOutput { [weak self] in
            guard let self else { return }
            self.isReturning = false
            defer { NCOPiPLifecycle.shared.publish() }
            // Picture in Picture started again meanwhile, and has the layer now.
            guard !self.isStarting, !self.isActive, !self.prepared else { return }
            self.hideLayer()
        }
    }

    private func hideLayer() {
        if #available(iOS 17.0, *) {
            displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        } else {
            displayLayer.flushAndRemoveImage()
        }
        displayLayer.isHidden = true
    }

    /// Picture in Picture's clock and play state follow the engine's.
    private func syncTimebase() {
        guard let timebase, let engine else { return }
        CMTimebaseSetTime(timebase, time: CMTime(seconds: engine.currentTime, preferredTimescale: 600))
        CMTimebaseSetRate(timebase, rate: engine.timeControl == .playing ? Double(engine.rate) : 0)
    }

    private func startSyncTimer() {
        syncTimer?.invalidate()
        syncTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                let pip = MPVPictureInPicture.shared
                pip.syncTimebase()
                pip.controller?.invalidatePlaybackState()
            }
        }
    }

    /// A frame on its way from MPV's render thread to the main thread.
    private struct Frame: @unchecked Sendable {
        let layer: AVSampleBufferDisplayLayer
        let sample: CMSampleBuffer
    }

    nonisolated static func enqueue(_ buffer: CVPixelBuffer, on layer: AVSampleBufferDisplayLayer, timebase: CMTimebase?, session: UUID) {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                     formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: timebase.map { CMTimebaseGetTime($0) } ?? .zero,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                                                 formatDescription: format, sampleTiming: &timing,
                                                 sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // The buffer is built on MPV's render thread; the layer takes it on the main thread,
        // where the SDK has it. Neither type is marked Sendable, but each is only handed over.
        let frame = Frame(layer: layer, sample: sample)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let owner = MPVPictureInPicture.shared
                guard owner.request == session, owner.composite?.canDeliver() != false else { return }
                let layer = frame.layer, sample = frame.sample
                if #available(iOS 17.0, *) {
                    let renderer = layer.sampleBufferRenderer
                    if renderer.status == .failed { renderer.flush() }
                    renderer.enqueue(sample)
                } else {
                    if layer.status == .failed { layer.flush() }
                    layer.enqueue(sample)
                }
                owner.receivedFrame(session)
            }
        }
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                setPlaying playing: Bool) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            if playing { engine?.rate = playbackRate } else { engine?.pause() }
            syncTimebase()
            pictureInPictureController.invalidatePlaybackState()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        MainActor.assumeIsolated {
            guard let duration = engine?.duration, duration > 0 else {
                return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
            }
            return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
        }
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { engine?.timeControl == .paused }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            // Points, not pixels.
            let width = CGFloat(newRenderSize.width) * UIScreen.main.scale
            composite?.resize(to:width)
            (engine as? MPVEngine)?.softwareOutput?.setMaxWidth(composite == nil ? width : min(width,1920))
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                skipByInterval skipInterval: CMTime,
                                                completion completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController, let engine else { return completionHandler() }
            let target = max(0,min(engine.duration ?? .infinity,engine.currentTime + skipInterval.seconds))
            composite?.seek()
            engine.seek(to:target, precision:.fast) { _ in
                MPVPictureInPicture.shared.syncTimebase()
                completionHandler()
            }
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            NCOPiPLifecycle.shared.beginning(pictureInPictureController)
            guard prepared else { return }
            requestedStart = true
            possibleObservation = nil
            promote()
            scheduleTimeout(request)
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            if prepared { promote() }
            guard isStarting else { pictureInPictureController.stopPictureInPicture(); return }
            isStarting = false
            isActive = true
            NCODiagnostics.shared.picture.controller = "再生中"
            if composite != nil, let av = engine as? AVPlayerEngine,
               let host = inlinePlayer, host.player === av.player {
                detached = host
                host.player = nil
            }
            NCOPiPLifecycle.shared.started(pictureInPictureController)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                failedToStartPictureInPictureWithError error: Error) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            fail("PiPを開始できませんでした（iOSエラー \((error as NSError).code)）。")
        }
    }

    /// mpv starts back to Metal as the window starts shrinking back, so its picture is there by
    /// the time the window has gone.
    nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            NCOPiPLifecycle.shared.stopping(pictureInPictureController)
            restoreVideoLayer()
            returnToMetal()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return }
            let error = interrupted
            let notify = report
            finish()
            if let error { notify?(error) }
            PlayerPresenter.shared.pictureInPictureDidStop()
        }
    }

    /// The player's screen, put away while Picture in Picture played, back as it was.
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        MainActor.assumeIsolated {
            guard controller === pictureInPictureController else { return completionHandler(false) }
            NCOPiPLifecycle.shared.stopping(pictureInPictureController)
            PlayerPresenter.shared.restorePlayerFromPictureInPicture(completion: completionHandler)
        }
    }
}
#endif
