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
    var postedAt: String? = nil
    var premium: Bool? = nil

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
    var trackID: String {
        source.rawValue + "|" + id + (start.map { "|\($0)" } ?? "")
    }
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
    var limit: Int = 30000
    var easy = true
    var mix = false
    var editions = false
    var boost = false
    var multiplier = 0
    var requested: Int { multiplier == 0 && limit > 0 ? limit : Int.max }
    var ceiling: Int { min(requested, 200000) }
    static var preferences: Self {
        let prefs = UserDefaults.standard
        let mode = prefs.integer(forKey:"nco.plan")
        let preset = prefs.object(forKey:"nco.multiplier") as? Int ?? 5
        let factor = preset == 0 ? prefs.integer(forKey:"nco.custom") : preset
        return Self(limit: mode == 2 ? 0 : (prefs.object(forKey: "nco.amount") as? Int ?? 30000),
                    easy: prefs.object(forKey: "nco.easy") as? Bool ?? true,
                    mix: prefs.object(forKey: "nco.mix") as? Bool ?? true,
                    editions: prefs.bool(forKey: "nco.editions"),
                    boost: prefs.bool(forKey: "nco.boost"),
                    multiplier: mode == 1 ? min(10000,max(1,factor)) : 0)
    }
}

struct NCOFetch {
    var candidate: NCOCandidate
    var rows: [NCOComment]
    var notice: String?
    var received: Int?
}

actor NCOPacer {
    static let shared = NCOPacer()
    private var next = Date.distantPast
    private var blocked: [String: Date] = [:]
    func check(_ host: String) throws {
        if let until = blocked[host], until > Date() {
            throw NCOError.service("HTTP 429 アクセス制限中。時間をおいてください")
        }
    }

    func throttle(_ host: String, retry: String?) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        let seconds = retry.flatMap(Double.init) ?? retry.flatMap { formatter.date(from: $0)?.timeIntervalSinceNow } ?? 60
        blocked[host] = Date().addingTimeInterval(max(60, seconds))
    }

    private(set) var historyDenied = false
    func denyHistory() { historyDenied = true }

    func wait() async throws {
        let slot = max(next, Date())
        next = slot.addingTimeInterval(1)
        try await Task.sleep(nanoseconds: UInt64(max(0, slot.timeIntervalSinceNow) * 1e9))
    }
}

// Redirecting a thread-key POST must never forward its body to another host.
private final class NCORequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if task.originalRequest?.httpMethod == "POST" || request.url?.scheme != "https" {
            completionHandler(nil)
        } else { completionHandler(request) }
    }
}

enum NCOClient {
    typealias Object = [String: Any]
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 16
        config.timeoutIntervalForResource = 40
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration:config,delegate:NCORequestDelegate(),delegateQueue:nil)
    }()

    static func data(_ address: String, query: [String: String] = [:], post: Object? = nil,
                             threads: Bool = false) async throws -> Data {
        try Task.checkCancellation()
        guard var parts = URLComponents(string: address), parts.scheme == "https" else { throw NCOError.invalid }
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = parts.url, let host = parts.host else { throw NCOError.invalid }
        try await NCOPacer.shared.check(host)
        var request = URLRequest(url: url)
        request.setValue("ja-JP,ja;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("Shirox-NCOverlay/1.0", forHTTPHeaderField: "X-User-Agent")
        if let post {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: post)
            request.setValue(threads ? "text/plain;charset=UTF-8" : "application/json", forHTTPHeaderField: "Content-Type")
        }
        if parts.host == "public-api.ch.nicovideo.jp" {
            request.setValue("6", forHTTPHeaderField: "X-Frontend-Id")
        }
        if threads {
            request.setValue("6", forHTTPHeaderField: "X-Frontend-Id")
            request.setValue("0", forHTTPHeaderField: "X-Frontend-Version")
            request.setValue("others", forHTTPHeaderField: "X-Client-Os-Type")
        }
        let body: Data, response: URLResponse
        do {
            (body, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw NCOError.service("通信失敗（\((error as NSError).code)）")
        }
        guard let http = response as? HTTPURLResponse else { throw NCOError.invalid }
        if http.statusCode == 429 {
            await NCOPacer.shared.throttle(host, retry: http.value(forHTTPHeaderField: "Retry-After"))
        }
        guard http.statusCode == 200 else {
            let meta = (try? JSONSerialization.jsonObject(with: body) as? Object)?["meta"] as? Object
            let code = errorCode(meta)
            throw NCOError.service("HTTP \(http.statusCode) \(code)")
        }
        guard body.count <= 24 * 1024 * 1024 else { throw NCOError.service("24 MB 超") }
        return body
    }

    // Only expose known error codes. Never store raw API messages or request data.
    private static func errorCode(_ meta: Object?) -> String {
        guard let code = meta?["errorCode"] as? String,
              ["INVALID_TOKEN", "EXPIRED_TOKEN", "FORBIDDEN", "NOT_FOUND", "TOO_MANY_REQUESTS",
               "INVALID_PARAMETER", "UNAUTHORIZED", "MAINTENANCE"].contains(code) else { return "" }
        return code
    }

    static func json(_ body: Data) throws -> Object {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? Object else { throw NCOError.invalid }
        if let meta = root["meta"] as? Object, let code = meta["status"] as? Int, code != 200 {
            throw NCOError.service("API \(code) \(errorCode(meta))")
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

    // Same link service used by @midra/nco-utils. An ID alone is insufficient:
    // verify the watch metadata, channel, episode, subtitle and runtime before merging.
    static func linkedVideos(_ primary: NCOCandidate) async throws -> [NCOCandidate] {
        guard primary.channelID != 2632720 else { return [] }
        try await NCOPacer.shared.wait()
        let body = try await data("https://public-api.ch.nicovideo.jp/v1/user/channelVideoDAnimeLinks",
                                  query: ["videoId": primary.id])
        guard let items = (try json(body)["data"] as? Object)?["items"] as? [Object] else { throw NCOError.invalid }
        return items.compactMap { item in
            guard (item["channel"] as? Object)?["id"] as? Int == 2632720,
                  let id = item["linkedVideoId"] as? String, isVideoID(id), id.hasPrefix("so"),
                  id != primary.id else { return nil }
            return NCOCandidate(id: id, title: id, channelID: 2632720)
        }
    }

    static func screenings(_ target: NCOQuery) async throws -> [NCOCandidate] {
        try await files(target.title, target: target).filter { target.score($0) != nil }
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

    static func watchData(_ id: String, signedIn: Bool) async throws -> Data {
        #if os(iOS)
        if signedIn { return try await NCOAccount.shared.watch(id) }
        #endif
        return try await data("https://www.nicovideo.jp/watch/" + id,
                              query:["responseType":"json","nvpcClientVersion":"1"])
    }

    static func video(_ candidate: NCOCandidate, options: NCOFetchOptions) async throws -> NCOFetch {
        guard isVideoID(candidate.id) else { throw NCOError.invalid }
        #if os(iOS)
        let signedIn = await NCOAccount.shared.verify()
        let sessionID = await NCOAccount.shared.generation
        #else
        let signedIn = false
        #endif
        let body = try await watchData(candidate.id, signedIn:signedIn)
        let nv = try watch(body, easy: options.easy)
        guard let server = nv["server"] as? String, let host = URL(string: server)?.host,
              (host == "nvcomment.nicovideo.jp" || host.hasSuffix(".nvcomment.nicovideo.jp")), let key = nv["threadKey"] as? String,
              let params = nv["params"] as? Object else { throw NCOError.invalid }
        var info = candidate
        if let response = (try json(body)["data"] as? Object)?["response"] as? Object {
            let payload = (response["$watchV4"] as? Object)?["data"] as? Object ?? response
            if let video = payload["video"] as? Object {
                guard string(video["id"]) == candidate.id else { throw NCOError.invalid }
                info.title = video["title"] as? String ?? info.title
                info.count = (video["count"] as? Object)?["comment"] as? Int ?? info.count
                info.seconds = video["duration"] as? Int ?? info.seconds
            }
            info.channel = false
            info.channelID = nil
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
                if !signedIn, await NCOPacer.shared.historyDenied {
                    result.notice = "日時指定は未ログインで拒否済み（INVALID_TOKEN）。今回は通常取得のみ"
                    break
                }
                extra = ["when": cursor, "res_from": -1000]
                try await Task.sleep(nanoseconds: 1_100_000_000)
            }
            let page: Data
            do {
                #if os(iOS)
                if signedIn, await NCOAccount.shared.generation != sessionID { throw CancellationError() }
                #endif
                page = try await data("https://\(host)/v1/threads",
                    post: ["threadKey": key, "params": requestParams, "additionals": extra], threads: true)
                _ = try json(page)
            } catch {
                try Task.checkCancellation()
                if !signedIn, cursor != nil, case NCOError.service(let status) = error, status.contains("INVALID_TOKEN") {
                    await NCOPacer.shared.denyHistory()
                }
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
                else if added.count > remaining { result.notice = "取得上限に到達" }
                break
            }
            guard candidate.when != nil else { break } // Background history runs via the resumable per-thread loader.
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
                                  body: text, user: string(row["userId"]), commands: row["commands"] as? [String] ?? [],
                                  postedAt: row["postedAt"] as? String, premium: row["isPremium"] as? Bool)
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
        try await NCOPacer.shared.wait()
        let body = try await data("https://nicolog.oyasumi.today/api/fs/" + action, post: ["path": path])
        guard let result = try json(body)["data"] as? Object else { throw NCOError.invalid }
        return result
    }

    private static func files(_ name: String, target: NCOQuery? = nil) async throws -> [NCOCandidate] {
        let root = "/nico-live-anime"
        let list = try await nicolog("list", path: root)["content"] as? [Object] ?? []
        let term = NCOCandidate.fold(name)
        let dirs = list.compactMap { $0["name"] as? String }.filter { dir in
            guard let target else { return NCOCandidate.fold(dir).contains(term) }
            let series = NCOQuery.series(dir)
            return series.season == NCOQuery.series(target.title).season &&
                target.variants.contains { NCOQuery.series($0).name == series.name }
        }
        let exact = dirs.filter { NCOCandidate.fold($0) == term }
        var results: [NCOCandidate] = []
        for dir in (target != nil || exact.isEmpty ? dirs : exact).prefix(4) {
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
