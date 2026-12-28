import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

struct NCOEpisode: Hashable {
    let title: String
    let number: Int
    let aniListID: Int?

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

struct NCORecord: Codable {
    let candidate: NCOCandidate
    let saved: Date
    let comments: [NCOComment]
}

// Disk and JSON work stay off the main actor. No tokens, URLs with signatures or playback files are stored.
actor NCOStore {
    static let shared = NCOStore()
    private let root: URL
    private var pending: [String: UUID] = [:]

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
        let files = episode.map { [file($0)] } ?? ((try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
        return files.reduce(Int64(0)) { total, url in
            total + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func remove(_ episode: NCOEpisode) throws {
        pending[episode.key] = nil
        let url = file(episode)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    func refresh(_ episode: NCOEpisode, source: NCOSource, selection: NCOCandidate? = nil,
                 latest: Bool = false, rematch: Bool = false) async throws -> NCORecord {
        try Task.checkCancellation()
        let ticket = UUID()
        pending[episode.key] = ticket
        defer {
            if pending[episode.key] == ticket { pending[episode.key] = nil }
        }
        let old = read(episode)
        var choice: NCOCandidate
        if let selection {
            choice = selection
        } else if !rematch, let stored = old?.candidate {
            choice = stored
            if latest { choice.when = nil }
        } else {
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
            choice = try await NCOClient.automatic(title, episode: episode.number, source: source)
        }
        let rows = try await NCOClient.fetch(choice)
        try Task.checkCancellation()
        guard pending[episode.key] == ticket else { throw NCOError.superseded }
        // Merge only snapshots of the same movie. A historical query must exclude newer posts.
        let merge = choice.source == .video && choice.when == nil && old?.candidate.id == choice.id
        let combined = merge ? NCOComment.normalized(rows + (old?.comments ?? [])) : rows
        let record = NCORecord(candidate: choice, saved: Date(), comments: combined)
        try save(record, for: episode)
        return record
    }

    private var nativeTitles: [Int: String] = [:]

    func save(_ record: NCORecord, for episode: NCOEpisode) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(episode), options: .atomic)
    }
}

#if os(iOS)
extension NCOEpisode {
    init(_ context: PlayerContext) {
        self.init(title: context.mediaTitle, number: context.episodeNumber, aniListID: context.aniListID)
    }
    init(_ item: DownloadItem) {
        self.init(title: item.mediaTitle, number: item.episodeNumber, aniListID: item.aniListID)
    }
}

@MainActor
enum NCODownloads {
    static func completed(_ item: DownloadItem) {
        let prefs = UserDefaults.standard
        guard prefs.object(forKey: "nco.auto") as? Bool ?? true else { return }
        let episode = NCOEpisode(item)
        let source = NCOSource(rawValue: prefs.string(forKey: "nco.source") ?? "") ?? .video
        Task {
            guard await NCOStore.shared.read(episode) == nil,
                  DownloadManager.shared.items.contains(where: { $0.id == item.id }) else { return }
            _ = try? await NCOStore.shared.refresh(episode, source: source)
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
