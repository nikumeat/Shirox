// Uses the same HTML watch metadata and per-thread traversal as コメント増量 8.1.
// Archive checkpoints never contain authentication or account data.
import Foundation

struct NCOProgress {
    var message = ""
    var running = false
    var pages = 0
    var added = 0
    var total = 0
    var target = 0
    var normal = 0
    var multiplier = 0
    var sources: [String:Int] = [:]
    var videoTotal = 0
    var measured: Int { multiplier > 0 ? videoTotal : total }
    var achieved: Double? { normal > 0 ? Double(videoTotal) / Double(normal) : nil }
    var percent: Int? { target > 0 ? min(100, Int(100 * Double(measured) / Double(target))) : nil }
}

struct NCOThread {
    let id: String
    let fork: String

    init?(_ object: NCOClient.Object) {
        guard let name = object["fork"] as? String, ["main","owner","easy"].contains(name) else { return nil }
        let value = object["id"] as? String ?? (object["id"] as? NSNumber)?.stringValue ?? ""
        guard !value.isEmpty, value.count < 32, value.allSatisfy(\.isNumber) else { return nil }
        id = value
        fork = name
    }
}

struct NCOWatch {
    let endpoint: String
    let key: String
    let targets: [NCOThread]

    init(_ body: Data, id: String, easy: Bool) throws {
        guard let response = (try NCOClient.json(body)["data"] as? NCOClient.Object)?["response"] as? NCOClient.Object else {
            throw NCOError.invalid
        }
        var merged = response
        if let v4 = (response["$watchV4"] as? NCOClient.Object)?["data"] as? NCOClient.Object {
            merged.merge(v4) { _,new in new }
        }
        guard (merged["video"] as? NCOClient.Object)?["id"] as? String == id,
              let comment = merged["comment"] as? NCOClient.Object, let nv = comment["nvComment"] as? NCOClient.Object,
              let server = nv["server"] as? String, let url = URL(string: server), url.scheme == "https",
              let host = url.host, host == "nvcomment.nicovideo.jp" || host.hasSuffix(".nvcomment.nicovideo.jp"),
              let token = nv["threadKey"] as? String, !token.isEmpty,
              let params = nv["params"] as? NCOClient.Object, let raw = params["targets"] as? [NCOClient.Object] else {
            throw NCOError.invalid
        }
        let threads = comment["threads"] as? [NCOClient.Object] ?? []
        targets = raw.compactMap(NCOThread.init).filter { target in
            if target.fork == "easy" && !easy { return false }
            return !threads.contains { row in
                guard row["forkLabel"] as? String == target.fork, let label = row["label"] as? String else { return false }
                let value = row["id"] as? String ?? (row["id"] as? NSNumber)?.stringValue
                return value == target.id && (label.contains("extra") || label == "ai")
            }
        }.sorted { $0.fork == "main" && $1.fork != "main" }
        guard !targets.isEmpty else { throw NCOError.empty }
        endpoint = "https://" + host + "/v1/threads"
        key = token
    }

    static func embedded(_ html: Data) throws -> Data {
        guard let s = String(data: html, encoding: .utf8),
              let tag = s.range(of: #"<meta\b[^>]*\bname=["']server-response["'][^>]*>"#, options: [.regularExpression,.caseInsensitive]),
              let attr = s[tag].range(of: #"\bcontent="[^"]*""#, options: .regularExpression) else { throw NCOError.invalid }
        let text = String(s[attr].dropFirst(9).dropLast())
            .replacingOccurrences(of: "&quot;",with:"\"").replacingOccurrences(of: "&#34;",with:"\"")
            .replacingOccurrences(of: "&#39;",with:"'").replacingOccurrences(of: "&lt;",with:"<")
            .replacingOccurrences(of: "&gt;",with:">").replacingOccurrences(of: "&amp;",with:"&")
        return Data(text.utf8)
    }

    static func open(_ id: String, easy: Bool, signedIn: Bool) async throws -> Self {
        guard id.range(of: #"^(?:so|sm)[0-9]+$"#,options:.regularExpression) != nil else { throw NCOError.invalid }
        try await NCOPacer.shared.wait()
        #if os(iOS)
        if signedIn {
            let body = try await NCOAccount.shared.watch(id)
            return try Self(body, id: id, easy: easy)
        }
        #endif
        let address = "https://www.nicovideo.jp/watch/" + id
        let html = try await NCOClient.data(address)
        if let data = try? embedded(html), let source = try? Self(data, id: id, easy: easy) { return source }
        return try await Self(NCOClient.data(address,query:["responseType":"json"]),id:id,easy:easy)
    }

    func page(_ target: NCOThread, when: Int) async throws -> NCOHistoryPage {
        try await NCOPacer.shared.wait()
        let params: NCOClient.Object = ["language":"ja-jp","targets":[["fork":target.fork,"id":target.id]]]
        let page = try await NCOClient.data(endpoint, post: [
            "threadKey":key, "params":params, "additionals":["when":when,"res_from":-1000]
        ],threads:true)
        return try NCOHistoryPage(page, target: target, when: when)
    }
}

struct NCOHistoryPage {
    var posts: [NCOPost]
    var next: Int
    var reachedPCStart = false
    init(_ body: Data, target: NCOThread, when: Int) throws {
        guard let threads = (try NCOClient.json(body)["data"] as? NCOClient.Object)?["threads"] as? [NCOClient.Object],
              let thread = threads.first(where: { t in
                  guard let item = NCOThread(t) else { return false }
                  return item.id == target.id && item.fork == target.fork
              }), let comments = thread["comments"] as? [NCOClient.Object] else { throw NCOError.invalid }
        posts = try comments.map { try NCOPost($0, fork: target.fork) }
        next = 0
        guard let earliest = posts.min(by: { ($0.no ?? Int.max) < ($1.no ?? Int.max) }) else { return }
        guard let n = earliest.no, n > 0 else { throw NCOError.invalid }
        reachedPCStart = n < 5
        if n == 1 { return }
        let formatter = ISO8601DateFormatter()
        let raw = earliest.postedAt ?? ""
        let date = formatter.date(from: raw)
        formatter.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        guard let time = date ?? formatter.date(from: raw) else { throw NCOError.invalid }
        let stamp = Int(time.timeIntervalSince1970)
        // Never invent a timestamp to jump across a dense burst.
        next = stamp < when ? stamp : when
    }
}

extension NCOStore {
    func archiveURL(_ ep: NCOEpisode) -> URL {
        root.appendingPathComponent(ep.key + ".sqlite")
    }

    func archiveInfo(_ ep: NCOEpisode) -> NCOArchiveInfo {
        let url = archiveURL(ep)
        guard FileManager.default.fileExists(atPath:url.path) else { return NCOArchiveInfo() }
        return (try? NCOArchive(url).info()) ?? NCOArchiveInfo()
    }
    func state(_ ep: NCOEpisode) -> NCOProgress { progress[ep.key] ?? NCOProgress() }
    func pause(_ ep: NCOEpisode) {
        if let t = pending[ep.key], progress[ep.key]?.running == true {
            halted.insert(t)
            progress[ep.key]?.message = "現在の通信が終わり次第中断します"
        }
    }
    private func check(_ ep: NCOEpisode, _ ticket: UUID) throws {
        try Task.checkCancellation()
        guard !halted.contains(ticket), pending[ep.key] == ticket else { throw CancellationError() }
    }

    func extend(_ ep: NCOEpisode, record: NCORecord, options: NCOFetchOptions, ticket: UUID) async {
        var state = NCOProgress(message: "増量を準備中", running: true, total: record.count, target: options.limit)
        defer {
            state.running = false
            if pending[ep.key] == ticket { progress[ep.key] = state }
        }
        do {
            try check(ep,ticket)
            let videos = record.tracks.filter { $0.verified && $0.inactive != true && $0.candidate.source == .video && $0.candidate.when == nil }
            guard !videos.isEmpty else { throw NCOError.noMatch }
            let db = try NCOArchive(archiveURL(ep))
            let known = Set(record.tracks.flatMap { $0.rows.map(\.postKey) })
            state.normal = videos.reduce(0) { $0 + $1.fetched }
            state.multiplier = options.multiplier
            if options.multiplier > 0 {
                state.target = NCOLoadPlan.estimate(seconds:videos.map { $0.candidate.seconds },multiplier:options.multiplier)
            }
            for track in record.tracks where track.inactive != true {
                state.sources[track.candidate.id, default:0] += track.rows.count
            }
            for (key,n) in try db.info().sources where state.sources[key] != nil || key == "JSON" {
                state.sources[key, default:0] += n
            }
            state.total = state.sources.values.reduce(0,+)
            state.videoTotal = videos.reduce(0) { $0 + (state.sources[$1.candidate.id] ?? 0) }
            if state.total >= options.requested {
                state.message = "指定件数に到達。上限を上げるかALLを選んでください"
                return
            }
            #if os(iOS)
            let signedIn = await NCOAccount.shared.verify()
            let sessionID = await NCOAccount.shared.generation
            #else
            let signedIn = false
            #endif
            if !signedIn, await NCOPacer.shared.historyDenied {
                state.message = "日時指定が拒否されています。公式サイトでログインするか、JSONを読み込んでください"
                return
            }
            var hitLimit = false
            for track in videos {
                if state.total >= options.requested { break }
                let id = track.candidate.id
                state.message = id + " ・ 視聴情報を確認中"
                progress[ep.key] = state
                var source = try await NCOWatch.open(id, easy: options.easy, signedIn: signedIn)
                for target in source.targets {
                    let key = [id,target.id,target.fork].joined(separator: "|")
                    var when = try db.cursor(key) ?? Int(Date().timeIntervalSince1970)
                    var renewed = false
                    var completed = try db.pages(key)
                    while when > 0 && state.total < options.requested {
                        if options.multiplier > 0 && completed >= options.multiplier {
                            hitLimit = true
                            break
                        }
                        try check(ep,ticket)
                        #if os(iOS)
                        if signedIn, await NCOAccount.shared.generation != sessionID { throw CancellationError() }
                        #endif
                        state.message = id + " ・ " + target.fork + " ・ " + Date(timeIntervalSince1970: Double(when)).formatted()
                        progress[ep.key] = state
                        let page: NCOHistoryPage
                        do {
                            page = try await source.page(target,when:when)
                        } catch NCOError.service(let code) where code.contains("EXPIRED_TOKEN") && !renewed {
                            source = try await NCOWatch.open(id, easy: options.easy, signedIn: signedIn)
                            renewed = true
                            continue
                        } catch NCOError.service(let code) where code.contains("INVALID_TOKEN") {
                            if !signedIn { await NCOPacer.shared.denyHistory() }
                            #if os(iOS)
                            if signedIn, await NCOAccount.shared.verify(force:true) {
                                state.message = id + " ・ " + code + "。ログインは有効ですが日時指定が拒否されました"
                                return
                            }
                            #endif
                            state.message = id + " ・ " + code + "。公式サイトのログイン状態を確認するか、PCのJSONを読み込んでください"
                            return
                        }
                        try check(ep,ticket)
                        let count = try db.append(source:id,excluding:known,limit:options.requested-state.total,
                                                  checkpoint:(key,when,page.next)) { emit in
                            for post in page.posts { try emit(post) }
                        }
                        completed += 1
                        state.sources[id, default:0] += count
                        state.pages += 1
                        state.added += count
                        state.total += count
                        state.videoTotal += count
                        renewed = false
                        if when == page.next && state.total < options.requested {
                            state.message = id + " ・ 同じ取得位置のため中断しました"
                            return
                        }
                        when = page.next
                        if options.multiplier > 0 && page.reachedPCStart { break }
                    }
                }
            }
            state.message = state.total >= options.requested ? "指定件数に到達" : hitLimit ? "指定倍率のページ数に到達" : "取得可能な範囲の読み込みが終了しました"
        } catch is CancellationError {
            state.message = "中断しました。保存した位置から再開できます"
        } catch {
            state.message = "中断 ・ " + (error is NCOError ? error.localizedDescription : "通信または保存に失敗しました")
        }
    }

    func importFile(_ url: URL, episode: NCOEpisode) throws -> String {
        guard pending[episode.key] == nil else { throw NCOError.superseded }
        #if os(iOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let record = read(episode)
        let videos = (record?.tracks ?? []).filter { $0.candidate.source == .video }.map { $0.candidate.id }
        let name = url.deletingPathExtension().lastPathComponent
        let videoID = name.range(of: #"^(?:so|sm)[0-9]+(?=$|[ ._(-])"#,options:.regularExpression).map { String(name[$0]) }
        if let id = videoID, !videos.isEmpty && !videos.contains(id) { throw NCOError.noMatch }
        guard let bytes = try url.resourceValues(forKeys:[.fileSizeKey]).fileSize, bytes > 0, bytes <= 512 * 1024 * 1024 else {
            throw NCOError.service("JSONは512 MiBまでです")
        }
        let data = try Data(contentsOf:url,options:.mappedIfSafe)
        let db = try NCOArchive(archiveURL(episode))
        let known = Set((record?.tracks ?? []).flatMap { $0.rows.map(\.postKey) })
        let (received,added) = try db.loadJSON(data,source:videoID ?? "JSON",excluding:known)
        progress[episode.key] = nil
        return "JSON読込 \(received) 件 ・ 新規保存 \(added) 件"
    }

    func exportFile(_ ep: NCOEpisode) throws -> URL {
        let record = read(ep)
        let base = (record?.tracks ?? []).filter { $0.inactive != true }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        do {
            let db = try NCOArchive(archiveURL(ep))
            var sources = Set(base.map { $0.candidate.id })
            if record == nil { sources.formUnion(try db.info().sources.keys) }
            let count = try db.export(file,base:base.flatMap(\.rows),sources:sources)
            guard count > 0 else { throw NCOError.empty }
            return file
        } catch { try? FileManager.default.removeItem(at:file); throw error }
    }
}

extension NCOStore {
    func removeArchive(_ episode: NCOEpisode) throws {
        guard pending[episode.key] == nil else { throw NCOError.superseded }
        let url = archiveURL(episode)
        if FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
        progress[episode.key] = nil
    }
}
