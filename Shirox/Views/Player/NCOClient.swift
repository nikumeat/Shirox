// Swift port of NCOverlay / @midra/nco-utils (MIT, Midra 2023, 2025). See NCO/.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

struct NCOComment: Codable, Equatable {
    let id: String
    var time: Double
    let body: String
    let user: String
    let commands: [String]

    static func normalized(_ comments: [Self]) -> [Self] {
        var seen = Set<String>()
        return comments.filter {
            !$0.body.isEmpty && $0.body.utf8.count <= 2048 && $0.time >= 0 &&
            !$0.commands.contains("invisible") && seen.insert($0.id).inserted
        }.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
    }
}

extension Array where Element == NCOComment {
    // Sample the ordered posts rather than truncate the second half of a full archive.
    func sampling(_ limit: Int) -> Self {
        guard limit > 0 else { return [] }
        guard count > limit else { return self }
        if limit == 1 { return [self[0]] }
        return (0..<limit).map { self[$0 * (count - 1) / (limit - 1)] }
    }
}

enum NCOSource: String, Codable, CaseIterable {
    case video = "ニコニコ動画"
    case nicolog = "nicolog"
    case broadcast = "ニコ生（保存XML）"
    case live = "ニコニコ実況（日時指定）"
}

struct NCOCandidate: Identifiable, Codable, Equatable {
    let id: String
    var title: String
    var channel = false
    var seconds = 0
    var count = 0
    var source: NCOSource = .video
    var start: Int?
    var when: Int?
    var channelID: Int?
    var genre: String?
    var programID: String?
    var resultID: String { programID ?? id }

    static func fold(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping.lowercased()
            .components(separatedBy: .whitespacesAndNewlines).joined()
    }

    func matches(title name: String, episode: Int) -> Bool {
        NCOQuery(title: name, episode: episode).score(self, checkPublisher: false) != nil
    }
}

enum NCOError: LocalizedError {
    case invalid, noMatch, empty, superseded
    case service(String)
    case ambiguous([NCOCandidate])
    var errorDescription: String? {
        switch self {
        case .invalid: return "取得先の応答または入力を確認してください"
        case .noMatch, .ambiguous: return "一致する話がありません。作品名か動画IDで検索してください"
        case .empty: return "取得できるコメントがありません"
        case .superseded: return "別の操作により中止しました"
        case .service(let status): return "取得先のエラー \(status)"
        }
    }
}

struct NCOFetchOptions {
    var limit: Int = 10000
    var easy = true
    var mix = false
    var requested: Int { limit > 0 ? limit : Int.max }
    var ceiling: Int { min(requested, 200000) }
    static var preferences: Self {
        let prefs = UserDefaults.standard
        return Self(limit: prefs.object(forKey: "nco.amount") as? Int ?? 10000,
                    easy: prefs.object(forKey: "nco.easy") as? Bool ?? true,
                    mix: prefs.bool(forKey: "nco.mix"))
    }
}

struct NCOFetch {
    var candidate: NCOCandidate
    var rows: [NCOComment]
    var notice: String?
    var received: Int?
}

private actor NCOPacer {
    static let shared = NCOPacer()
    private var next = Date.distantPast
    func wait() async throws {
        let slot = max(next, Date())
        next = slot.addingTimeInterval(1)
        try await Task.sleep(nanoseconds: UInt64(max(0, slot.timeIntervalSinceNow) * 1e9))
    }
}

enum NCOClient {
    typealias Object = [String: Any]
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 16
        config.timeoutIntervalForResource = 40
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: config)
    }()

    static func data(_ address: String, query: [String: String] = [:], post: Object? = nil,
                             threads: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard var parts = URLComponents(string: address), parts.scheme == "https" else { throw NCOError.invalid }
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url else { throw NCOError.invalid }
        var request = URLRequest(url: url)
        request.setValue("ja-JP,ja;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("Shirox-NCOverlay/1.0", forHTTPHeaderField: "X-User-Agent")
        if let post {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: post)
            request.setValue(threads ? "text/plain;charset=UTF-8" : "application/json", forHTTPHeaderField: "Content-Type")
        }
        if threads {
            request.setValue("6", forHTTPHeaderField: "X-Frontend-Id")
            request.setValue("0", forHTTPHeaderField: "X-Frontend-Version")
            request.setValue("others", forHTTPHeaderField: "X-Client-Os-Type")
        }
        let (body, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw NCOError.invalid }
        guard http.statusCode == 200 else {
            let meta = (try? JSONSerialization.jsonObject(with: body) as? Object)?["meta"] as? Object
            let code = meta?["errorCode"] as? String ?? ""
            throw NCOError.service("HTTP \(http.statusCode) \(code)")
        }
        guard body.count <= 24 * 1024 * 1024 else { throw NCOError.service("24 MB 超") }
        return body
    }

    static func json(_ body: Data) throws -> Object {
        guard let root = try JSONSerialization.jsonObject(with: body) as? Object else { throw NCOError.invalid }
        if let meta = root["meta"] as? Object, let code = meta["status"] as? Int, code != 200 {
            throw NCOError.service(meta["errorCode"] as? String ?? String(code))
        }
        return root
    }

    static func search(_ text: String, source: NCOSource, official: Bool = false) async throws -> [NCOCandidate] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        if source == .nicolog { return try await files(term) }
        guard source == .video else { return [] }
        let id = URL(string: term)?.lastPathComponent ?? term
        if isVideoID(id) { return [NCOCandidate(id: id, title: id)] }
        try await NCOPacer.shared.wait()
        var query = [
            "q": term, "targets": "title", "fields": "contentId,title,channelId,lengthSeconds,commentCounter,genre",
            "filters[commentCounter][gt]": "0", "_sort": "-commentCounter", "_limit": "100", "_context": "Shirox"
        ]
        if official {
            query["filters[genre.keyword][0]"] = "アニメ"
            query["_sort"] = "-startTime"
        }
        let body = try await data("https://snapshot.search.nicovideo.jp/api/v2/snapshot/video/contents/search", query: query)
        guard let rows = try json(body)["data"] as? [Object] else { throw NCOError.invalid }
        return rows.compactMap { row in
            guard let title = row["title"] as? String, let id = row["contentId"] as? String else { return nil }
            return NCOCandidate(id: id, title: title, channel: row["channelId"] is Int,
                                seconds: row["lengthSeconds"] as? Int ?? 0, count: row["commentCounter"] as? Int ?? 0,
                                channelID: row["channelId"] as? Int, genre: row["genre"] as? String)
        }
    }

    static func automatic(_ name: String, episode: Int, source: NCOSource,
                          subtitle: String? = nil, duration: Int? = nil) async throws -> NCOCandidate {
        let target = NCOQuery(title: name, episode: episode, subtitle: subtitle, duration: duration)
        guard source == .video || source == .nicolog else { throw NCOError.noMatch }
        var found: [NCOCandidate] = []
        var seen = Set<String>()
        for term in source == .video ? target.searches : [name] {
            let results = try await search(term, source: source, official: true)
            found += results.filter { seen.insert($0.id).inserted }
            if let best = target.choose(found), best.channelID != 2632720 { return best }
        }
        if let best = target.choose(found) { return best }
        throw NCOError.ambiguous(found.filter { $0.channel || $0.source != .video })
    }

    private static func isVideoID(_ id: String) -> Bool {
        id.range(of: #"^[a-z]{2}[0-9]+$"#, options: .regularExpression) != nil
    }

    static func fetch(_ candidate: NCOCandidate, options: NCOFetchOptions) async throws -> NCOFetch {
        let rows: [NCOComment]
        switch candidate.source {
        case .video: return try await video(candidate, options: options)
        case .broadcast: throw NCOError.invalid
        case .live:
            guard let start = candidate.start, (1...21600).contains(candidate.seconds),
                  candidate.id.range(of: #"^jk[0-9]+$"#, options: .regularExpression) != nil else { throw NCOError.invalid }
            let body = try await data("https://jikkyo.tsukumijima.net/api/kakolog/" + candidate.id, query: [
                "starttime": String(start), "endtime": String(start + candidate.seconds), "format": "json"
            ])
            rows = try liveRows(body, start: start)
        case .nicolog:
            let file = try await nicolog("get", path: candidate.id)
            guard let address = file["raw_url"] as? String, let host = URL(string: address)?.host,
                  host == "nicolog.oyasumi.today" else { throw NCOError.invalid }
            rows = try await NCOXML.parse(data(address))
        }
        let normalized = NCOComment.normalized(rows)
        guard !normalized.isEmpty else { throw NCOError.empty }
        return NCOFetch(candidate: candidate, rows: normalized.sampling(options.ceiling),
                        notice: normalized.count > options.ceiling ? "取得上限に到達" : nil, received: normalized.count)
    }

    static func watch(_ body: Data, easy: Bool = false) throws -> Object {
        guard let response = (try json(body)["data"] as? Object)?["response"] as? Object else { throw NCOError.invalid }
        let payload = (response["$watchV4"] as? Object)?["data"] as? Object ?? response
        guard let comment = payload["comment"] as? Object, var nv = comment["nvComment"] as? Object,
              var params = nv["params"] as? Object, let targets = params["targets"] as? [Object] else {
            throw NCOError.invalid
        }
        let ignore = (comment["threads"] as? [Object] ?? []).filter {
            let label = $0["label"] as? String ?? ""
            return (!easy && label.contains("easy")) || label.contains("extra") || label == "ai"
        }
        params["language"] = "ja-jp"
        params["targets"] = targets.filter { target in
            guard let fork = target["fork"] as? String, fork == "main" || fork == "owner" || (easy && fork == "easy") else { return false }
            return !ignore.contains { $0["forkLabel"] as? String == fork && string($0["id"]) == string(target["id"]) }
        }
        nv["params"] = params
        return nv
    }

    static func video(_ candidate: NCOCandidate, options: NCOFetchOptions) async throws -> NCOFetch {
        guard isVideoID(candidate.id) else { throw NCOError.invalid }
        let body = try await data("https://www.nicovideo.jp/watch/" + candidate.id,
                                  query: ["responseType": "json", "nvpcClientVersion": "1"])
        let nv = try watch(body, easy: options.easy)
        guard let server = nv["server"] as? String, let host = URL(string: server)?.host,
              host.hasSuffix(".nicovideo.jp"), let key = nv["threadKey"] as? String,
              let params = nv["params"] as? Object else { throw NCOError.invalid }
        var info = candidate
        if let response = (try json(body)["data"] as? Object)?["response"] as? Object {
            let payload = (response["$watchV4"] as? Object)?["data"] as? Object ?? response
            if let video = payload["video"] as? Object {
                guard string(video["id"]) == candidate.id else { throw NCOError.invalid }
                info.title = video["title"] as? String ?? info.title
                info.seconds = video["duration"] as? Int ?? info.seconds
            }
            if let owner = ((payload["metadata"] as? Object)?["jsonLd"] as? Object)?["owner"] as? Object {
                info.channel = owner["type"] as? String == "channel"
                info.channelID = info.channel ? Int(string(owner["id"]).dropFirst(2)) : nil
            }
            info.genre = (payload["genre"] as? Object)?["label"] as? String ?? info.genre
        }
        var result = NCOFetch(candidate: info, rows: [])
        var seen = Set<String>()
        var cursor = candidate.when
        var requestParams = params
        let formatter = ISO8601DateFormatter()
        while true {
            try Task.checkCancellation()
            var extra: [String: Int] = [:]
            if let cursor {
                extra = ["when": cursor, "res_from": -1000]
                try await Task.sleep(nanoseconds: 1_100_000_000)
            }
            let page: Data
            do {
                page = try await data("https://\(host)/v1/threads",
                    post: ["threadKey": key, "params": requestParams, "additionals": extra], threads: true)
                _ = try json(page)
            } catch {
                try Task.checkCancellation()
                if result.rows.isEmpty { throw error }
                result.notice = "過去分を停止 ・ \(error.localizedDescription)"
                break
            }
            guard let threads = (try json(page)["data"] as? Object)?["threads"] as? [Object] else { throw NCOError.invalid }
            let added = NCOComment.normalized(parseRows(threads)).filter { seen.insert($0.id).inserted }
            if added.isEmpty { break }
            result.received = (result.received ?? 0) + added.count
            // Distribute a small requested sample over the entire video, never just its first minutes.
            let remaining = options.ceiling - result.rows.count
            if remaining < added.count {
                result.rows += added.sampling(remaining)
            } else {
                result.rows += added
            }
            if result.rows.count >= options.ceiling {
                if options.ceiling < options.requested { result.notice = "メモリ保護のため取得を停止" }
                break
            }
            // nco-utils paginates only the largest main thread. A missing permission, repeated
            // cursor or duplicate-only response ends pagination. No fallback to another video.
            let main = threads.filter { string($0["fork"]) == "main" }.max {
                ($0["commentCount"] as? Int ?? 0) < ($1["commentCount"] as? Int ?? 0)
            }
            guard let main, let comments = main["comments"] as? [Object],
                  let oldest = comments.min(by: { ($0["no"] as? Int ?? 0) < ($1["no"] as? Int ?? 0) }),
                  (oldest["no"] as? Int ?? 0) >= 5,
                  let date = formatter.date(from: string(oldest["postedAt"])) else { break }
            let next = Int(date.timeIntervalSince1970)
            guard next < (cursor ?? Int.max) else { break }
            cursor = next
            requestParams["targets"] = [["id":string(main["id"]), "fork":"main"]]
        }
        guard !result.rows.isEmpty else { throw NCOError.empty }
        result.rows.sort { $0.time < $1.time }
        return result
    }

    static func videoRows(_ body: Data) throws -> [NCOComment] {
        guard let threads = (try json(body)["data"] as? Object)?["threads"] as? [Object] else { throw NCOError.invalid }
        return parseRows(threads)
    }

    private static func parseRows(_ threads: [Object]) -> [NCOComment] {
        threads.flatMap { thread -> [NCOComment] in
            let prefix = "nv:" + string(thread["fork"]) + ":"
            return (thread["comments"] as? [Object] ?? []).compactMap { row in
                guard let ms = row["vposMs"] as? Double, let text = row["body"] as? String else { return nil }
                let id = string(row["id"])
                let key = id.isEmpty ? string(thread["id"]) + ":" + string(row["no"]) : id
                return NCOComment(id: prefix + key, time: ms / 1000,
                                  body: text, user: string(row["userId"]), commands: row["commands"] as? [String] ?? [])
            }
        }
    }

    private static func string(_ value: Any?) -> String {
        value as? String ?? (value as? NSNumber)?.stringValue ?? ""
    }

    static func liveRows(_ body: Data, start: Int) throws -> [NCOComment] {
        guard let packet = try json(body)["packet"] as? [Object] else { throw NCOError.invalid }
        return packet.compactMap { row in
            guard let chat = row["chat"] as? Object, let date = Double(string(chat["date"])) else { return nil }
            let t = date - Double(start) + (Double(string(chat["date_usec"])) ?? 0) / 1e6
            return legacy(chat.mapValues { string($0) }, body: string(chat["content"]), time: t)
        }
    }

    static func legacy(_ attrs: [String: String], body: String, time: Double) -> NCOComment? {
        guard let thread = attrs["thread"], let no = attrs["no"], attrs["deleted"] != "1",
              body.range(of: #"^/[a-z_]+(?:\s|$)"#, options: .regularExpression) == nil else { return nil }
        return NCOComment(id: thread + ":" + no, time: time, body: body, user: attrs["user_id"] ?? "",
                          commands: (attrs["mail"] ?? "").split(separator: " ").map(String.init))
    }

    private static func nicolog(_ action: String, path: String) async throws -> Object {
        let body = try await data("https://nicolog.oyasumi.today/api/fs/" + action, post: ["path": path])
        guard let result = try json(body)["data"] as? Object else { throw NCOError.invalid }
        return result
    }

    private static func files(_ name: String) async throws -> [NCOCandidate] {
        let root = "/nico-live-anime"
        let list = try await nicolog("list", path: root)["content"] as? [Object] ?? []
        let term = NCOCandidate.fold(name)
        let dirs = list.compactMap { $0["name"] as? String }.filter { NCOCandidate.fold($0).contains(term) }
        let exact = dirs.filter { NCOCandidate.fold($0) == term }
        var results: [NCOCandidate] = []
        for dir in (exact.isEmpty ? dirs : exact).prefix(4) {
            let path = root + "/" + dir
            let entries = try await nicolog("list", path: path)["content"] as? [Object] ?? []
            for entry in entries {
                guard let file = entry["name"] as? String, file.hasSuffix(".xml"), !file.hasSuffix("_raw.xml"), !file.hasSuffix("一挙放送.xml"), !file.hasSuffix("振り返り上映会.xml") else { continue }
                results.append(NCOCandidate(id: path + "/" + file, title: file, source: .nicolog))
            }
        }
        return results
    }
}

final class NCOXML: NSObject, XMLParserDelegate {
    private var rows: [NCOComment] = []
    private var attributes: [String: String]?
    private var text = ""

    static func parse(_ body: Data) throws -> [NCOComment] {
        let parser = XMLParser(data: body)
        let delegate = NCOXML()
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() else { throw NCOError.invalid }
        return delegate.rows
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String: String]) {
        if name == "chat" { attributes = attrs; text = "" }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if attributes != nil { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard name == "chat", let attrs = attributes else { return }
        attributes = nil
        if let pos = attrs["vpos"].flatMap(Double.init),
           let row = NCOClient.legacy(attrs, body: text, time: pos / 100) { rows.append(row) }
    }
}
