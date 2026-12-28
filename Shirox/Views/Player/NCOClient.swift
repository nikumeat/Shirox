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
    let time: Double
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

enum NCOSource: String, Codable, CaseIterable {
    case video = "ニコニコ動画"
    case nicolog = "nicolog"
    case live = "ニコニコ実況（日時指定）"
}

struct NCOCandidate: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    var channel = false
    var seconds = 0
    var count = 0
    var source: NCOSource = .video
    var start: Int?
    var when: Int?

    static func fold(_ s: String) -> String {
        s.precomposedStringWithCompatibilityMapping.lowercased()
            .components(separatedBy: .whitespacesAndNewlines).joined()
    }

    func matches(title name: String, episode: Int) -> Bool {
        let name = Self.fold(name)
        let text = Self.fold(title)
        guard !name.isEmpty, text.hasPrefix(name) else { return false }
        let suffix = String(text.dropFirst(name.count))
        // Require an episode marker, including zero-padded forms. Don't match 1 against 10 or 11.
        let pattern = #"^[「『【(・:〜~\-]*(?:第0*([0-9]+)(?:話|幕|回|夜)|0*([0-9]+)話|(?:#|ep\.?|episode|page|story|其ノ)0*([0-9]+)(?![0-9.]))"#
        guard let range = suffix.range(of: pattern, options: .regularExpression) else { return false }
        return Int(suffix[range].filter(\.isNumber)) == episode
    }
}

enum NCOError: LocalizedError {
    case invalid, noMatch, empty, superseded
    case service(String)
    var errorDescription: String? {
        switch self {
        case .invalid: return "取得先の応答または入力を確認してください"
        case .noMatch: return "一致する話がありません。作品名か動画IDで検索してください"
        case .empty: return "取得できるコメントがありません"
        case .superseded: return "別の操作により中止しました"
        case .service(let status): return "取得先のエラー \(status)"
        }
    }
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

    private static func data(_ address: String, query: [String: String] = [:], post: Object? = nil,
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
        guard http.statusCode == 200 else { throw NCOError.service("HTTP \(http.statusCode)") }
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

    static func search(_ text: String, source: NCOSource) async throws -> [NCOCandidate] {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        if source == .nicolog { return try await files(term) }
        guard source == .video else { return [] }
        let id = URL(string: term)?.lastPathComponent ?? term
        if isVideoID(id) { return [NCOCandidate(id: id, title: id)] }
        try await NCOPacer.shared.wait()
        let body = try await data("https://snapshot.search.nicovideo.jp/api/v2/snapshot/video/contents/search", query: [
            "q": term, "targets": "title", "fields": "contentId,title,channelId,lengthSeconds,commentCounter",
            "filters[commentCounter][gt]": "0", "_sort": "-commentCounter", "_limit": "100", "_context": "Shirox"
        ])
        guard let rows = try json(body)["data"] as? [Object] else { throw NCOError.invalid }
        return rows.compactMap { row in
            guard let title = row["title"] as? String, let id = row["contentId"] as? String else { return nil }
            return NCOCandidate(id: id, title: title, channel: row["channelId"] is Int,
                                seconds: row["lengthSeconds"] as? Int ?? 0, count: row["commentCounter"] as? Int ?? 0)
        }
    }

    static func automatic(_ name: String, episode: Int, source: NCOSource) async throws -> NCOCandidate {
        guard source != .live else { throw NCOError.noMatch }
        let queries = source == .video ? ["\(name) \(episode)話", name] : [name]
        for q in queries {
            let results = try await search(q, source: source)
            let matches = results.filter { $0.matches(title: name, episode: episode) }
            if let match = matches.first(where: { $0.channel }) ?? matches.first { return match }
        }
        throw NCOError.noMatch
    }

    private static func isVideoID(_ id: String) -> Bool {
        id.range(of: #"^[a-z]{2}[0-9]+$"#, options: .regularExpression) != nil
    }

    static func fetch(_ candidate: NCOCandidate) async throws -> [NCOComment] {
        let rows: [NCOComment]
        switch candidate.source {
        case .video: rows = try await video(candidate)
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
        return normalized
    }

    static func watch(_ body: Data) throws -> Object {
        guard let response = (try json(body)["data"] as? Object)?["response"] as? Object else { throw NCOError.invalid }
        let payload = (response["$watchV4"] as? Object)?["data"] as? Object ?? response
        guard let comment = payload["comment"] as? Object, var nv = comment["nvComment"] as? Object,
              var params = nv["params"] as? Object, let targets = params["targets"] as? [Object] else {
            throw NCOError.invalid
        }
        let ignore = (comment["threads"] as? [Object] ?? []).filter {
            let label = $0["label"] as? String ?? ""
            return label.contains("easy") || label.contains("extra") || label == "ai"
        }
        params["language"] = "ja-jp"
        params["targets"] = targets.filter { target in
            guard let fork = target["fork"] as? String, fork == "main" || fork == "owner" else { return false }
            return !ignore.contains { $0["forkLabel"] as? String == fork && string($0["id"]) == string(target["id"]) }
        }
        nv["params"] = params
        return nv
    }

    private static func video(_ candidate: NCOCandidate) async throws -> [NCOComment] {
        guard isVideoID(candidate.id) else { throw NCOError.invalid }
        let nv = try await watch(data("https://www.nicovideo.jp/watch/" + candidate.id,
                                      query: ["responseType": "json", "nvpcClientVersion": "1"]))
        guard let server = nv["server"] as? String, let host = URL(string: server)?.host,
              host.hasSuffix(".nicovideo.jp"), let key = nv["threadKey"] as? String,
              let params = nv["params"] as? Object else { throw NCOError.invalid }
        var additionals: [String: Int] = [:]
        additionals["when"] = candidate.when
        let body = try await data("https://\(host)/v1/threads",
                                  post: ["threadKey": key, "params": params, "additionals": additionals], threads: true)
        return try videoRows(body)
    }

    static func videoRows(_ body: Data) throws -> [NCOComment] {
        guard let threads = (try json(body)["data"] as? Object)?["threads"] as? [Object] else { throw NCOError.invalid }
        return threads.flatMap { thread -> [NCOComment] in
            let prefix = string(thread["id"]) + ":" + string(thread["fork"]) + ":"
            return (thread["comments"] as? [Object] ?? []).compactMap { row in
                guard let ms = row["vposMs"] as? Double, let text = row["body"] as? String else { return nil }
                return NCOComment(id: prefix + string(row["id"] ?? row["no"]), time: ms / 1000,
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
                guard let file = entry["name"] as? String, file.hasSuffix(".xml") else { continue }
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
