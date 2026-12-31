import Foundation

enum NCOLoginPolicy {
    static let nico: Set<String> = ["www.nicovideo.jp", "nicovideo.jp", "account.nicovideo.jp",
                                    "secure.nicovideo.jp", "oauth.nicovideo.jp"]
    static let apple: Set<String> = ["appleid.apple.com", "account.apple.com", "idmsa.apple.com"]

    static func allows(_ url: URL?, interactive: Bool) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else { return false }
        return interactive ? nico.contains(host) || apple.contains(host) : host == "www.nicovideo.jp"
    }
}

enum NCOLoadPlan {
    static let multipliers = [1,2,3,5,10,20,50,100,200,500]
    static func unit(seconds: Int) -> Int {
        seconds < 60 ? 100 : seconds < 300 ? 250 : seconds < 600 ? 500 : 1000
    }
    static func estimate(seconds: [Int], multiplier: Int) -> Int {
        guard multiplier > 0 else { return 0 }
        return seconds.reduce(0) { $0 + unit(seconds:$1) * min(10000,multiplier) }
    }
}

enum NCODisplayPolicy {
    static func fps(_ requested: Int, maximum: Int) -> Int {
        min(requested > 0 ? requested : maximum, max(1,maximum))
    }
    static func scale(_ quality: Int, display: Double, native: Double) -> Double {
        let screen = max(1,display)
        switch quality {
        case 0: return 1
        case 1: return min(2,screen)
        case 2: return screen
        default: return native > 0 ? native : screen
        }
    }
}

// MPV can report a single media timestamp across several display refreshes.
// Interpolate between samples, but stop extrapolation if playback stalls.
struct NCOPlaybackClock {
    private var observed = -Double.infinity
    private var host = 0.0
    private var changed = 0.0
    private var output = 0.0
    private var speed = 0.0
    private(set) var jumped = false
    // Difference from the latest reported media time, not an estimate of
    // the audio/video sync error. A discrete MPV sample can trail the clock.
    var errorMS: Double? { observed.isFinite ? (output-observed)*1000 : nil }

    mutating func sample(media: Double, now: Double, rate: Double, playing: Bool) -> Double {
        let step = now - host
        let advancing = playing && rate > 0 && rate.isFinite
        let prediction = output + step * speed
        // Pausing can expose a precise time while the first resumed frame
        // still reports the preceding 24 Hz timestamp. Do not seek backwards
        // or reopen admission for the posts that were denied before pause.
        let roundedResume = advancing && speed == 0 && observed.isFinite &&
            media < observed && observed-media <= 1.0/24+1e-6 && step >= 0 && step <= 0.4
        let fresh = media != observed
        // Comparing the prediction to an unchanged MPV timestamp used to
        // rewind a moving comment every 0.30/rate seconds on sparse input.
        jumped = !observed.isFinite || step < 0 || step > 0.4 ||
            (!roundedResume && fresh && (media < observed - 0.02 || abs(media - prediction) > 0.30))
        if roundedResume {
            changed = now
        } else if jumped || !advancing || speed == 0 {
            output = media
            changed = now
        } else if fresh {
            let error = media - prediction
            output = max(output, prediction + max(-0.002, min(0.002,error * 0.12)))
            changed = now
        } else if now - changed <= 0.25 {
            output = prediction
        }
        observed = media
        host = now
        speed = advancing ? rate : 0
        return output
    }
}
