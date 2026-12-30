// Adapted from @midra/nco-utils 1.5.2 compare, search and title-variants (MIT).
import Foundation

struct NCOQuery {
    let title: String
    let episode: Int
    var subtitle: String?
    var duration: Int?

    private static let aliases = [
        ["STEINS;GATE", "シュタインズ・ゲート"],
        ["その着せ替え人形は恋をする", "その着せ替え人形(ビスク・ドール)は恋をする"],
        ["人造昆虫カブトボーグ", "人造昆虫カブトボーグ VxV"]
    ]
    private static let digits = "0-9〇零一二三四五六七八九十百千"
    private static let marker = try! NSRegularExpression(pattern:
        "(?:第\\s*([\(digits)]+)\\s*(?:話|幕|回|夜|限)|([\(digits)]+)\\s*話|(?:#|episode|ep\\.?|エピソード|page|story|其ノ)\\s*([\(digits)]+)(?![\(digits)]|\\.[0-9]))")
    private static let season = try! NSRegularExpression(pattern:
        "(?:第?([\(digits)]+)(?:期|シーズン)|(?:season|シーズン|シリーズ)([\(digits)]+)|([0-9]+)(?:nd|rd|th|st)season)$")
    private static let blocked = try! NSRegularExpression(pattern:
        #"外国人|海外の反応|の反応|リアクション|reaction|実況|mad|切り抜き|切抜き|考察|まとめ|比較|解説|レビュー|感想|同時視聴|振り返り|一挙|ダイジェスト|予告|特報|再放送|リミックス|総集編|予習|見どころ|歌ってみた|踊ってみた|弾いてみた|音声のみ|コメント専用|chapter\.|trailer|(?:^|[\s【(])(?:pv|op|ed|cm)(?:$|[\s】)])"#)

    static func normalized(_ text: String) -> String {
        NCOCandidate.fold(text).components(separatedBy: .punctuationCharacters.union(.symbols)).joined()
    }

    private static func number(_ token: String) -> Int? {
        if let value = Int(token) { return value }
        guard !token.isEmpty, token.count <= 8 else { return nil }
        var total = 0, current = 0
        for c in token {
            if let unit = ["千":1000, "百":100, "十":10][String(c)] {
                total += max(1, current) * unit
                current = 0
            } else if let value = c.wholeNumberValue { current = current * 10 + value }
            else { return nil }
        }
        return total + current
    }

    private static func capture(_ regex: NSRegularExpression, _ text: String) -> (Range<String.Index>, Int)? {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        for i in 1..<match.numberOfRanges {
            if let sub = Range(match.range(at: i), in: text), let n = number(String(text[sub])) { return (range, n) }
        }
        return nil
    }

    static func series(_ title: String) -> (name: String, season: Int) {
        let name = title.precomposedStringWithCompatibilityMapping.replacingOccurrences(
            of: #"【[Tt][Vv]放送版】\s*$"#, with: "", options:.regularExpression)
        let text = normalized(name)
        guard let (range, season) = capture(Self.season, text), range.lowerBound > text.startIndex else { return (text, 1) }
        return (String(text[..<range.lowerBound]), season)
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1 }
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty, max(x.count, y.count) <= 256 else { return 0 }
        var row = Array(0...y.count)
        for (i, c) in x.enumerated() {
            var next = [i + 1]
            for (j, d) in y.enumerated() {
                next.append(min(next[j] + 1, row[j + 1] + 1, row[j] + (c == d ? 0 : 1)))
            }
            row = next
        }
        return 1 - Double(row[y.count]) / Double(max(x.count, y.count))
    }

    var variants: [String] {
        let base = Self.series(title).name
        return Self.aliases.first { $0.contains { Self.normalized($0) == base } } ?? [title]
    }

    var searches: [String] {
        let padded = String(format: "%02d", episode)
        let joined = "\(episode)話 OR #\(episode) OR #\(padded) OR episode\(episode) OR ep\(episode)"
        var terms = ["\(title) \(joined)", title]
        terms += variants.filter { $0 != title }
        return terms
    }

    // An unmatched season or a secondary work must never be rescued by a high view count.
    func score(_ candidate: NCOCandidate, checkPublisher: Bool = true) -> Int? {
        if checkPublisher && candidate.source == .video {
            guard candidate.channel, candidate.channelID != nil, candidate.genre == "アニメ",
                  candidate.id.hasPrefix("so"), candidate.seconds > 0 else { return nil }
            if let duration, duration > 0, abs(duration - candidate.seconds) > 15 { return nil }
        }
        var text = candidate.title.precomposedStringWithCompatibilityMapping.lowercased()
        for suffix in ["上映会.xml", ".xml"] where text.hasSuffix(suffix) { text.removeLast(suffix.count) }
        guard let (range, n) = Self.capture(Self.marker, text), n == episode else { return nil }
        let head = String(text[..<range.lowerBound])
        var tail = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard tail.range(of: #"^(?:[〜～~\-–—・,、&+]|から)\s*(?:第|#)?[0-9一二三四五六七八九十]"#, options: .regularExpression) == nil else { return nil }
        // Some live screenings include the absolute episode in parentheses.
        tail = tail.replacingOccurrences(of: #"^\(第?[0-9]+話\)"#, with: "", options: .regularExpression)
        let target = Self.series(title), found = Self.series(head)
        guard target.season == found.season, !found.name.isEmpty else { return nil }
        let terms = variants.map { Self.series($0).name }
        let exact = terms.contains(found.name)
        let extra = (exact ? "" : head) + " " + tail
        let check = extra.lowercased()
        guard Self.blocked.firstMatch(in: check, range: NSRange(check.startIndex..., in: check)) == nil else { return nil }
        let similarity = terms.map { Self.similarity($0, found.name) }.max() ?? 0
        guard similarity >= 0.85 else { return nil }
        let sub = Self.normalized(subtitle ?? "")
        let other = Self.normalized(tail)
        let comparable = !sub.isEmpty && !other.isEmpty && sub != target.name &&
            sub.range(of: #"^(?:episode|ep|第)?[0-9]+話?$"#, options: .regularExpression) == nil &&
            (sub.range(of: #"[ぁ-んァ-ン一-龠]"#, options: .regularExpression) != nil) ==
            (other.range(of: #"[ぁ-んァ-ン一-龠]"#, options: .regularExpression) != nil)
        if comparable {
            guard Self.similarity(sub, other) >= 0.85 ||
                (min(sub.count, other.count) >= 6 && (sub.hasPrefix(other) || other.hasPrefix(sub))) else { return nil }
        }
        guard exact || (comparable && duration != nil) else { return nil }
        var score = (exact ? 100 : 85) + (comparable ? 20 : 0)
        if candidate.source == .video {
            if candidate.channelID != 2632720 { score += 10 } // prefer the original channel over d Anime
            if let duration { score += 15 - min(15, abs(duration - candidate.seconds)) }
        }
        return score
    }

    func choose(_ results: [NCOCandidate]) -> NCOCandidate? {
        let ranked = results.compactMap { item in score(item).map { (item, $0) } }.sorted { $0.1 > $1.1 }
        guard let best = ranked.first, ranked.count <= 3 else { return nil }
        if ranked.count > 1 && ranked[1].1 == best.1 { return nil }
        return best.0
    }
}

extension NCOQuery {
    // A second edition can never win primary selection. Treat the re-edited
    // version as an explicit opt-in even for the original publisher.
    static func edition(_ title: String) -> String {
        title.precomposedStringWithCompatibilityMapping.replacingOccurrences(
            of: #"再放送\s*(?:\(リミックス版\))?"#, with: "", options: .regularExpression)
    }

    func companion(_ candidate: NCOCandidate, of primary: NCOCandidate, editions: Bool) -> Bool {
        guard primary.source == .video, candidate.source == .video, primary.id != candidate.id,
              score(primary) != nil, candidate.channelID == primary.channelID || candidate.channelID == 2632720,
              abs(primary.seconds - candidate.seconds) <= 5 else { return false }
        var other = candidate
        if editions { other.title = Self.edition(other.title) }
        guard score(other) != nil else { return false }
        func parts(_ title: String) -> (String, Int, String)? {
            let text = title.precomposedStringWithCompatibilityMapping.lowercased()
            guard let (range, _) = Self.capture(Self.marker, text) else { return nil }
            let found = Self.series(String(text[..<range.lowerBound]))
            return (found.name, found.season, Self.normalized(String(text[range.upperBound...])))
        }
        guard let a = parts(primary.title), let b = parts(other.title), a == b else { return false }
        return true
    }
}
