// Independent Swift implementation of the V1 / comment-zouryou JSON interchange.
// Only allowlisted comment fields are persisted. No watch responses, cookies or keys.
import Foundation
import SQLite3

extension NCOComment {
    // The Chrome exporter collapses main and easy into "comment-zouryou".
    var postKey: String {
        let parts = id.split(separator: ":", maxSplits: 2)
        if parts.count == 3 && parts[0] == "nv" { return String(parts[2]) }
        return "local:" + id
    }
}

struct NCOPost: Codable {
    var id: String
    var body: String
    var vposMs: Int
    var commands: [String]
    var userId: String
    var no: Int?
    var postedAt: String?
    var isPremium: Bool?
    var nicoruCount: Int?
    var score: Int?
    var shiroxFork: String

    init(_ row: NCOComment) {
        id = row.postKey
        body = row.body
        vposMs = Int((row.time * 1000).rounded())
        commands = row.commands
        userId = row.user
        postedAt = row.postedAt
        isPremium = row.premium
        shiroxFork = row.id.hasPrefix("nv:owner:") ? "owner" : row.id.hasPrefix("nv:easy:") ? "easy" : "main"
    }

    init(_ obj: [String: Any], fork: String) throws {
        guard let text = obj["body"] as? String, text.utf8.count <= 8192,
              let ms = obj["vposMs"] as? Double, ms.isFinite, (0...86400000).contains(ms),
              obj["commands"] == nil || obj["commands"] is [String] else { throw NCOError.invalid }
        body = text
        vposMs = Int(ms.rounded())
        commands = obj["commands"] as? [String] ?? []
        guard commands.count <= 128, commands.allSatisfy({ $0.utf8.count <= 512 }) else { throw NCOError.invalid }
        userId = obj["userId"] as? String ?? (obj["userId"] as? NSNumber)?.stringValue ?? ""
        no = obj["no"] as? Int
        postedAt = obj["postedAt"] as? String
        isPremium = obj["isPremium"] as? Bool
        nicoruCount = obj["nicoruCount"] as? Int
        score = obj["score"] as? Int
        shiroxFork = fork == "owner" ? "owner" : (fork == "easy" || obj["shiroxFork"] as? String == "easy") ? "easy" : "main"
        let value = obj["id"] as? String ?? (obj["id"] as? NSNumber)?.stringValue ?? ""
        if !value.isEmpty && value != "0" {
            guard value.utf8.count <= 512 && !value.contains("\0") else { throw NCOError.invalid }
            id = value
        } else {
            // Some legacy exports omit IDs. A body or a position alone is never an ID.
            guard let no, no > 0, let postedAt, !postedAt.isEmpty else { throw NCOError.invalid }
            id = "legacy:" + [userId, postedAt, String(no), String(vposMs)].map { Data($0.utf8).base64EncodedString() }.joined(separator: ":")
        }
    }

    var row: NCOComment {
        NCOComment(id: "nv:" + shiroxFork + ":" + id, time: Double(vposMs) / 1000, body: body, user: userId, commands: commands,
                   postedAt: postedAt, premium: isPremium)
    }
}

// Walk a mapped file and materialize only one comment at a time. JSONSerialization
// validates individual objects. Structural strings (including escaped quotes) are skipped.
private struct NCOJSONReader {
    let bytes: UnsafeRawBufferPointer
    var i = 0

    mutating func skipSpaces() {
        while i < bytes.count && (bytes[i] == 32 || bytes[i] == 9 || bytes[i] == 10 || bytes[i] == 13) { i += 1 }
    }
    mutating func take(_ c: UInt8) -> Bool {
        skipSpaces()
        if i < bytes.count && bytes[i] == c { i += 1; return true }
        return false
    }
    mutating func expect(_ c: UInt8) throws {
        guard take(c) else { throw NCOError.invalid }
    }
    mutating func skipString() throws {
        try expect(34)
        while i < bytes.count {
            let c = bytes[i]
            i += 1
            if c == 34 { return }
            if c == 92 { i += 1 }
        }
        throw NCOError.invalid
    }
    mutating func skipValue() throws {
        skipSpaces()
        let start = i
        var depth = 0
        while i < bytes.count {
            let c = bytes[i]
            if c == 34 { try skipString(); if depth == 0 { return }; continue }
            if depth == 0 && (c == 44 || c == 93 || c == 125) { break }
            if c == 91 || c == 123 { depth += 1 }
            if c == 93 || c == 125 { depth -= 1 }
            i += 1
            guard depth <= 64 else { throw NCOError.invalid }
            if depth == 0 && (c == 93 || c == 125) { return }
        }
        guard depth == 0 && i > start else { throw NCOError.invalid }
    }
    func object(_ start: Int, _ end: Int) throws -> [String: Any] {
        guard end - start <= 65536, let base = bytes.baseAddress,
              let obj = try JSONSerialization.jsonObject(with: Data(bytes: base + start, count: end - start)) as? [String: Any] else {
            throw NCOError.invalid
        }
        return obj
    }
    mutating func items(_ depth: Int = 0, _ emit: (NCOPost) throws -> Void) throws {
        guard depth < 4 else { throw NCOError.invalid }
        if take(91) {
            if take(93) { return }
            repeat { try items(depth + 1, emit) } while take(44)
            try expect(93)
            return
        }
        skipSpaces()
        let start = i
        try expect(123)
        var fork = "main"
        var children: Int?
        repeat {
            skipSpaces()
            let pos = i
            try skipString()
            let key = String(decoding: bytes[(pos + 1)..<(i - 1)], as: UTF8.self)
            try expect(58)
            skipSpaces()
            let value = i
            try skipValue()
            if key == "fork" { fork = String(decoding: bytes[value..<i], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            if key == "comments" || key == "threads" || key == "data" {
                guard children == nil else { throw NCOError.invalid }
                children = value
            }
        } while take(44)
        try expect(125)
        guard let children else {
            try emit(NCOPost(try object(start, i), fork: fork))
            return
        }
        let end = i
        i = children
        if bytes[i] == 123 { try items(depth + 1, emit) }
        else {
            try expect(91)
            if !take(93) {
                repeat {
                    skipSpaces()
                    let row = i
                    try skipValue()
                    let obj = i - row <= 65536 ? try object(row, i) : nil
                    if let obj, obj["body"] != nil {
                        try emit(NCOPost(obj, fork: fork))
                    } else {
                        i = row
                        try items(depth + 1, emit)
                    }
                } while take(44)
                try expect(93)
            }
        }
        i = end
    }

    static func read(_ data: Data, _ emit: (NCOPost) throws -> Void) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var reader = Self(bytes: buffer)
            if data.starts(with: [239,187,191]) { reader.i = 3 }
            try reader.items(0, emit)
            reader.skipSpaces()
            guard reader.i == buffer.count else { throw NCOError.invalid }
        }
    }
}

private final class NCOStatement {
    let sql: OpaquePointer
    init(_ db: OpaquePointer, _ query: String) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw NCOArchive.failure }
        sql = stmt
    }
    deinit { sqlite3_finalize(sql) }
    func set(_ index: Int32, _ text: String) {
        sqlite3_bind_text(sql, index, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    func next() throws -> Bool {
        let rc = sqlite3_step(sql)
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw NCOArchive.failure }
        return rc == SQLITE_ROW
    }
    func finish() throws { _ = try next(); sqlite3_reset(sql) }
    func string(_ column: Int32) -> String { String(cString: sqlite3_column_text(sql, column)) }
}

struct NCOArchiveInfo {
    var total = 0
    var sources: [String: Int] = [:]
    var resumable = false
}

// Each database belongs to one episode. No global connection or page response is retained.
final class NCOArchive {
    static var failure: NCOError { .service("増量データを保存・参照できません。空き容量を確認してください") }
    private let db: OpaquePointer
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let rc = sqlite3_open(url.path, &handle)
        guard rc == SQLITE_OK, let handle else { sqlite3_close(handle); throw Self.failure }
        db = handle
        sqlite3_busy_timeout(db, 3000)
        try execute("""
            CREATE TABLE IF NOT EXISTS posts(id TEXT PRIMARY KEY,src TEXT,t INTEGER,body BLOB);
            CREATE INDEX IF NOT EXISTS playback ON posts(t);
            CREATE INDEX IF NOT EXISTS by_source ON posts(src);
            CREATE TABLE IF NOT EXISTS page_counts(k TEXT PRIMARY KEY,n INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS cursors(k TEXT PRIMARY KEY,stamp INTEGER);
            """)
    }
    deinit { sqlite3_close(db) }

    private func execute(_ statement: String) throws {
        guard sqlite3_exec(db, statement, nil, nil, nil) == SQLITE_OK else { throw Self.failure }
    }

    func cursor(_ key: String) throws -> Int? {
        let s = try NCOStatement(db, "SELECT stamp FROM cursors WHERE k=?")
        s.set(1,key)
        return try s.next() ? Int(sqlite3_column_int64(s.sql,0)) : nil
    }

    // Existing v4 cursors remain valid. Only pages completed since v5 are counted.
    func pages(_ key: String) throws -> Int {
        let q = try NCOStatement(db, "SELECT n FROM page_counts WHERE k=?")
        q.set(1,key)
        return try q.next() ? Int(sqlite3_column_int64(q.sql,0)) : 0
    }

    func info() throws -> NCOArchiveInfo {
        var info = NCOArchiveInfo()
        let s = try NCOStatement(db,"SELECT src,count(*) FROM posts GROUP BY src")
        while try s.next() {
            let count = Int(sqlite3_column_int64(s.sql,1))
            info.sources[s.string(0)] = count
            info.total += count
        }
        info.resumable = try NCOStatement(db,"SELECT 1 FROM cursors WHERE stamp>0 LIMIT 1").next()
        return info
    }

    // A page and its resume point are a single transaction. If a user limit splits a
    // page, reread that page on resume, ignoring already persisted post IDs.
    func append(source: String, excluding: Set<String>, limit: Int = Int.max,
                checkpoint: (String,Int,Int)? = nil,
                _ producer: (_ emit: (NCOPost) throws -> Void) throws -> Void) throws -> Int {
        let s = try NCOStatement(db, "INSERT OR IGNORE INTO posts VALUES(?,?,?,?)")
        try execute("BEGIN IMMEDIATE")
        do {
            var n = 0, overflow = false
            try producer { post in
                try Task.checkCancellation()
                guard !post.body.isEmpty, !post.commands.contains("invisible"), !excluding.contains(post.id) else { return }
                guard n < limit else { overflow = true; return }
                let data = try self.encoder.encode(post)
                s.set(1,post.id)
                s.set(2,source)
                sqlite3_bind_int64(s.sql,3,Int64(post.vposMs))
                _ = data.withUnsafeBytes { b in
                    sqlite3_bind_blob(s.sql,4,b.baseAddress,Int32(b.count),unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                try s.finish()
                n += Int(sqlite3_changes(self.db))
            }
            if let (key,current,next) = checkpoint {
                let q = try NCOStatement(db,"INSERT OR REPLACE INTO cursors VALUES(?,?)")
                q.set(1,key)
                sqlite3_bind_int64(q.sql,2,Int64(overflow ? current : next))
                try q.finish()
                if !overflow && next != current {
                    let step = try NCOStatement(db, "INSERT INTO page_counts VALUES(?,1) ON CONFLICT(k) DO UPDATE SET n=n+1")
                    step.set(1,key)
                    try step.finish()
                }
            }
            try execute("COMMIT")
            return n
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func loadJSON(_ data: Data, source: String, excluding: Set<String>) throws -> (Int, Int) {
        var read = 0
        let added = try append(source: source, excluding: excluding) { emit in
            try NCOJSONReader.read(data) { post in
                read += 1
                try emit(post)
            }
            if read == 0 { throw NCOError.empty }
        }
        return (read,added)
    }

    func removeDuplicates(_ rows: [NCOComment]) throws {
        let s = try NCOStatement(db, "DELETE FROM posts WHERE id=?")
        try execute("BEGIN IMMEDIATE")
        do {
            for row in rows { s.set(1,row.postKey); try s.finish() }
            try execute("COMMIT")
        } catch { try? execute("ROLLBACK"); throw error }
    }

    private func visit(_ start: Int64, _ end: Int64, _ receive: (String, NCOPost) throws -> Void) throws {
        let s = try NCOStatement(db,"SELECT src,body FROM posts WHERE t BETWEEN ? AND ? ORDER BY t")
        sqlite3_bind_int64(s.sql,1,start)
        sqlite3_bind_int64(s.sql,2,end)
        while try s.next() {
            try Task.checkCancellation()
            guard let ptr = sqlite3_column_blob(s.sql,1) else { throw Self.failure }
            let bytes = Data(bytes: ptr, count: Int(sqlite3_column_bytes(s.sql,1)))
            try receive(s.string(0),decoder.decode(NCOPost.self,from:bytes))
        }
    }

    func window(time: Double, shifts: [String:Double], easy: Bool, before: Double = 24, ahead: Double = 38) throws -> [NCOComment] {
        var rows: [NCOComment] = []
        let low = time - before, high = time + ahead
        let minOffset = min(0,shifts.values.min() ?? 0)
        let maxOffset = max(0,shifts.values.max() ?? 0)
        try visit(Int64((low - maxOffset)*1000),Int64((high - minOffset)*1000)) { src, post in
            guard easy || post.shiroxFork != "easy", let shift = shifts[src] ?? (src == "JSON" ? 0 : nil) else { return }
            var row = post.row
            row.time += shift
            if (low...high).contains(row.time) { rows.append(row) }
        }
        return rows
    }

    // Write incrementally, so exporting a long episode never creates a second in-memory tree.
    func export(_ file: URL, base: [NCOComment], sources: Set<String>) throws -> Int {
        try Data().write(to: file)
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        var buffer = Data(), total = 0
        let keys = Set(base.map(\.postKey))
        func write(_ value: String) throws {
            buffer.append(contentsOf: value.utf8)
            if buffer.count > 262144 { try writer.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true) }
        }
        try write("[")
        for owner in [false,true] {
            var count = 0
            try write(owner ? ",{\"fork\":\"owner\",\"id\":1,\"comments\":[" : "{\"fork\":\"comment-zouryou\",\"id\":0,\"comments\":[")
            func save(_ p: NCOPost) throws {
                guard (p.shiroxFork == "owner") == owner else { return }
                if count > 0 { try write(",") }
                buffer.append(try encoder.encode(p))
                count += 1
            }
            for row in base { try save(NCOPost(row)) }
            try visit(0,86400000) { src, p in
                if (sources.contains(src) || src == "JSON") && !keys.contains(p.id) { try save(p) }
            }
            try write("],\"commentCount\":\(count)}")
            total += count
        }
        try write("]")
        try writer.write(contentsOf: buffer)
        return total
    }
}
