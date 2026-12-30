import Foundation
#if os(iOS)
import AVFoundation
import CoreMedia
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

struct NCOEpisode: Hashable {
    let title: String
    let number: Int
    let aniListID: Int?
    var subtitle: String?
    var duration: Int?

    var series: String {
        if let id = aniListID, id > 0 { return "a-\(id)" }
        let bytes = Data(NCOCandidate.fold(title).utf8)
        #if canImport(CryptoKit)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        #else
        return bytes.base64EncodedString().replacingOccurrences(of: "/", with: "_")
        #endif
    }
    var key: String { "\(series)-\(number)" }
    var delayKey: String { "nco.delay." + key }
    var seriesDelayKey: String { "nco.delay.series." + series }
    var aliasKey: String { "nco.alias." + series }
}

struct NCOTrack: Codable, Identifiable {
    var candidate: NCOCandidate
    var rows: [NCOComment]
    var verified: Bool
    var fetched: Int
    var notice: String?
    var added: Int?
    var inactive: Bool?
    var id: String { candidate.trackID }
    func offsetKey(_ ep: NCOEpisode) -> String { "nco.offset." + ep.key + "." + id }
}

struct NCORecord: Codable {
    let saved: Date
    var tracks: [NCOTrack]
    let legacy: Bool
    var reports: [String]
    var needsUpgrade: Bool { tracks.first?.added == nil }
    var added: Int { tracks.reduce(0) { $0 + ($1.added ?? 0) } }
    var candidate: NCOCandidate { tracks[0].candidate }
    var count: Int { tracks.reduce(0) { $0 + $1.rows.count } }
    var comments: [NCOComment] { tracks.flatMap(\.rows).sorted { $0.time < $1.time } }

    func timeline(_ episode: NCOEpisode, easy: Bool) -> [NCOComment] {
        var result: [NCOComment] = []
        result.reserveCapacity(count)
        for track in tracks where track.inactive != true {
            let prefs = UserDefaults.standard
            let legacyKey = "nco.offset." + episode.key + "." + track.candidate.source.rawValue
            let correction = prefs.object(forKey: track.offsetKey(episode)) as? Int ?? prefs.integer(forKey: legacyKey)
            let shift = Double(correction) / 10
            for row in track.rows where easy || !row.id.hasPrefix("nv:easy:") {
                var copy = row
                copy.time += shift
                result.append(copy)
            }
        }
        return result.sorted { ($0.time, $0.id) < ($1.time, $1.id) }
    }

    init(tracks: [NCOTrack], saved: Date = Date(), reports: [String] = []) {
        self.reports = reports
        self.tracks = tracks
        self.saved = saved
        legacy = false
    }

    private enum CodingKeys: String, CodingKey { case tracks, saved, candidate, comments, reports }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        reports = try fields.decodeIfPresent([String].self, forKey: .reports) ?? []
        saved = try fields.decode(Date.self, forKey: .saved)
        if let current = try fields.decodeIfPresent([NCOTrack].self, forKey: .tracks), !current.isEmpty {
            tracks = current
            legacy = false
        } else {
            let candidate = try fields.decode(NCOCandidate.self, forKey: .candidate)
            let rows = try fields.decode([NCOComment].self, forKey: .comments)
            tracks = [NCOTrack(candidate: candidate, rows: rows, verified: false, fetched: rows.count)]
            legacy = true
        }
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(saved, forKey: .saved)
        try fields.encode(tracks, forKey: .tracks)
        try fields.encode(reports, forKey: .reports)
    }

    // Allocate only unused space. Posts absent from a newer window stay on disk.
    // A lower limit stops additions, never evicts an earlier verified download.
    static func accumulate(_ updates: [NCOTrack], keeping history: [NCOTrack], limit: Int) -> [NCOTrack] {
        var seen = Set<String>()
        var saved: [String: [NCOComment]] = [:]
        for track in history {
            saved[track.id] = track.rows.filter { seen.insert($0.id).inserted }
        }
        var incoming = updates
        for i in incoming.indices {
            incoming[i].rows = updates[i].rows.filter { seen.insert($0.id).inserted }
        }
        let room = max(0, limit - saved.values.reduce(0) { $0 + $1.count })
        var result = combine(incoming, limit: room)
        for i in result.indices {
            let n = result[i].rows.count
            result[i].added = n
            if n < incoming[i].rows.count {
                result[i].notice = [result[i].notice, "保存上限。既存分を維持し未保存 \(incoming[i].rows.count - n) 件"]
                    .compactMap { $0 }.joined(separator: " / ")
            }
            if let prior = saved[result[i].id] {
                result[i].rows = (prior + result[i].rows).sorted { ($0.time, $0.id) < ($1.time, $1.id) }
            }
        }
        let updated = Set(result.map(\.id))
        for var track in history where !updated.contains(track.id) {
            track.rows = saved[track.id] ?? []
            track.fetched = 0
            track.added = 0
            track.notice = "今回の取得なし。保存済みの投稿を保持"
            result.append(track)
        }
        return result
    }

    // A single episode-wide budget. Keep each post ID once, never collapse by text or author.
    static func combine(_ sources: [NCOTrack], limit: Int) -> [NCOTrack] {
        var seen = Set<String>()
        var tracks: [NCOTrack] = []
        var remaining = limit
        let eligible = sources.allSatisfy(\.verified) ? sources : Array(sources.prefix(1))
        for (i, track) in eligible.enumerated() {
            var copy = track
            let quota = max(0, remaining - eligible.dropFirst(i + 1).reduce(0) {
                $0 + min($1.rows.count, limit / eligible.count)
            })
            let unique = track.rows.filter { !seen.contains($0.id) }
            copy.rows = unique.sampling(quota)
            seen.formUnion(copy.rows.map(\.id))
            remaining -= copy.rows.count
            tracks.append(copy)
        }
        return tracks
    }
}
// Disk and JSON work stay off the main actor. No tokens, URLs with signatures or playback files are stored.
actor NCOStore {
    static let shared = NCOStore()
    let root: URL
    var progress: [String:NCOProgress] = [:]
    var halted = Set<UUID>()
    var pending: [String: UUID] = [:]

    init(directory: URL? = nil) {
        root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NCOverlay", isDirectory: true)
    }

    private func file(_ episode: NCOEpisode) -> URL {
        root.appendingPathComponent(episode.key + ".json")
    }

    func read(_ episode: NCOEpisode) -> NCORecord? {
        guard let data = try? Data(contentsOf: file(episode)) else { return nil }
        return try? JSONDecoder().decode(NCORecord.self, from: data)
    }

    func bytes(_ episode: NCOEpisode? = nil) -> Int64 {
        let files = episode.map { [file($0), archiveURL($0)] } ?? ((try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
        return files.reduce(Int64(0)) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func remove(_ episode: NCOEpisode) throws {
        pending[episode.key] = nil
        suggestions[episode.key] = nil
        messages[episode.key] = nil
        progress[episode.key] = nil
        for url in [file(episode), archiveURL(episode)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private var nativeTitles: [Int: String] = [:]
    private var suggestions: [String: [NCOCandidate]] = [:]
    private var messages: [String: String] = [:]

    func status(_ episode: NCOEpisode) -> (String, [NCOCandidate]) {
        (messages[episode.key] ?? "", suggestions[episode.key] ?? [])
    }

    func query(_ episode: NCOEpisode) async -> NCOQuery {
        let alias = UserDefaults.standard.string(forKey: episode.aliasKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var title = episode.title
        if let alias, !alias.isEmpty {
            title = alias
        } else if let id = episode.aniListID, id > 0 {
            #if os(iOS)
            if let cached = nativeTitles[id] {
                title = cached
            } else if let media = try? await AniListService.shared.detail(id: id),
                      let native = media.title.native, !native.isEmpty {
                nativeTitles[id] = native
                title = native
            }
            #endif
        }
        return NCOQuery(title: title, episode: episode.number, subtitle: episode.subtitle, duration: episode.duration)
    }

    private func automatic(_ query: NCOQuery, source: NCOSource) async throws -> NCOCandidate {
        try await NCOClient.automatic(query.title, episode: query.episode, source: source,
                                      subtitle: query.subtitle, duration: query.duration)
    }

    private func track(_ choice: NCOCandidate, query: NCOQuery, options: NCOFetchOptions,
                       manual: Bool, xml: Data?) async throws -> NCOTrack {
        var batch: NCOFetch
        if let xml, choice.source == .broadcast {
            let rows = NCOComment.normalized(try NCOXML.parse(xml))
            guard !rows.isEmpty else { throw NCOError.empty }
            batch = NCOFetch(candidate: choice, rows: rows.sampling(options.ceiling), received: rows.count)
        } else {
            batch = try await NCOClient.fetch(choice, options: options)
        }
        let verified = query.score(batch.candidate) != nil &&
            (choice.source != .live || choice.programID != nil)
        guard verified || manual else { throw NCOError.noMatch }
        let fetched = batch.received ?? batch.rows.count
        return NCOTrack(candidate: batch.candidate, rows: batch.rows, verified: verified,
                        fetched: fetched, notice: batch.notice)
    }

    func refresh(_ episode: NCOEpisode, source: NCOSource, selection: NCOCandidate? = nil,
                 latest: Bool = false, rematch: Bool = false, options: NCOFetchOptions = .preferences,
                 xml: Data? = nil) async throws -> NCORecord {
        try Task.checkCancellation()
        if progress[episode.key]?.running == true { throw NCOError.service("この話の増量処理が進行中です") }
        let ticket = UUID()
        pending[episode.key] = ticket
        defer {
            if pending[episode.key] == ticket {
                pending[episode.key] = nil
                progress[episode.key]?.running = false
            }
            halted.remove(ticket)
        }
        if options.boost { progress[episode.key] = NCOProgress(message: "配信版を照合中", running: true) }
        let old = read(episode)
        let target = await query(episode)
        let reuse = !rematch && old?.legacy == false
        do {
            var choice: NCOCandidate
            if let selection { choice = selection }
            else if reuse, let stored = old?.candidate, stored.source != .broadcast {
                choice = stored
                if latest { choice.when = nil }
            } else {
                choice = try await automatic(target, source: source)
            }
            try Task.checkCancellation()
            let existing = old?.legacy == false ? old?.tracks ?? [] : []
            let previous = existing.first { $0.id == choice.trackID }
            let primary = try await track(choice, query: target, options: options,
                                          manual: selection != nil || (reuse && previous?.verified == false),
                                          xml: xml)
            var updates = [primary]
            var reports: [String] = []
            let canMix = options.mix && primary.verified && choice.when == nil
            var history: [NCOTrack] = []
            // An explicit change of primary or historical snapshot is a replacement.
            // A fresh match of the same video can reuse its posts even after "rematch".
            if previous?.candidate.when == choice.when {
                if let previous { history = [previous] }
                let addingArchive = choice.source != .video && selection != nil && canMix && old?.candidate.when == nil
                if (old?.candidate.trackID == choice.trackID || addingArchive) && primary.verified {
                    let base = choice.source == .video ? primary.candidate : old?.candidate
                    for var prior in existing where prior.id != primary.id && prior.verified && prior.candidate.when == nil {
                        if prior.candidate.source == .video, let base, prior.id != base.trackID {
                            guard target.companion(prior.candidate, of: base, editions: true) else { continue }
                            prior.inactive = !canMix || !target.companion(prior.candidate, of: base, editions: options.editions)
                        } else {
                            guard target.score(prior.candidate) != nil else { continue }
                            prior.inactive = !canMix
                        }
                        history.append(prior)
                    }
                }
            }
            if canMix && choice.source == .video {
                let base = primary.candidate
                var videos: [NCOCandidate] = []
                do {
                    videos = try await NCOClient.linkedVideos(base)
                } catch {
                    try Task.checkCancellation()
                    reports.append("dアニメ連携 ・ " + error.localizedDescription)
                }
                do {
                    // Series-only popularity results can omit the less-viewed simulcasts.
                    // Look for the episode first, then fall back to the series title.
                    for term in target.searches {
                        let matches = try await NCOClient.search(term, source: .video, official: true)
                        let valid = matches.filter { target.companion($0, of: base, editions: options.editions) }
                        videos += valid
                        if !valid.isEmpty { break }
                    }
                } catch {
                    try Task.checkCancellation()
                    reports.append("別配信版の検索 ・ " + error.localizedDescription)
                }
                videos += history.filter { $0.candidate.source == .video && $0.inactive != true }.map(\.candidate)
                var seen = Set([base.trackID])
                let companions = videos.filter { seen.insert($0.trackID).inserted }
                if companions.isEmpty { reports.append("別配信版 ・ 同じ話の候補なし") }
                if companions.count > 4 { reports.append("別配信版 ・ 1回の検索で最大4本まで") }
                for video in companions.prefix(4) {
                    try Task.checkCancellation()
                    do {
                        var extra = try await track(video, query: target, options: options, manual: true, xml: nil)
                        guard extra.candidate.channelID == video.channelID,
                              target.companion(extra.candidate, of: base, editions: options.editions) else {
                            reports.append(video.id + " ・ 動画情報が一致しないため合成対象外")
                            continue
                        }
                        extra.verified = true
                        updates.append(extra)
                    } catch {
                        try Task.checkCancellation()
                        reports.append(video.id + " ・ " + error.localizedDescription)
                    }
                }
                var files: [NCOCandidate] = []
                do {
                    files = try await NCOClient.screenings(target)
                    if files.isEmpty { reports.append("nicolog ・ 同じ話の単話上映会なし") }
                } catch {
                    try Task.checkCancellation()
                    reports.append("nicolog ・ " + error.localizedDescription)
                }
                if files.count > 4 { reports.append("nicolog ・ 1回の検索で最大4件まで") }
                for file in files.filter({ seen.insert($0.trackID).inserted }).prefix(4) {
                    try Task.checkCancellation()
                    do {
                        let archive = try await track(file, query: target, options: options, manual: false, xml: nil)
                        updates.append(archive)
                    } catch {
                        try Task.checkCancellation()
                        reports.append("nicolog " + file.title + " ・ " + error.localizedDescription)
                    }
                }
            }
            try Task.checkCancellation()
            guard pending[episode.key] == ticket else { throw NCOError.superseded }
            var tracks = NCORecord.accumulate(updates, keeping: history, limit: options.ceiling)
            if let i = tracks.firstIndex(where: { $0.candidate.source == .video && $0.inactive != true }), i > 0 {
                tracks.insert(tracks.remove(at: i), at: 0)
            }
            let record = NCORecord(tracks: tracks, reports: reports)
            try save(record, for: episode)
            suggestions[episode.key] = nil
            messages[episode.key] = nil
            if options.boost {
                await extend(episode, record: record, options: options, ticket: ticket)
            }
            return record
        } catch {
            if pending[episode.key] == ticket && !Task.isCancelled {
                if options.boost { progress[episode.key]?.message = "取得停止 ・ " + error.localizedDescription }
                if suggestions.count >= 12 { suggestions.removeAll() }
                if messages.count >= 100 { messages.removeAll() }
                messages[episode.key] = (selection?.source ?? (reuse ? old?.candidate.source : nil) ?? source).rawValue + " ・ " + error.localizedDescription
                if case NCOError.ambiguous(let items) = error { suggestions[episode.key] = Array(items.prefix(20)) }
            }
            throw error
        }
    }

    func save(_ record: NCORecord, for episode: NCOEpisode) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(episode), options: .atomic)
        let database = archiveURL(episode)
        if FileManager.default.fileExists(atPath: database.path) {
            try NCOArchive(database).removeDuplicates(record.tracks.flatMap(\.rows))
        }
    }
}

#if os(iOS)
extension NCOEpisode {
    init(_ context: PlayerContext, duration: Double = 0) {
        self.init(title: context.mediaTitle, number: context.episodeNumber, aniListID: context.aniListID,
                  subtitle: context.episodeTitle, duration: duration.isFinite && duration > 0 && duration < 86400 ? Int(duration.rounded()) : nil)
    }
    init(_ item: DownloadItem) {
        self.init(title: item.mediaTitle, number: item.episodeNumber, aniListID: item.aniListID, subtitle: item.episodeTitle)
    }
}

@MainActor
enum NCODownloads {
    static func measured(_ episode: NCOEpisode) async -> NCOEpisode {
        var result = episode
        if let item = DownloadManager.shared.items.first(where: {
            $0.state == .completed && !$0.isHLS && NCOEpisode($0).key == episode.key
        }), let url = DownloadManager.shared.fileURL(for: item),
           let length = try? await AVURLAsset(url: url).load(.duration),
           length.seconds.isFinite, length.seconds > 0, length.seconds < 86400 {
            result.duration = Int(length.seconds.rounded())
        }
        return result
    }

    static func completed(_ item: DownloadItem) {
        let prefs = UserDefaults.standard
        guard prefs.object(forKey: "nco.auto") as? Bool ?? true else { return }
        let episode = NCOEpisode(item)
        let source = NCOSource(rawValue: prefs.string(forKey: "nco.source") ?? "") ?? .video
        Task {
            let measuredEpisode = await measured(episode)
            let cached = await NCOStore.shared.read(episode)
            guard cached == nil || NCOFetchOptions.preferences.boost,
                  DownloadManager.shared.items.contains(where: { $0.id == item.id }) else { return }
            _ = try? await NCOStore.shared.refresh(measuredEpisode, source: source)
        }
    }

    static func removed(_ removed: [DownloadItem], keeping items: [DownloadItem]) {
        guard UserDefaults.standard.object(forKey: "nco.linkDelete") as? Bool ?? true else { return }
        let kept = Set(items.map { NCOEpisode($0).key })
        let orphans = removed.map { NCOEpisode($0) }.filter { !kept.contains($0.key) }
        Task {
            for episode in orphans { try? await NCOStore.shared.remove(episode) }
        }
    }
}
#endif
