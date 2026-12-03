import Foundation
import WoodruffKit

/// TMDB, for the posters, stories, ratings and episode names, as the TV looks them up (Tmdb.kt): the same searches,
/// the same picks, and answers kept on this device (so a title is looked up once, and shows offline). A match and a
/// title's details are kept for good; "no match" and a season's episodes are asked again a week on (TMDB adds films,
/// and names a season's later episodes as they air), a season behind the answer already kept.
@MainActor
final class TMDB {
    static let shared = TMDB()

    static var key: String? { Keychain.get("tmdb.key").flatMap { $0.isEmpty ? nil : $0 } }
    private static let api = "https://api.themoviedb.org/3/"
    static let posterBase = "https://image.tmdb.org/t/p/w342"
    static let backdropBase = "https://image.tmdb.org/t/p/w1280"
    static let stillBase = "https://image.tmdb.org/t/p/w300"

    struct Hit: Codable, Hashable {
        var id: Int
        var poster: String?
        var backdrop: String?
        var overview: String?
        var year: Int?
        var genres: [String]
        var rating: Double?
        /// TMDB's own name for it (kept from Clean Up on; nil in answers kept from before).
        var name: String? = nil
    }

    struct Details: Codable, Hashable {
        var runtime: Double?
        var ageRating: String?
        var cast: [String]
    }

    struct EpisodeMeta: Codable, Hashable {
        var name: String?
        var overview: String?
        var still: String?
        var runtime: Double?
    }

    /// Answers as kept: "m:"/"t:" searches (nil = no match), "d:" details, "e:" a season's episodes.
    private struct Cache: Codable {
        var hits: [String: Hit?] = [:]
        var details: [String: Details] = [:]
        var seasons: [String: [String: EpisodeMeta]] = [:]
        /// When each "no match" ("h|" and its search) and each season ("s|" and its key) was last asked, in seconds
        /// since 1970. Answers kept from before these were noted count as a week old.
        var asked: [String: Double]?
    }
    private var cache: Cache
    private var dirty = false
    private var saving: Task<Void, Never>?
    private let file = watchFile("tmdb.json")
    /// TMDB's kept answers as read off the main thread at launch (`prewarm`).
    nonisolated private static let early = EarlyRead<Cache>(watchFile("tmdb.json"))
    /// Starts reading the kept answers in the background, ahead of Watch.
    nonisolated static func prewarm() { _ = early }
    /// At most six questions to TMDB at a time (the TV's limit).
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Seasons being asked again behind the answer kept.
    private var renewing: Set<String> = []

    /// Why TMDB last turned the app away (its key refused, TMDB itself down), for Settings → Watch: nil once it answers
    /// again, and for a key other than the one it refused.
    var problem: String? { problemKey == Self.key ? problemText : nil }
    private var problemText: String?
    private var problemKey: String?

    /// How long "no match" and a season's episodes are kept before they're asked again.
    private static let keptFor: Double = 7 * 86_400

    private func fresh(_ k: String) -> Bool {
        guard let at = cache.asked?[k] else { return false }
        return Date().timeIntervalSince1970 - at < Self.keptFor
    }

    private func stamp(_ k: String) {
        if cache.asked == nil { cache.asked = [:] }
        cache.asked?[k] = Date().timeIntervalSince1970
    }

    private init() {
        cache = Self.early.take() ?? Cache()
    }

    private func save() {
        dirty = true
        guard saving == nil else { return }
        saving = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.saving = nil
            guard self.dirty else { return }
            self.dirty = false
            DiskWriter.write(self.cache, to: self.file)
        }
    }

    private func slot() async {
        if running < 6 { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }

    private func get(_ path: String, _ query: [String: String] = [:]) async throws -> [String: Any] {
        guard let key = Self.key else { throw GoogleDrive.Failure("Add a TMDB key in Settings for posters and descriptions.") }
        await slot()
        defer { release() }
        var c = URLComponents(string: Self.api + path)!
        var items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        let bearer = key.hasPrefix("eyJ")
        if !bearer { items.append(.init(name: "api_key", value: key)) }
        c.queryItems = items.isEmpty ? nil : items
        var r = URLRequest(url: c.url!)
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if bearer { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        r.timeoutInterval = 20
        do {
            let answer = try await Self.fetch(r)
            if problemText != nil { problemText = nil; problemKey = nil }
            return answer.json
        } catch let refused as Refused {
            // Said in Settings → Watch (it said "On" whatever TMDB answered, with no posters anywhere).
            if refused.general { problemText = refused.errorDescription; problemKey = key }
            throw refused
        }
    }

    /// TMDB's answer when it wasn't one: its status.
    private struct Refused: LocalizedError {
        let code: Int
        var errorDescription: String? { code == 401 ? "TMDB didn’t accept the key." : "TMDB answered \(code)." }
        /// About TMDB itself (the key refused, TMDB down), not one question (a season it doesn't have).
        var general: Bool { code == 401 || code == 403 || code >= 500 }
    }

    /// TMDB's answer, read off the main actor and then only handed over. A title's details carry its whole cast and
    /// crew (a long-running show's are hundreds of KB, some a megabyte or more) and a season its episodes' guest stars:
    /// read on the main thread, a title's page held the remote as it opened, and the library's first fill did so for
    /// every title.
    private struct Answer: @unchecked Sendable {
        var json: [String: Any]
    }

    nonisolated private static func fetch(_ r: URLRequest) async throws -> Answer {
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw Refused(code: code) }
        return Answer(json: (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:])
    }

    // MARK: Searches

    /// The film or show for [title] ([year] when the file name gave one), or nil when TMDB has none.
    func find(_ title: String, year: Int?, tv: Bool) async -> Hit? {
        let k = "\(tv ? "t" : "m"):\(title.lowercased()):\(year.map(String.init) ?? "")"
        // A match is kept for good; "no match" for a week (TMDB may have the title by then).
        if let kept = cache.hits[k], kept != nil || fresh("h|" + k) { return kept }
        guard Self.key != nil else { return nil }
        do {
            var hit = try await search(title, year: year, tv: tv)
            if hit == nil, year != nil { hit = try await search(title, year: nil, tv: tv) }
            cache.hits[k] = .some(hit)
            if hit == nil { stamp("h|" + k) } else { cache.asked?["h|" + k] = nil }
            save()
            return hit
        } catch { return nil }   // asked again next time
    }

    private func search(_ title: String, year: Int?, tv: Bool) async throws -> Hit? {
        var q = ["query": title]
        if tv { if let year { q["first_air_date_year"] = String(year) } } else {
            q["include_adult"] = "false"
            if let year { q["year"] = String(year) }
        }
        let j = try await get(tv ? "search/tv" : "search/movie", q)
        let results = j["results"] as? [[String: Any]] ?? []
        // A film: the first of the top five with a poster, else the top one. A show: the top one.
        let pick = tv ? results.first : (results.prefix(5).first { ($0["poster_path"] as? String) != nil } ?? results.first)
        guard let r = pick else { return nil }
        return Self.hit(r, tv: tv)
    }

    /// A search result (or a title's own page) as a `Hit`.
    private static func hit(_ r: [String: Any], tv: Bool) -> Hit? {
        guard let id = (r["id"] as? NSNumber)?.intValue else { return nil }
        let date = (r["release_date"] as? String) ?? (r["first_air_date"] as? String) ?? ""
        let y = Int(date.prefix(4)).flatMap { (1870...2100).contains($0) ? $0 : nil }
        let votes = (r["vote_count"] as? NSNumber)?.intValue ?? 0
        let avg = (r["vote_average"] as? NSNumber)?.doubleValue ?? 0
        var ids = (r["genre_ids"] as? [NSNumber])?.map(\.intValue) ?? []
        if ids.isEmpty { ids = (r["genres"] as? [[String: Any]])?.compactMap { ($0["id"] as? NSNumber)?.intValue } ?? [] }
        let name = (r[tv ? "name" : "title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return Hit(id: id,
                   poster: (r["poster_path"] as? String).map { Self.posterBase + $0 },
                   backdrop: (r["backdrop_path"] as? String).map { Self.backdropBase + $0 },
                   overview: (r["overview"] as? String).map { String($0.prefix(700)) }.flatMap { $0.isEmpty ? nil : $0 },
                   year: y, genres: Self.genres(ids, tv: tv), rating: avg > 0 && votes >= 20 ? avg : nil, name: name)
    }

    // MARK: Clean Up (Watch's paintbrush)

    /// A name as compared: lower case, accents, punctuation and a leading "The" gone, "&" as "and" ("Avengers - Age of
    /// Ultron" and "Avengers: Age of Ultron" are the same).
    static func matchKey(_ s: String) -> String {
        var k = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).replacingOccurrences(of: "&", with: "and")
        k = String(k.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return k.hasPrefix("the") ? String(k.dropFirst(3)) : k
    }

    /// The careful match for [title]: the film or show TMDB has under exactly that name in [year] (or a year either
    /// side), else the far best-known one of that name. `sure` only for those; otherwise TMDB's nearest, unsure.
    /// Asked fresh (not from the kept answers), since it's checking them.
    func careful(_ title: String, year: Int?, tv: Bool) async -> (hit: Hit, sure: Bool)? {
        guard Self.key != nil else { return nil }
        func ask(_ y: Int?) async -> [[String: Any]]? {
            var q = ["query": title]
            if tv { if let y { q["first_air_date_year"] = String(y) } } else {
                q["include_adult"] = "false"
                if let y { q["year"] = String(y) }
            }
            return (try? await get(tv ? "search/tv" : "search/movie", q))?["results"] as? [[String: Any]]
        }
        guard var list = await ask(year) else { return nil }
        if list.isEmpty, year != nil { list = await ask(nil) ?? [] }
        let want = Self.matchKey(title)
        func name(_ r: [String: Any]) -> String { (r[tv ? "name" : "title"] as? String) ?? "" }
        func original(_ r: [String: Any]) -> String { (r[tv ? "original_name" : "original_title"] as? String) ?? "" }
        func yearOf(_ r: [String: Any]) -> Int? { Int(((r["release_date"] as? String) ?? (r["first_air_date"] as? String) ?? "").prefix(4)) }
        func votes(_ r: [String: Any]) -> Int { (r["vote_count"] as? NSNumber)?.intValue ?? 0 }
        let exact = list.filter { Self.matchKey(name($0)) == want || Self.matchKey(original($0)) == want }
        var pick: [String: Any]?
        var sure = false
        if let year {
            let same = exact.filter { yearOf($0) == year }
            let near = exact.filter { yearOf($0).map { abs($0 - year) <= 1 } ?? false }
            if same.count == 1 { pick = same[0]; sure = true } else if same.isEmpty, near.count == 1 { pick = near[0]; sure = true }
        }
        if pick == nil {
            let ranked = exact.sorted { votes($0) > votes($1) }
            if exact.count == 1 {
                pick = exact[0]
                sure = year == nil
            } else if ranked.count > 1, votes(ranked[0]) >= 200, votes(ranked[0]) >= 10 * max(1, votes(ranked[1])) {
                pick = ranked[0]
                sure = true
            } else {
                pick = ranked.first ?? list.first
            }
        }
        guard let r = pick, let hit = Self.hit(r, tv: tv) else { return nil }
        return (hit, sure)
    }

    /// The film or show [id] as TMDB has it now (its name above all), kept for good.
    func official(_ id: Int, tv: Bool) async -> Hit? {
        let k = "id:\(tv ? "t" : "m"):\(id)"
        if let kept = cache.hits[k], let h = kept { return h }
        guard Self.key != nil, let j = try? await get(tv ? "tv/\(id)" : "movie/\(id)") else { return nil }
        guard let h = Self.hit(j, tv: tv) else { return nil }
        cache.hits[k] = .some(h)
        save()
        return h
    }

    /// A film collection's poster ("The Hunger Games Collection" folder), or nil.
    func collection(_ title: String) async -> Hit? {
        guard Self.key != nil, let j = try? await get("search/collection", ["query": title]) else { return nil }
        let want = Self.matchKey(title.replacingOccurrences(of: "collection", with: "", options: .caseInsensitive))
        let list = j["results"] as? [[String: Any]] ?? []
        let r = list.first { Self.matchKey((($0["name"] as? String) ?? "").replacingOccurrences(of: "collection", with: "", options: .caseInsensitive)) == want } ?? list.first
        guard let r, (r["poster_path"] as? String) != nil else { return nil }
        var h = Self.hit(r, tv: false)
        h?.name = r["name"] as? String
        return h
    }

    /// [hit] kept as the answer for [title] / [year], so the title looked up again (another read of the library)
    /// gets it, not the old match.
    func remember(_ hit: Hit, title: String, year: Int?, tv: Bool) {
        cache.hits["\(tv ? "t" : "m"):\(title.lowercased()):\(year.map(String.init) ?? "")"] = .some(hit)
        save()
    }

    /// Runtime, US age rating and the first few of the cast.
    func details(_ id: Int, tv: Bool) async -> Details? {
        let k = "\(tv ? "t" : "m"):\(id)"
        if let kept = cache.details[k] { return kept }
        guard let j = try? await get(tv ? "tv/\(id)" : "movie/\(id)",
                                     ["append_to_response": tv ? "content_ratings,aggregate_credits" : "release_dates,credits"]) else { return nil }
        var rating: String?
        if tv {
            rating = ((j["content_ratings"] as? [String: Any])?["results"] as? [[String: Any]])?
                .first { $0["iso_3166_1"] as? String == "US" }?["rating"] as? String
        } else {
            let us = ((j["release_dates"] as? [String: Any])?["results"] as? [[String: Any]])?
                .first { $0["iso_3166_1"] as? String == "US" }?["release_dates"] as? [[String: Any]] ?? []
            let theatrical = us.first { ($0["type"] as? NSNumber)?.intValue == 3 && !(($0["certification"] as? String) ?? "").isEmpty }
            rating = (theatrical ?? us.first { !(($0["certification"] as? String) ?? "").isEmpty })?["certification"] as? String
        }
        if rating == "NR" || rating?.isEmpty == true { rating = nil }
        let credits = (j[tv ? "aggregate_credits" : "credits"] as? [String: Any])?["cast"] as? [[String: Any]] ?? []
        let runtime = (j["runtime"] as? NSNumber)?.doubleValue ?? (j["episode_run_time"] as? [NSNumber])?.first?.doubleValue
        let d = Details(runtime: runtime, ageRating: rating, cast: credits.prefix(6).compactMap { $0["name"] as? String })
        cache.details[k] = d
        save()
        return d
    }

    /// A season's episodes by number: as kept, asked again behind that once it's a week old (a season still airing
    /// got no names for its later episodes, ever); asked now when nothing is kept.
    func season(_ tvID: Int, _ n: Int) async -> [Int: EpisodeMeta] {
        let k = "\(tvID):\(n)"
        if let kept = cache.seasons[k] {
            if !fresh("s|" + k), !renewing.contains(k) {
                renewing.insert(k)
                Task {
                    _ = await self.askSeason(tvID, n)
                    self.renewing.remove(k)
                }
            }
            return Self.numbered(kept)
        }
        return Self.numbered(await askSeason(tvID, n) ?? [:])
    }

    private static func numbered(_ m: [String: EpisodeMeta]) -> [Int: EpisodeMeta] {
        Dictionary(uniqueKeysWithValues: m.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    /// A season's episodes as TMDB has them now (and kept), or nil when it couldn't be asked.
    private func askSeason(_ tvID: Int, _ n: Int) async -> [String: EpisodeMeta]? {
        let k = "\(tvID):\(n)"
        guard let j = try? await get("tv/\(tvID)/season/\(n)") else { return nil }
        var out: [String: EpisodeMeta] = [:]
        for e in j["episodes"] as? [[String: Any]] ?? [] {
            guard let num = (e["episode_number"] as? NSNumber)?.intValue else { continue }
            var name = e["name"] as? String
            if let n = name, n.range(of: #"^Episode #?\d+$"#, options: .regularExpression) != nil { name = nil }
            var overview = e["overview"] as? String
            if let o = overview, o.count > 300 {
                let cut = o.prefix(300)
                overview = (cut.range(of: " ", options: .backwards).map { String(cut[..<$0.lowerBound]) } ?? String(cut)) + "…"
            }
            out[String(num)] = EpisodeMeta(name: name, overview: overview?.isEmpty == true ? nil : overview,
                                           still: (e["still_path"] as? String).map { Self.stillBase + $0 },
                                           runtime: (e["runtime"] as? NSNumber)?.doubleValue)
        }
        cache.seasons[k] = out
        stamp("s|" + k)
        save()
        return out
    }

    // MARK: Genres (TMDB's fixed lists; a show's combined ones split, as on the TV)

    private static func genres(_ ids: [Int], tv: Bool) -> [String] {
        let movie: [Int: [String]] = [28: ["Action"], 12: ["Adventure"], 16: ["Animation"], 35: ["Comedy"], 80: ["Crime"],
            99: ["Documentary"], 18: ["Drama"], 10751: ["Family"], 14: ["Fantasy"], 36: ["History"], 27: ["Horror"],
            10402: ["Music"], 9648: ["Mystery"], 10749: ["Romance"], 878: ["Sci-Fi"], 10770: ["TV Movie"], 53: ["Thriller"],
            10752: ["War"], 37: ["Western"]]
        let show: [Int: [String]] = [10759: ["Action", "Adventure"], 16: ["Animation"], 35: ["Comedy"], 80: ["Crime"],
            99: ["Documentary"], 18: ["Drama"], 10751: ["Family"], 10762: ["Kids"], 9648: ["Mystery"], 10763: ["News"],
            10764: ["Reality"], 10765: ["Sci-Fi", "Fantasy"], 10766: ["Soap"], 10767: ["Talk"], 10768: ["War", "Politics"], 37: ["Western"]]
        var out: [String] = []
        for id in ids { for g in (tv ? show : movie)[id] ?? [] where !out.contains(g) { out.append(g) } }
        return out
    }
}
