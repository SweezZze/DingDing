import Foundation

/// Boxing cards and results from Boxerbook (https://boxerbook.com/developers).
/// Free for personal use with attribution: 50 requests a day without a key, 100 with a free key.
/// There is NO live data: boxing alarms ring at the expected time, never on a live event.
struct BoxingClient {
    enum ClientError: Error, LocalizedError {
        case quota
        case badStatus(Int)
        case malformed

        var errorDescription: String? {
            switch self {
            case .quota: "limite quotidienne de Boxerbook atteinte (ajoute une clé gratuite dans Réglages)"
            case .badStatus(let code): "Boxerbook a répondu \(code)"
            case .malformed: "réponse Boxerbook illisible"
            }
        }
    }

    var apiKey: String?

    func upcomingCards() async throws -> [EventDetail] {
        try BoxingParser.parseSchedule(try await get("schedule?when=30d"), announced: BoxingParser.announcedTimes)
    }

    /// Results of the last days, by bout id.
    func results() async throws -> [String: FightResult] {
        try BoxingParser.parseResults(try await get("results?days=3"))
    }

    private func get(_ path: String) async throws -> Data {
        var request = URLRequest(url: URL(string: "https://boxerbook.com/v1/\(path)")!, timeoutInterval: 20)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let apiKey = apiKey?.trimmingCharacters(in: .whitespaces).nonEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 200
        if code == 429 { throw ClientError.quota }
        guard (200..<300).contains(code) else { throw ClientError.badStatus(code) }
        return data
    }

    // MARK: - Photos (Wikimedia Commons, through Wikidata)

    /// Photo file URL of each Wikidata id that has one.
    static func photos(for wikidataIds: [String]) async -> [String: URL]? {
        guard !wikidataIds.isEmpty else { return [:] }
        let values = wikidataIds.map { "wd:\($0)" }.joined(separator: " ")
        var components = URLComponents(string: "https://query.wikidata.org/sparql")!
        components.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: "SELECT ?i ?p WHERE { VALUES ?i { \(values) } ?i wdt:P18 ?p }"),
        ]
        guard let (data, response) = try? await URLSession.shared.data(from: components.url!),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bindings = (root["results"] as? [String: Any])?["bindings"] as? [[String: [String: Any]]] else { return nil }
        var result: [String: URL] = [:]
        for row in bindings {
            guard let item = row["i"]?["value"] as? String, let id = item.split(separator: "/").last.map(String.init),
                  let file = row["p"]?["value"] as? String,
                  let url = URL(string: file.replacingOccurrences(of: "http://", with: "https://") + "?width=500") else { continue }
            if result[id] == nil { result[id] = url }
        }
        return result
    }
}

enum BoxingParser {
    /// Announced running order and times typed by hand for big nights (Resources/BoxingTimes.json):
    /// event id → bout id → time.
    static let announcedTimes: [String: [String: Date]] = {
        guard let url = Bundle.main.url(forResource: "BoxingTimes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode([String: [String: String]].self, from: data) else { return [:] }
        return raw.mapValues { $0.compactMapValues { ESPNParser.date($0) } }
    }()

    /// Keeps the nights worth an alarm: a known start time and a broadcaster (or bookmakers' interest).
    static func parseSchedule(_ data: Data, announced: [String: [String: Date]] = [:]) throws -> [EventDetail] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { throw BoxingClient.ClientError.malformed }
        return events.compactMap { event in
            guard let number = event["id"] as? Int,
                  let start = ESPNParser.date(event["main_card_utc"] as? String ?? event["start_utc"] as? String),
                  let bouts = event["bouts"] as? [[String: Any]], !bouts.isEmpty else { return nil }
            let broadcasts = event["broadcasts"] as? [[String: Any]] ?? []
            guard !broadcasts.isEmpty || bouts.contains(where: { books($0) >= 5 }) else { return nil }
            return card(id: String(number), event: event, start: start, bouts: bouts, announced: announced[String(number)] ?? [:])
        }
    }

    private static func card(id: String, event: [String: Any], start: Date, bouts: [[String: Any]], announced: [String: Date]) -> EventDetail {
        // Boxerbook names the main event (or lists it first) but gives no running order:
        // rank the others by how big they are, unless the times were announced.
        let mainIndex = bouts.firstIndex { $0["main_event"] as? Bool == true } ?? 0
        let main = bouts[mainIndex]
        func boutId(_ bout: [String: Any]) -> String { (bout["id"] as? Int).map(String.init) ?? "" }
        var others = bouts.enumerated().filter { $0.offset != mainIndex }.map(\.element)
        others = others.enumerated().sorted { a, b in
            if let ta = announced[boutId(a.element)], let tb = announced[boutId(b.element)], ta != tb { return ta < tb }
            let ra = rank(a.element), rb = rank(b.element)
            return ra != rb ? ra < rb : a.offset > b.offset
        }.map(\.element)
        let ordered = others + [main]

        let fights = ordered.enumerated().map { index, bout -> Fight in
            let fromEnd = ordered.count - 1 - index
            // Without announced times: main event about 2 h after the main card starts (30 min per
            // bout), earlier bouts before it. Deliberately on the early side: it's an alarm.
            let span = TimeInterval(min(ordered.count - 1, 4)) * 30 * 60
            let guess = fromEnd <= 4 ? start.addingTimeInterval(span - Double(fromEnd) * 30 * 60)
                                     : start.addingTimeInterval(-Double(fromEnd - 4) * 25 * 60)
            let time = announced[boutId(bout)] ?? guess
            let isMainCard = time >= start
            let title = bout["title_text"] as? String
            let notes = [fromEnd == 0 ? "Main Event" : nil, title == nil ? nil : "Title Fight"].compactMap { $0 }
            let sides = (bout["display"] as? [String]) ?? ["a", "b"]
            return Fight(id: "box-\(boutId(bout))",
                         order: index,
                         segment: isMainCard ? "main" : "undercard",
                         segmentName: isMainCard ? "Main card" : "Undercard",
                         segmentStart: start,
                         weightClass: division(bout["division"] as? String),
                         note: notes.joined(separator: " - ").nonEmpty,
                         fighters: sides.compactMap { (bout[$0] as? [String: Any]).map(fighter) },
                         state: state(bout["status"] as? String),
                         startTime: time)
        }
        let firstTime = fights.compactMap(\.startTime).min() ?? start
        let withSegments = fights.map { fight -> Fight in
            var fight = fight
            if fight.segment == "undercard" { fight.segmentStart = firstTime }
            return fight
        }
        let name = fights.last?.label ?? "Boxe"
        let place = [event["venue"] as? String, event["city"] as? String].compactMap { $0 }.joined(separator: ", ")
        let summary = EventSummary(id: "box-\(id)", league: .boxing, name: name, shortName: name,
                                   date: firstTime, state: "pre", venue: place.nonEmpty)
        return EventDetail(summary: summary, fights: withSegments, fetchedAt: Date())
    }

    private static func books(_ bout: [String: Any]) -> Int { (bout["market"] as? [String: Any])?["books"] as? Int ?? 0 }

    private static func rank(_ bout: [String: Any]) -> Int {
        (bout["title_text"] is String ? 100 : 0) + books(bout) * 2 + (bout["scheduled_rounds"] as? Int ?? 0)
    }

    static func fighter(_ side: [String: Any]) -> Fighter {
        let name = side["name"] as? String ?? "?"
        let slug = side["slug"] as? String
        let id = (side["id"] as? Int).map { "box-\($0)" } ?? "box-\(name.lowercased().replacingOccurrences(of: " ", with: "-"))"
        return Fighter(id: id, name: name, shortName: name, record: side["record"] as? String,
                       country: side["country"] as? String, wikidataId: slug.flatMap(wikidataId))
    }

    /// "tyson-fury-q1000592" → "Q1000592"
    static func wikidataId(_ slug: String) -> String? {
        guard let last = slug.split(separator: "-").last, last.first == "q", last.count > 1,
              last.dropFirst().allSatisfy(\.isNumber) else { return nil }
        return last.uppercased()
    }

    private static func state(_ status: String?) -> FightState {
        let status = (status ?? "").lowercased()
        return status.contains("cancel") || status.contains("postpon") ? .canceled : .scheduled
    }

    static func parseResults(_ data: Data) throws -> [String: FightResult] {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bouts = root["bouts"] as? [[String: Any]] else { throw BoxingClient.ClientError.malformed }
        var results: [String: FightResult] = [:]
        for bout in bouts {
            guard let id = bout["id"] as? Int, let winner = bout["winner"] as? String else { continue }
            let method: String? = winner == "draw" ? "Nul" : (winner == "nc" ? "No contest" : method(bout["method"] as? String))
            results["box-\(id)"] = FightResult(winnerId: (bout[winner] as? [String: Any]).map { fighter($0).id },
                                               method: method, detail: nil,
                                               round: bout["round"] as? Int, clock: bout["time"] as? String)
        }
        return results
    }

    private static func method(_ code: String?) -> String? {
        switch code?.uppercased() {
        case "UD": "Décision unanime"
        case "SD": "Décision partagée"
        case "MD": "Décision majoritaire"
        case "PTS", "TD": "Décision"
        case "RTD": "Abandon"
        default: code
        }
    }

    static func division(_ code: String?) -> String {
        guard var code, code != "other" else { return "Boxe" }
        let women = code.hasPrefix("w_")
        if women { code = String(code.dropFirst(2)) }
        let names = ["hea": "Lourds", "bri": "Bridger", "cru": "Lourds-légers", "lhea": "Mi-lourds", "smid": "Super-moyens",
                     "mid": "Moyens", "swel": "Super-welters", "wel": "Welters", "slig": "Super-légers", "lig": "Légers",
                     "sfea": "Super-plumes", "fea": "Plumes", "sban": "Super-coqs", "ban": "Coqs", "sfly": "Super-mouches",
                     "fly": "Mouches", "lfly": "Mi-mouches", "min": "Pailles", "atom": "Atomes"]
        return (names[code] ?? "Boxe") + (women ? " (F)" : "")
    }
}
