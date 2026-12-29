// Syoboi Calendar TitleSearch / ProgLookup and NCOverlay's Jikkyo channel correspondence.
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

final class NCOPrograms: NSObject, XMLParserDelegate {
    private static let stations = [
        "1":"jk1","2":"jk2","4":"jk4","6":"jk5","5":"jk6","7":"jk7","3":"jk8","19":"jk9",
        "14":"jk10","8":"jk11","13":"jk12","58":"jk13","66":"jk14","9":"jk101","179":"jk103",
        "71":"jk141","18":"jk151","16":"jk161","15":"jk171","17":"jk181","204":"jk191","97":"jk192",
        "76":"jk193","285":"jk200","286":"jk201","128":"jk211","129":"jk222","197":"jk236",
        "251":"jk252","271":"jk260","273":"jk263","272":"jk265","20":"jk333"
    ]

    static func search(_ target: NCOQuery) async throws -> [NCOCandidate] {
        let response = try await NCOClient.data("https://cal.syoboi.jp/json.php",
            query: ["Req":"TitleSearch", "Search":target.title, "Limit":"15"])
        guard let titles = try NCOClient.json(response)["Titles"] as? [String: NCOClient.Object] else {
            throw NCOError.noMatch
        }
        let results = titles.compactMapValues { row -> String? in
            guard let title = row["Title"] as? String,
                  NCOQuery.series(title) == NCOQuery.series(target.title) else { return nil }
            return title
        }
        guard results.count == 1, let (id, name) = results.first else { throw NCOError.noMatch }
        let xml = try await NCOClient.data("https://cal.syoboi.jp/db.php", query: [
            "Command":"ProgLookup", "TID":id, "Count":String(target.episode),
            "ChID":stations.keys.sorted().joined(separator: ","), "JOIN":"SubTitles"
        ])
        return try parse(xml, id: id, title: name, target: target)
    }

    static func parse(_ data: Data, id: String, title: String, target: NCOQuery) throws -> [NCOCandidate] {
        let parser = XMLParser(data: data)
        let delegate = NCOPrograms()
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else { throw NCOError.invalid }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func time(_ value: String) -> Int? {
            if let seconds = Int(value) { return seconds }
            return (formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)).map { Int($0.timeIntervalSince1970) }
        }
        return delegate.programs.compactMap { entry -> NCOCandidate? in
            guard entry["TID"] == id, entry["Count"] == String(target.episode), entry["Deleted"] != "1",
                  let pid = entry["PID"], let channel = stations[entry["ChID"] ?? ""],
                  let start = time(entry["StTime"] ?? ""), let end = time(entry["EdTime"] ?? ""),
                  end > start, end <= Int(Date().timeIntervalSince1970), end - start <= 21600 else { return nil }
            let subtitle = entry["STSubTitle"] ?? entry["SubTitle"] ?? ""
            let row = NCOCandidate(id: channel, title: "\(title) 第\(target.episode)話 \(subtitle)",
                                   seconds: end - start, source: .live, start: start, programID: pid)
            return target.score(row) == nil ? nil : row
        }.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
    }

    private var programs: [[String:String]] = []
    private var current: [String:String] = [:]
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes attrs: [String:String]) {
        if name == "ProgItem" { current = [:] }
        text = ""
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "ProgItem" { programs.append(current) }
        else { current[name] = text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }
}
