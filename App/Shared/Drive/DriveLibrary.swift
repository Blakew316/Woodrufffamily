import Foundation
import os
import SwiftUI
import WoodruffKit

/// A file saved by the app, read and decoded off the main thread as the app opens, so the first page that needs it
/// doesn't wait for it. Whoever needs it first takes it: at once when it's ready, else as soon as the read under way
/// is done. (It used to be read a second time then, on the main thread beside the first read: an Apple TV opening on
/// Movies or TV Shows held its first frame for a whole read of the library.)
final class EarlyRead<T: Decodable>: @unchecked Sendable {
    /// The read, and `take` waiting for it. A serial queue: a wait from the main thread lends the read its priority.
    private let queue = DispatchQueue(label: "com.woodruff.family.early-read", qos: .userInitiated)
    private var value: T?

    init(_ url: URL) {
        queue.async { [self] in
            value = try? JSONDecoder().decode(T.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        }
    }

    /// The decoded file (nil: no file, or not readable), once the read is done.
    func take() -> T? {
        queue.sync {
            let v = value
            value = nil
            return v
        }
    }
}

/// Saved files written off the main thread, one after another in the order asked (so an older copy never lands
/// after a newer one). `waitForWrites` holds until they're all on disk (the app going to the background).
enum DiskWriter {
    private static let queue = DispatchQueue(label: "com.woodruff.family.disk", qos: .utility)

    static func write<T: Encodable>(_ value: T, to url: URL) {
        queue.async {
            if let d = try? JSONEncoder().encode(value) { try? d.write(to: url, options: .atomic) }
        }
    }

    static func waitForWrites() { queue.sync {} }
}

/// The Watch folder in Application Support, where the library and TMDB's answers are kept.
func watchFile(_ name: String) -> URL {
    #if os(tvOS)
    // Apple TV keeps an app's files only in Caches (writing elsewhere fails): the library was never kept, so every
    // launch read the whole Drive library again.
    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Watch", isDirectory: true)
    #else
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Watch", isDirectory: true)
    #endif
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent(name)
}

/// Where Watch's titles come from: the TV (as it always has) or the app's own Google Drive library. Watch asks the
/// same questions of either and gets the same answers, so it looks and works the same; Settings → Watch picks one.
@MainActor
protocol WatchSource {
    var sourceID: String { get }
    func watchHome() async throws -> WatchHome
    func library(place: String, sort: String, unwatched: Bool, genre: String?, q: String?, offset: Int, limit: Int) async throws -> LibraryPage
    func search(_ q: String) async throws -> SearchResults
    func title(_ id: String) async throws -> TitleDetails
    func episodes(show: String, season: String) async throws -> EpisodeList
    func markWatched(_ keys: [String], _ on: Bool) async throws
    func removeContinue(key: String, title: String) async throws
    func artURL(_ s: String?, small: Bool) -> URL?
}

extension WatchSource {
    func artURL(_ s: String?) -> URL? { artURL(s, small: false) }
    func library(place: String, sort: String, unwatched: Bool, genre: String?, q: String?, offset: Int) async throws -> LibraryPage {
        try await library(place: place, sort: sort, unwatched: unwatched, genre: genre, q: q, offset: offset, limit: 60)
    }
}

extension TVClient: WatchSource {
    var sourceID: String { hub.id }
    func artURL(_ s: String?, small: Bool) -> URL? { art(s, small: small) }
}

@MainActor
enum WatchSources {
    /// "tv" (the default) or "drive", from Settings → Watch.
    static var choice: String { UserDefaults.standard.string(forKey: "watch.source") ?? "tv" }

    /// The one Watch uses now: the Drive library when it's chosen and signed in, else the TV.
    static func current(_ fleet: Fleet) -> (any WatchSource)? {
        // The picture run's sample data: the sample TV's library, never this device's own films.
        if Demo.isOn { return fleet.hubClient() }
        #if os(tvOS)
        // Apple TV plays everything itself: the Drive library (kept here, so Watch opens at once) whenever it's
        // signed in, not a TV that may be asleep.
        if GoogleDrive.signedIn { return DriveLibrary.shared }
        #endif
        if choice == "drive", GoogleDrive.signedIn { return DriveLibrary.shared }
        return fleet.hubClient()
    }

    static var usesDrive: Bool {
        if Demo.isOn { return false }
        #if os(tvOS)
        return GoogleDrive.signedIn
        #else
        return choice == "drive" && GoogleDrive.signedIn
        #endif
    }
}

/// The family's films and shows read straight from Google Drive (the "Movies" and "TV Shows" folders, as the TVs
/// read them), filled in from TMDB, and kept on this device so Watch opens at once and works with no connection.
/// Where each one was left off is kept here too.
@Observable @MainActor
final class DriveLibrary: WatchSource {
    static let shared = DriveLibrary()
    nonisolated var sourceID: String { "drive" }

    /// One film, collection or show.
    struct Entry: Codable, Hashable {
        var id: String          // its Drive file or folder
        var kind: String        // "movie", "collection" or "show"
        var name: String        // as named in Drive
        var title: String
        var year: Int?
        var poster: String?
        var backdrop: String?
        var genres: [String] = []
        var rating: Double?
        var overview: String?
        var tmdb: Int?
        var added: Double       // ms
        var file: String?       // a film's video
        /// TMDB's own name for it, shown in place of [title] once Clean Up has checked it ("Breaking" → "The Twilight
        /// Saga: Breaking Dawn - Part 2"). [title] stays what the file's name reads as: it's what's looked up.
        var label: String?

        enum CodingKeys: String, CodingKey { case id, kind, name, title, year, poster, backdrop, genres, rating, overview, tmdb, added, file, label }

        /// The name shown everywhere.
        var shown: String { label ?? title }
    }

    /// Where a title was left off ("drive:<file>" → it).
    struct Spot: Codable, Hashable {
        var title: String       // what the player showed
        var pos: Double         // ms
        var dur: Double         // ms
        var at: Double          // ms
        var next: Bool = false  // the next episode, not started
        var titleId: String?
        var kind: String?       // "movie" or "show"
        var name: String?       // the film's or show's name
        var code: String?       // "S2 E4"
        var episode: String?
        var poster: String?

        enum CodingKeys: String, CodingKey { case title, pos, dur, at, next, titleId, kind, name, code, episode, poster }
    }

    fileprivate struct Saved: Codable {
        var movies: [Entry] = []
        var shows: [Entry] = []
        var updated: Double?
        var folders: [String: [GoogleDrive.File]] = [:]
        var spots: [String: Spot] = [:]
        var watched: [String: Double] = [:]
        /// Taken off Continue Watching (ms), and ✓ taken off: shared with the TVs like the rest.
        var gone: [String: Double] = [:]
        var unwatched: [String: Double] = [:]
        /// This device's progress file in Drive's hidden app folder.
        var syncFile: String?
        var synced: Double?

        enum CodingKeys: String, CodingKey { case movies, shows, updated, folders, spots, watched, gone, unwatched, syncFile, synced }
    }

    private var saved: Saved
    private(set) var busy = false
    private(set) var error: String?
    /// Why the last sharing of progress with the family's other devices failed (`sync`); nil once it works.
    private(set) var syncProblem: String?
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var storing: Task<Void, Never>?
    @ObservationIgnored private var filling = false
    /// This device's progress changed since it was last uploaded for the TVs.
    @ObservationIgnored private var unsynced = true
    /// Progress keys from a TV that no film or show here owns (not asked about again until the library is read).
    @ObservationIgnored private var unresolved: Set<String> = []
    /// Progress keys whose video Drive said it still has, though nothing in the library owns it (asked once each time
    /// the app runs, and again each day).
    @ObservationIgnored private var inDrive: Set<String> = []
    /// Each title's names for searching and sorting, worked out once per title.
    @ObservationIgnored private var named: [String: Names] = [:]
    private struct Names { var title: String; var norm: String; var sort: String }
    private let file = watchFile("library.json")
    /// The library as read off the main thread at launch (`prewarm`).
    nonisolated private static let early = EarlyRead<Saved>(watchFile("library.json"))
    /// Starts reading the saved library in the background, ahead of Watch.
    nonisolated static func prewarm() {
        _ = early
        // Watch's rows as last shown (either library's), so Watch opens with them.
        ShelfStore.prewarm()
    }

    var titleCount: Int { saved.movies.count + saved.shows.count }
    var updated: Date? { saved.updated.map { Date(timeIntervalSince1970: $0 / 1000) } }

    private init() {
        saved = Self.early.take() ?? Saved()
    }

    /// Written a couple of seconds after the last change (the player reports every 10 seconds).
    private func store() {
        guard storing == nil else { return }
        storing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.storing = nil
            DiskWriter.write(self.saved, to: self.file)
        }
    }

    /// Written now (the player closing, the app going to the background). [wait] false only queues it (still written in
    /// order, straight away): a film's player closing, so the page it goes back to isn't held up meanwhile.
    func flush(wait: Bool = true) {
        storing?.cancel()
        storing = nil
        DiskWriter.write(saved, to: file)
        // The app leaving: on disk before this returns, as before.
        if wait { DiskWriter.waitForWrites() }
    }

    // MARK: Reading Drive

    /// Reads the folders again (at most every 10 minutes unless asked), then fills in from TMDB.
    func refresh(force: Bool = false) async {
        if let r = refreshing { await r.value; return }
        if !force, let u = saved.updated, Date().timeIntervalSince1970 * 1000 - u < 600_000, !saved.movies.isEmpty || !saved.shows.isEmpty { return }
        let t = Task { await self.read() }
        refreshing = t
        await t.value
        refreshing = nil
    }

    private func read() async {
        guard GoogleDrive.signedIn else { return }
        busy = true
        defer { busy = false }
        do {
            let moviesID = try await GoogleDrive.findFolder(["Movies", "Movie", "Films"])
            let showsID = try await GoogleDrive.findFolder(["TV Shows", "TV shows", "TV", "Shows", "Series"])
            guard moviesID != nil || showsID != nil else {
                if GoogleDrive.email == nil { await GoogleDrive.loadEmail() }
                let who = GoogleDrive.email.map { "\($0)’s Drive" } ?? "this Google Drive"
                if !GoogleDrive.canReadFiles {
                    throw GoogleDrive.Failure("Google didn’t give the app access to your Drive files. Sign Out, sign in again, and on Google’s screen tick “See and download all your Google Drive files”.")
                }
                let seen = await GoogleDrive.topFolders()
                throw GoogleDrive.Failure("No “Movies” or “TV Shows” folder in \(who)." + (seen.isEmpty
                    ? " The app can’t see any folders there: sign out and sign in again, ticking the Drive box on Google’s screen, or use the account the TVs use."
                    : " Folders it can see: \(seen.joined(separator: ", ")). If that’s the wrong account, sign out and sign in with the one the TVs use."))
            }
            var movies: [Entry] = [], shows: [Entry] = []
            previous = Dictionary((saved.movies + saved.shows).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            defer { previous = [:] }
            if let m = moviesID { movies = try await films(in: m) }
            if let s = showsID {
                let list = try await GoogleDrive.children(s).filter(\.isFolder)
                // Their names read all at once, off the main thread.
                let names = await TitleNames.parseAll(list.map(\.name), stripExtension: false)
                shows = zip(list, names).map { f, p in
                    keep(Entry(id: f.id, kind: "show", name: f.name, title: p.title, year: p.year, added: f.added))
                }
            }
            saved.movies = movies
            saved.shows = shows
            pruneFolders()
            saved.updated = Date().timeIntervalSince1970 * 1000
            error = nil
            unresolved = []
            store()
            // The posters and stories come in behind: the library shows now.
            Task { await self.fill() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The titles as before this read, by id (each title read is matched to its old self in one step, not by looking
    /// through the whole library for every one).
    @ObservationIgnored private var previous: [String: Entry] = [:]

    /// What TMDB already said about [e], kept from the last read.
    private func keep(_ e: Entry) -> Entry {
        // Looked up again when the title read from its name changed (a "Blade Runner 2049" once read as "Blade Runner").
        guard let old = previous[e.id], old.name == e.name, old.title == e.title else { return e }
        var n = e
        n.poster = old.poster; n.backdrop = old.backdrop; n.genres = old.genres; n.rating = old.rating
        n.overview = old.overview; n.tmdb = old.tmdb; n.year = e.year ?? old.year; n.label = old.label
        return n
    }

    /// The Movies folder: each video a film; each folder a film (its one video, or its biggest when that's at least
    /// twice the next) or a collection.
    private func films(in folder: String) async throws -> [Entry] {
        let list = try await GoogleDrive.children(folder)
        var out: [Entry] = []
        // Their names read all at once, off the main thread (the films' folders' too, below).
        let loose = list.filter(\.isVideo)
        let looseNames = await TitleNames.parseAll(loose.map(\.name), stripExtension: true)
        for (f, p) in zip(loose, looseNames) {
            out.append(keep(Entry(id: f.id, kind: "movie", name: f.name, title: p.title, year: p.year, added: f.added, file: f.id)))
        }
        // Each film's folder listed eight at a time (one after another, a library of a few hundred took minutes on a
        // fresh install, with Watch empty until it was done).
        let folders = list.filter(\.isFolder)
        var listed: [String: [GoogleDrive.File]] = [:]
        try await withThrowingTaskGroup(of: (String, [GoogleDrive.File]).self) { group in
            for (i, f) in folders.enumerated() {
                if i >= 8, let done = try await group.next() { listed[done.0] = done.1 }
                let id = f.id
                group.addTask {
                    let inside = try await GoogleDrive.children(id)
                    return (id, inside)
                }
            }
            for try await done in group { listed[done.0] = done.1 }
        }
        let folderNames = await TitleNames.parseAll(folders.map(\.name), stripExtension: false)
        for (f, p) in zip(folders, folderNames) {
            guard let inside = listed[f.id] else { continue }
            saved.folders[f.id] = inside
            let videos = inside.filter(\.isVideo).sorted { $0.bytes > $1.bytes }
            guard !videos.isEmpty else { continue }
            let one = videos.count == 1 || videos[0].bytes >= 2 * videos[1].bytes
            out.append(keep(Entry(id: f.id, kind: one ? "movie" : "collection", name: f.name, title: p.title, year: p.year,
                                  added: f.added, file: one ? videos[0].id : nil)))
        }
        return out
    }

    /// TMDB's poster, story, year, genres and rating for each title not looked up yet.
    /// Asked all at once (TMDB takes six at a time).
    private func fill() async {
        guard !filling else { return }
        filling = true
        defer { filling = false }
        // The newest first: they're the banner and the first rows.
        let todo = (saved.movies + saved.shows).filter { $0.tmdb == nil }.sorted { $0.added > $1.added }
        // The careful check behind every fill: the whole library once per version of it (so every device, the Apple
        // TVs too, gets the same fixes without anyone pressing anything), else just the titles new since the last.
        defer {
            let everything = UserDefaults.standard.integer(forKey: Self.cleanedKey) < Self.cleanupVersion
            let fresh = Set(todo.map(\.id))
            if everything || !fresh.isEmpty {
                Task { await self.cleanUp(only: everything ? nil : fresh) }
            }
        }
        guard !todo.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for e in todo { group.addTask { await self.lookUp(e) } }
            // Watch reads its rows again as the posters come in (every 24 answers), not ten minutes later.
            var answered = 0
            for await _ in group {
                answered += 1
                if answered % 24 == 0 { filledAt = nowMS }
            }
        }
        filledAt = nowMS
        store()
    }

    /// When TMDB's answers last came in (part of Watch home's `updated`, so Watch reads its rows again).
    @ObservationIgnored private var filledAt: Double?
    /// TMDB's answers are coming in (Watch asks again sooner meanwhile).
    var isFilling: Bool { filling }

    /// One title's answer from TMDB, kept by its id (the list may have been read again meanwhile).
    private func lookUp(_ e: Entry) async {
        guard let hit = await TMDB.shared.find(TitleNames.searchTitle(e.title), year: e.year, tv: e.kind == "show") else { return }
        func apply(_ x: inout Entry) {
            x.tmdb = hit.id; x.poster = hit.poster; x.backdrop = hit.backdrop
            x.genres = hit.genres; x.rating = hit.rating; x.overview = hit.overview
            if x.year == nil { x.year = hit.year }
        }
        if let i = saved.movies.firstIndex(where: { $0.id == e.id }) {
            apply(&saved.movies[i])
        } else if let i = saved.shows.firstIndex(where: { $0.id == e.id }) {
            apply(&saved.shows[i])
        }
    }

    // MARK: Clean Up (Watch's paintbrush)

    /// What a clean-up did.
    struct CleanupResult: Equatable {
        var checked = 0
        /// Posters found for titles that had none.
        var art = 0
        /// Titles that were matched to the wrong film or show, matched again.
        var fixed = 0
        /// Titles now shown by their real name.
        var labels = 0
        var changed: Int { art + fixed + labels }
    }

    /// Bumped when the clean-up learns something new: every device then runs it once over the whole library by itself.
    static let cleanupVersion = 1
    private static let cleanedKey = "watch.cleanupVersion"
    /// A clean-up is running, and how far it's got.
    private(set) var cleaning = false
    private(set) var cleanupDone = 0
    private(set) var cleanupTotal = 0
    /// The last one's result (for the paintbrush's summary).
    private(set) var lastCleanup: CleanupResult?

    /// Every title (or [only] those) looked at again with care: one with no poster gets TMDB's; one matched to the
    /// wrong film or show (TMDB has one by exactly its name and year) is matched again; and each is shown by TMDB's own
    /// name where the file's is that name cut short or written differently ("Breaking", "Avengers - Age of Ultron").
    /// A title whose name TMDB doesn't confirm is left as it is. Asked six at a time, as the library's fill is.
    @discardableResult
    func cleanUp(only: Set<String>? = nil) async -> CleanupResult {
        guard !cleaning, TMDB.key != nil, GoogleDrive.signedIn else { return lastCleanup ?? CleanupResult() }
        let list = (saved.movies + saved.shows).filter { only?.contains($0.id) ?? true }
        guard !list.isEmpty else { return CleanupResult() }
        cleaning = true
        cleanupDone = 0
        cleanupTotal = list.count
        defer { cleaning = false }
        var result = CleanupResult(checked: list.count)
        await withTaskGroup(of: (Bool, Bool, Bool).self) { group in
            for e in list { group.addTask { await self.cleanOne(e) } }
            for await (art, fixed, label) in group {
                cleanupDone += 1
                if art { result.art += 1 }
                if fixed { result.fixed += 1 }
                if label { result.labels += 1 }
                if cleanupDone % 24 == 0 { filledAt = nowMS }
            }
        }
        if only == nil { UserDefaults.standard.set(Self.cleanupVersion, forKey: Self.cleanedKey) }
        filledAt = nowMS
        store()
        lastCleanup = result
        return result
    }

    /// One title: (poster added, matched again, shown by its real name).
    private func cleanOne(_ e: Entry) async -> (Bool, Bool, Bool) {
        let tv = e.kind == "show"
        let query = TitleNames.searchTitle(e.title)
        var hit: TMDB.Hit?
        var art = false, fixed = false
        if e.kind == "collection" {
            if e.poster == nil, let c = await TMDB.shared.collection(query) { hit = c; art = true }
        } else if let c = await TMDB.shared.careful(query, year: e.year, tv: tv) {
            if e.tmdb == nil || e.poster == nil {
                if c.hit.poster != nil, c.sure || e.tmdb == nil { hit = c.hit; art = true }
            } else if c.sure, c.hit.id != e.tmdb {
                hit = c.hit
                fixed = true
            }
        }
        // TMDB's own name: the new match's, else the one it already has.
        var official = hit?.name
        if official == nil, e.kind != "collection", let id = e.tmdb { official = await TMDB.shared.official(id, tv: tv)?.name }
        let label = official.flatMap { Self.label(file: e.title, official: $0) }
        let relabeled = label != nil && label != e.label
        guard hit != nil || relabeled else { return (false, false, false) }
        if let h = hit, e.kind != "collection" { TMDB.shared.remember(h, title: query, year: e.year, tv: tv) }
        func apply(_ x: inout Entry) {
            if let h = hit {
                if e.kind != "collection" { x.tmdb = h.id; x.genres = h.genres.isEmpty ? x.genres : h.genres; x.rating = h.rating }
                x.poster = h.poster ?? x.poster
                x.backdrop = h.backdrop ?? x.backdrop
                x.overview = h.overview ?? x.overview
                if fixed || x.year == nil { x.year = h.year ?? x.year }
            }
            if let label { x.label = label }
        }
        if let i = saved.movies.firstIndex(where: { $0.id == e.id }) {
            apply(&saved.movies[i])
        } else if let i = saved.shows.firstIndex(where: { $0.id == e.id }) {
            apply(&saved.shows[i])
        }
        return (art, fixed, relabeled)
    }

    private static let editions = try! NSRegularExpression(pattern: #"(?i)\b(blu-?ray|4k|director'?s cut|extended( cut| edition)?|theatrical( cut)?|ultimate( cut| edition)?|unrated|remastered|imax)\b"#)

    /// TMDB's name for a title whose file says [file], or nil to keep the file's: only when the file's is TMDB's name
    /// written differently ("Avengers - Age of Ultron" for "Avengers: Age of Ultron") or cut short ("Breaking" for
    /// "The Twilight Saga: Breaking Dawn - Part 2"). An edition in the file's name stays on ("… (Blu-ray)").
    static func label(file: String, official: String) -> String? {
        let ns = file as NSString
        let tags = editions.matches(in: file, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
        let base = editions.stringByReplacingMatches(in: file, range: NSRange(location: 0, length: ns.length), withTemplate: "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " -–:"))
        let words = { (s: String) in Set(TitleNames.normalize(s).split(separator: " ").map(String.init)) }
        let same = TMDB.matchKey(base) == TMDB.matchKey(official)
        let fileWords = words(base), officialWords = words(official)
        // Cut short: a single word that is part of a much longer name ("Breaking"). Longer names that are part of
        // another ("Dragon Ball Super" in "Dragon Ball Super: Beerus") are a different title more often than not.
        let cutShort = fileWords.count == 1 && officialWords.count >= 3 && fileWords.isSubset(of: officialWords)
        guard same || cutShort else { return nil }
        let tag = tags.first.map { t -> String in
            let low = t.lowercased()
            return low.hasPrefix("blu") ? "Blu-ray" : low == "4k" ? "4K" : t.capitalized
        }
        let out = tag.map { "\(official) (\($0))" } ?? official
        return out == file ? nil : out
    }

    /// A folder's contents: as read in the last minute, else read again and kept (as kept when Drive can't be reached:
    /// offline).
    private func folder(_ id: String) async -> [GoogleDrive.File] {
        if let kept = saved.folders[id], let at = listedAt[id], Date().timeIntervalSince(at) < 60 { return kept }
        if let fresh = try? await GoogleDrive.children(id) {
            saved.folders[id] = fresh
            listedAt[id] = Date()
            store()
            return fresh
        }
        return saved.folders[id] ?? []
    }

    /// When each folder was last read from Drive since the app opened. A show's page reads its folder and its season's
    /// to read the title, then the same two again a moment later for its episodes, each one a wait for Google before
    /// the episodes showed: a folder read in the last minute answers from what was read.
    @ObservationIgnored private var listedAt: [String: Date] = [:]

    /// Drive's file [id] as it was last listed (its name and type), when it was.
    func listedFile(_ id: String) -> GoogleDrive.File? {
        for files in saved.folders.values {
            if let f = files.first(where: { $0.id == id }) { return f }
        }
        return nil
    }

    /// Drive's name and type for each of the videos [ids] the library has read (a film's file, or one listed in a
    /// film's folder, a collection or a season), in one pass: what Downloads offers (`DriveDownloads.playable`).
    func videoFiles(_ ids: Set<String>) -> [String: (name: String, mimeType: String)] {
        var out: [String: (name: String, mimeType: String)] = [:]
        guard !ids.isEmpty else { return out }
        for files in saved.folders.values {
            for f in files where ids.contains(f.id) { out[f.id] = (f.name, f.mimeType) }
        }
        // A film kept loose in Movies is its own entry, named as its file is.
        for e in saved.movies where e.file == e.id && out[e.id] == nil && ids.contains(e.id) { out[e.id] = (e.name, "") }
        return out
    }

    /// Each folder's listing kept only while it's one the library still reads: a film's folder, a collection, a show
    /// or one of its seasons. Every folder ever listed was kept for good, in the library written every minute while a
    /// film plays and waited for as the app leaves.
    private func pruneFolders() {
        var keep = Set(saved.movies.map(\.id))
        for s in saved.shows {
            keep.insert(s.id)
            for f in saved.folders[s.id] ?? [] where f.isFolder { keep.insert(f.id) }
        }
        if saved.folders.keys.contains(where: { !keep.contains($0) }) {
            saved.folders = saved.folders.filter { keep.contains($0.key) }
        }
    }

    private func entry(_ id: String) -> Entry? { saved.movies.first(where: { $0.id == id }) ?? saved.shows.first(where: { $0.id == id }) }

    /// A title's story as TMDB told it (nil until it's been looked up).
    func overview(_ id: String) -> String? { entry(id)?.overview }

    /// The picture to show while [key] starts playing: its title's backdrop, else its poster.
    func art(for key: String) -> URL? {
        let s = saved.spots[key] ?? context[key]
        let e = s?.titleId.flatMap { entry($0) }
        return artURL(e?.backdrop ?? s?.poster ?? e?.poster, small: false)
    }

    // MARK: Where things were left off

    private var nowMS: Double { Date().timeIntervalSince1970 * 1000 }

    /// The player's report while something plays here, and when it stops.
    func played(_ key: String, title: String, pos: Double, dur: Double) {
        guard key.hasPrefix("drive:") else { return }
        var s = saved.spots[key] ?? context[key] ?? Spot(title: title, pos: 0, dur: 0, at: 0)
        // The place kept for it before this report (where it was, when this is its first report here).
        let kept = saved.spots[key].map { (next: $0.next, pos: $0.pos) }
        // An up-next episode stopped in its first ten seconds is still up next, as on the Google TVs. (Opened from
        // Continue Watching and closed a few seconds in, its show left Continue Watching on every device.)
        s.next = WatchPlace.stillNext(wasNext: s.next, pos: pos)
        // A length not known this time (the player hadn't read it) keeps the one known before.
        s.pos = pos; s.at = nowMS
        if dur > 0 { s.dur = dur }
        // Played into its end, it's watched. Dragged or skipped there (to look at the ending, or a scene after the
        // credits), only once it plays on there, or is closed there (`playStopped`): marked watched on every device by
        // the one look, it kept its tick after it went back to where it was. Told when each report came, since Apple's
        // players report at every seek too: a drag through the credits isn't playing there. (`WatchPlace.Reports`,
        // with its tests.)
        let done = reports.report(key, pos: pos, dur: s.dur, kept: kept, at: ProcessInfo.processInfo.systemUptime)
        if done {
            finished(key, s)
        } else if pos > 0 {
            saved.spots[key] = s
        }
        unsynced = true
        // The whole library is written each time, and the player reports every 10 seconds: once a minute while it
        // plays (its stop writes it at once, as the app leaving does).
        if done || Date().timeIntervalSince(playWritten) >= 60 {
            playWritten = Date()
            store()
        }
    }
    /// When a play's place was last written to disk.
    @ObservationIgnored private var playWritten = Date.distantPast
    /// The last report here (`played`), and the title whose last report jumped into its end (`WatchPlace.jumped`).
    @ObservationIgnored private var reports = WatchPlace.Reports()

    /// [key] was played to its end (or close to it): watched, its place taken out on every device, and the episode
    /// after it up next.
    private func finished(_ key: String, _ s: Spot) {
        saved.spots[key] = nil
        saved.gone[key] = nowMS
        saved.watched[key] = nowMS
        saved.unwatched[key] = nil
        // The episode after it, from what's known of this one as it's taken out: started from Continue Watching,
        // its show's page may never have been opened here. Its season is listed first if it hasn't been yet (it
        // is as the episode starts: `listSeason`).
        if seasonLists.values.contains(where: { $0.contains(key) }) {
            upNext(after: key, s)
        } else if (context[key] ?? s).kind == "show" {
            let taken = s
            Task {
                await self.listSeason(of: key, place: taken)
                guard self.upNext(after: key, taken) else { return }
                self.unsynced = true
                self.store()
            }
        }
    }

    /// Plays on this device that have stopped, counted: Watch shows where each was left off as soon as one stops
    /// (Continue Watching), not on its next look a minute later. A title closed where a jump into its end took it,
    /// not moved since, is finished after all (every player says where it stopped, `report`, before this).
    /// [handedOn]: the film goes on in another player here (handed over to the app's own player or back to Apple's,
    /// or opened again in a new one), so it hasn't stopped: a title dragged into its credits there was marked watched
    /// (and synced to every device) while it still played, and the next player's first report was taken for one with
    /// nothing before it.
    private(set) var stoppedHere = 0
    func playStopped(handedOn: Bool = false) {
        if let closed = reports.stopped(handedOn: handedOn), let s = saved.spots[closed.key], s.pos == closed.pos {
            finished(closed.key, s)
            unsynced = true
            store()
        }
        stoppedHere += 1
    }

    /// Where [key] was left off as kept now (ms), when it's part way through: the newest of this device's plays and
    /// the TVs'. A page's Resume can carry an older place (read before the last play here, or the TVs' last word).
    func resumePosition(_ key: String) -> Double? {
        guard let s = saved.spots[key], !s.next, s.pos > 0, s.dur <= 0 || s.pos / s.dur < 0.95 else { return nil }
        return s.pos
    }

    /// What a play started here is part of (its show, its episode), for Continue Watching.
    @ObservationIgnored private var context: [String: Spot] = [:]

    /// The episode after [key] as the next one to watch: the next in its season, or after a season's last, the first
    /// of the season after it (`nextSeasonFirst`, which may ask Drive: added once it has, and shared then). [place]:
    /// where [key] was left off, as it was taken out (all that's known of it when its show's page wasn't opened
    /// here). True when it was added now.
    @discardableResult
    private func upNext(after key: String, _ place: Spot?) -> Bool {
        guard let s = context[key] ?? place, s.kind == "show",
              let list = seasonLists.first(where: { $0.value.contains(key) })?.value,
              let i = list.firstIndex(of: key) else { return false }
        guard i + 1 < list.count else {
            // (Nothing was added after a season's last episode, as the Google TVs add the next season's first: a show
            // watched a season at a time left Continue Watching on every device at the end of each.) Once for each:
            // every report in the credits comes here.
            guard !seasonAfter.contains(key) else { return false }
            seasonAfter.insert(key)
            Task {
                guard let first = await self.nextSeasonFirst(after: key, place), self.upNext(first) else {
                    // (Asked again with the next report: Drive may have been out of reach.)
                    self.seasonAfter.remove(key)
                    return
                }
                self.unsynced = true
                self.store()
                await self.sync()
            }
            return false
        }
        return upNext(list[i + 1])
    }
    /// The season finales whose next season's first episode has been made up next, or is being.
    @ObservationIgnored private var seasonAfter: Set<String> = []

    /// [next] as the episode to watch next, as the Google TVs keep it (`WatchPlace.afterFinish`): up next from its
    /// start, also over a place kept for it that was too early to count (opened a moment by mistake: no Next was
    /// added, and that place wasn't listed either); or, when it's part way through, its place kept and brought to the
    /// front. True when something changed.
    private func upNext(_ next: String) -> Bool {
        let had = saved.spots[next]
        switch WatchPlace.afterFinish(had: had.map { (next: $0.next, pos: $0.pos, dur: $0.dur) }) {
        case .toFront:
            saved.spots[next]?.at = nowMS
            return true
        case .upNext:
            guard var c = context[next] ?? had else { return false }
            c.pos = 0; c.dur = 0; c.at = nowMS; c.next = true
            saved.spots[next] = c
            return true
        }
    }

    /// The first episode of the season after the one [key] ends, as the Google TVs pick it: the lowest numbered season
    /// above it (`WatchPlace.nextSeason`), listed now if it hasn't been. Nil for a show whose episodes are all in its
    /// own folder (its one list holds every season), after its last season, or when its seasons can't be listed.
    /// [place]: where [key] was left off, as it was taken out.
    private func nextSeasonFirst(after key: String, _ place: Spot?) async -> String? {
        guard let s = saved.spots[key] ?? context[key] ?? place, s.kind == "show",
              let show = s.titleId.flatMap({ entry($0) }), show.kind == "show",
              let listed = seasonLists.first(where: { $0.value.contains(key) })?.key, listed != show.id else { return nil }
        let seasons = await seasons(of: show)
        // The season's number from its folder's name, else from the episode's own ("S01E10").
        let current = seasons.first(where: { $0.id == listed })?.number ?? TitleNames.episodeNumber(s.title, season: nil)?.season
        guard let i = WatchPlace.nextSeason(after: current, among: seasons.map(\.number)),
              let eps = try? await episodeList(show, season: seasons[i]) else { return nil }
        return eps.first?["key"] as? String
    }
    /// Each season's episodes in order, as last listed.
    @ObservationIgnored private var seasonLists: [String: [String]] = [:]

    /// Lists the season [key] is an episode of, as its show's page does, once since the app opened: the episode after
    /// it is then known (`upNext`, and the Apple TV's Next Episode). Asked as an episode starts playing, however it was
    /// started: from Continue Watching it plays without its show's page, so the next one was never added and the show
    /// left Continue Watching on every device. From the folder the episode is in, as kept from an earlier listing,
    /// else asked of Drive. [place]: where it was left off, once that's no longer kept (it has just ended).
    func listSeason(of key: String, place: Spot? = nil) async {
        guard key.hasPrefix("drive:"), !seasonLists.values.contains(where: { $0.contains(key) }),
              let s = saved.spots[key] ?? context[key] ?? place, s.kind == "show",
              let show = s.titleId.flatMap({ entry($0) }), show.kind == "show" else { return }
        // Asked twice at once (the player starting it, and the Apple TV's player panel): listed once.
        if let under = listing[key] { await under.value; return }
        let t = Task {
            let file = String(key.dropFirst(6))
            var folder = self.saved.folders.first(where: { $0.value.contains(where: { $0.id == file }) })?.key
            if folder == nil,
               let j = try? await GoogleDrive.get(URL(string: "\(GoogleDrive.filesBase)/\(file)?fields=parents&supportsAllDrives=true")!) {
                folder = (j["parents"] as? [String])?.first
            }
            guard let folder else { return }
            // Episodes kept straight in the show's folder are its one season ("inside").
            let id = folder == show.id ? "inside" : folder
            let season = (await self.seasons(of: show)).first(where: { $0.id == id }) ?? SeasonFolder(id: id, name: "", number: nil)
            _ = try? await self.episodeList(show, season: season)
        }
        listing[key] = t
        await t.value
        listing[key] = nil
    }
    /// The seasons being listed for `listSeason`, by the episode asked about.
    @ObservationIgnored private var listing: [String: Task<Void, Never>] = [:]

    private func progress(_ key: String) -> (pos: Double, dur: Double) {
        let s = saved.spots[key]
        return (s?.pos ?? 0, s?.dur ?? 0)
    }

    func markWatched(_ keys: [String], _ on: Bool) async throws {
        for k in keys {
            if on {
                saved.watched[k] = nowMS; saved.unwatched[k] = nil
                if saved.spots[k] != nil { saved.spots[k] = nil; saved.gone[k] = nowMS }
            } else {
                saved.watched[k] = nil; saved.unwatched[k] = nowMS
            }
        }
        unsynced = true
        store()
        Task { await sync() }
    }

    func removeContinue(key: String, title: String) async throws {
        // A show's place goes with all of its show's (its next episode's too); a film's only its own, also one in a
        // collection, whose films all have the collection as their title (taking one out took the others' places too).
        let show = saved.spots[key].flatMap { inShow($0) ? $0.titleId : nil }
        for (k, s) in saved.spots where k == key || (show != nil && s.titleId == show) { saved.spots[k] = nil; saved.gone[k] = nowMS }
        unsynced = true
        store()
        Task { await sync() }
    }

    /// Whether [s] is a place in a show (an episode), not a film's, nor one of a collection's films.
    private func inShow(_ s: Spot) -> Bool {
        s.kind == "show" || s.titleId.flatMap({ entry($0) })?.kind == "show"
    }

    // MARK: Answers in Watch's shapes (the TV's JSON)

    /// Written out and decoded off the main thread: a page of the library is a hundred titles and more, and the Apple
    /// TV reads the whole library this way as Watch opens and after each film. (Only the decoding was: each page was
    /// still written out as JSON on the main thread, a few milliseconds a page as Watch came back from a film.)
    private func decode<T: Decodable & Sendable>(_ v: Any) async throws -> T {
        let shaped = ShapedAnswer(value: v)
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: shaped.value))
        }.value
    }

    /// An answer as built here in the TV's JSON shape (dictionaries, arrays, strings and numbers, not changed once
    /// made), handed over to be written out and decoded off the main thread.
    private struct ShapedAnswer: @unchecked Sendable {
        let value: Any
    }

    private func duration(_ ms: Double) -> String {
        let m = Int(ms / 60_000)
        return m >= 60 ? "\(m / 60)h \(String(format: "%02d", m % 60))m" : "\(max(1, m))m"
    }

    /// A film's Play: from where it was left off (unless nearly done).
    /// Part watched: in Continue Watching, and Resume with Start Over on its title's page. One rule for both (a spot
    /// whose length isn't known yet counts: Continue Watching showed it while its page offered only Play).
    private func resumable(_ pos: Double, _ dur: Double) -> Bool { WatchPlace.resumable(pos: pos, dur: dur) }

    private func filmPlay(_ e: Entry) -> [String: Any]? {
        guard let f = e.file else { return nil }
        let key = "drive:\(f)"
        context[key] = Spot(title: e.shown, pos: 0, dur: 0, at: 0, titleId: e.id, kind: "movie", name: e.shown, poster: e.poster)
        let (pos, dur) = progress(key)
        let resume = resumable(pos, dur)
        var p: [String: Any] = ["key": key, "title": e.shown, "position": resume ? pos : 0,
                                "label": resume ? "Resume from \(duration(pos))" : "Play", "resume": true]
        if dur > 0 { p["duration"] = dur }
        return p
    }

    private func titleJSON(_ e: Entry) -> [String: Any] {
        var t: [String: Any] = ["id": e.id, "kind": e.kind == "show" ? "show" : "movie", "title": e.shown, "genres": e.genres, "added": e.added]
        if let y = e.year { t["year"] = y }
        if let p = e.poster { t["poster"] = p }
        if let b = e.backdrop { t["backdrop"] = b }
        if let r = e.rating { t["rating"] = r }
        if e.kind != "show" {
            t["watched"] = e.file.map { saved.watched["drive:\($0)"] != nil } ?? false
            if let p = filmPlay(e) { t["play"] = p }
        } else if let go = showResume(e.id), let p = continuePlay(go.key, go.spot) {
            t["play"] = p
        }
        return t
    }

    /// The newest spot in [show] to go on with: by the same rule as Continue Watching's (`resumable`). Its own rule
    /// (2% to 97% of a known length) left the page's Play at the first episode while Continue Watching said Resume.
    private func showResume(_ show: String) -> (key: String, spot: Spot)? {
        saved.spots.filter { $0.value.titleId == show && ($0.value.next || resumable($0.value.pos, $0.value.dur)) }
            .max { $0.value.at < $1.value.at }.map { ($0.key, $0.value) }
    }

    private func continuePlay(_ key: String, _ s: Spot) -> [String: Any]? {
        var p: [String: Any] = ["key": key, "title": s.title, "position": s.next ? 0 : s.pos, "resume": true]
        if s.dur > 0 { p["duration"] = s.dur }
        if s.kind == "show" {
            p["label"] = s.next ? (s.code.map { "Play \($0)" } ?? "Play Next Episode") : (s.code.map { "Resume \($0)" } ?? "Resume")
        } else {
            p["label"] = s.pos > 10_000 ? "Resume from \(duration(s.pos))" : "Play"
        }
        return p
    }

    // MARK: Places with nothing behind them

    /// The videos the library has now: each film's own, and every one in a collection's folder.
    private func libraryVideos() -> Set<String> {
        var out = Set(saved.movies.compactMap { $0.file })
        for e in saved.movies where e.kind == "collection" {
            for f in saved.folders[e.id] ?? [] { out.insert(f.id) }
        }
        return out
    }

    /// Whether the library has what [key] is a place in: one of its videos, or an episode of one of its shows.
    /// A place kept for anything else (a film since taken out of Drive, a copy a TV played from outside the library)
    /// has nothing behind it here, and isn't listed.
    private func owned(_ key: String, _ s: Spot, videos: Set<String>) -> Bool {
        let file = String(key.dropFirst("drive:".count))
        if videos.contains(file) { return true }
        guard let t = s.titleId, t != file, let e = entry(t) else { return false }
        return e.kind == "show"
    }

    /// Takes out, for every device (the TVs too), each place kept for a video Google Drive no longer has: deleted, or
    /// in its Bin. Drive is asked about the file itself, because the library not listing it isn't proof. The places
    /// the library doesn't own are asked about each time the app runs; every other one once a day (an episode deleted
    /// from a show that's still here). True when something was taken out.
    private func dropLost() async -> Bool {
        guard !saved.movies.isEmpty || !saved.shows.isEmpty else { return false }
        // Not with a sign-in that wasn't allowed to read Drive's files (its box left unticked on Google's screen): Drive
        // says "not found" for every one of them then, and every place was taken out, here and on the TVs.
        guard GoogleDrive.canReadFiles else { return false }
        let now = Date().timeIntervalSince1970
        let all = now - UserDefaults.standard.double(forKey: "watch.placesChecked") > 86_400
        if all {
            inDrive = []
            // Whatever Drive answers, not all of them again for a day (while Drive is busy, least of all).
            UserDefaults.standard.set(now, forKey: "watch.placesChecked")
        }
        let videos = libraryVideos()
        let ask: [(String, Double)] = saved.spots
            .filter { !inDrive.contains($0.key) && (all || !owned($0.key, $0.value, videos: videos)) }
            .map { ($0.key, $0.value.at) }
        guard !ask.isEmpty else { return false }
        var answers: [(String, Double, Bool?)] = []
        await withTaskGroup(of: (String, Double, Bool?).self) { group in
            for (i, a) in ask.enumerated() {
                if i >= 6, let done = await group.next() { answers.append(done) }
                let key = a.0, at = a.1
                group.addTask { (key, at, await GoogleDrive.has(String(key.dropFirst("drive:".count)))) }
            }
            for await done in group { answers.append(done) }
        }
        var taken: [String] = []
        for (key, at, has) in answers {
            guard let has else { continue }     // Drive couldn't be asked: next time
            if has { inDrive.insert(key); continue }
            // Still the place that was asked about (nothing has played it since).
            guard let spot = saved.spots[key], spot.at == at else { continue }
            saved.spots[key] = nil
            saved.gone[key] = nowMS
            taken.append(spot.name ?? spot.title)
        }
        guard !taken.isEmpty else { return false }
        Diagnostics.shared.notePlayback("Continue Watching: took out \(taken.joined(separator: ", ")), no longer in Google Drive")
        unsynced = true
        store()
        return true
    }

    private func continueItems() -> [[String: Any]] {
        var seen = Set<String>()
        var out: [[String: Any]] = []
        // Only places in something the library has now. (A film taken out of the library stayed in Continue Watching
        // under the name it was played by, "Odyssey", with nothing behind it.)
        let videos = libraryVideos()
        let live = saved.spots.filter { ($0.value.next || resumable($0.value.pos, $0.value.dur)) && owned($0.key, $0.value, videos: videos) }
        for (key, s) in live.sorted(by: { $0.value.at > $1.value.at }) {
            // One place per show (its newest); each film its own, also each of a collection's (they share its title).
            let group = inShow(s) ? (s.titleId ?? key) : key
            guard seen.insert(group).inserted, let play = continuePlay(key, s) else { continue }
            var c: [String: Any] = ["key": key, "playTitle": s.title, "kind": s.kind ?? "movie", "name": s.name ?? s.title,
                                    "position": s.next ? 0 : s.pos, "duration": s.dur, "upNext": s.next, "drive": true, "play": play]
            if let t = s.titleId { c["titleId"] = t }
            if let v = s.code { c["code"] = v }
            if let v = s.episode { c["episode"] = v }
            if let v = s.poster ?? s.titleId.flatMap({ entry($0)?.poster }) { c["poster"] = v }
            if s.kind != "show", s.pos > 10_000 {
                var r = play; r["position"] = 0; r["label"] = "Start Over"; r["resume"] = nil
                c["restart"] = r
            }
            out.append(c)
            if out.count == 20 { break }
        }
        return out
    }

    // MARK: WatchSource

    func watchHome() async throws -> WatchHome {
        guard GoogleDrive.signedIn else { return try await decode(["state": "notSignedIn"]) }
        if saved.movies.isEmpty && saved.shows.isEmpty {
            await refresh(force: true)
        } else {
            Task { await refresh() }
        }
        // The TVs' progress (and this device's to them), every couple of minutes while Watch is open, shared behind this
        // answer: Watch reads Continue Watching again as soon as what the other devices have comes in (`syncedChanges`).
        // (It was waited for, up to three seconds, with nothing on the page meanwhile.)
        if nowMS - (saved.synced ?? 0) > 120_000 { Task { await sync() } }
        if saved.movies.isEmpty && saved.shows.isEmpty {
            if let e = error { throw GoogleDrive.Failure(e) }
            return try await decode(["state": busy ? "loading" : "empty"])
        }
        // Only Continue Watching: Watch reads the banner and rows from the library a section at a time.
        let home: [String: Any] = ["state": "ready", "tv": "Google Drive", "updated": max(saved.updated ?? 0, filledAt ?? 0),
                                   "continue": continueItems()]
        return try await decode(home)
    }

    func library(place: String, sort: String, unwatched: Bool, genre: String?, q: String?, offset: Int, limit: Int) async throws -> LibraryPage {
        // Every title's names first (the first read of a section after the app opens works them out off the main thread).
        await nameAll(place == "shows" ? saved.shows : saved.movies)
        var list = place == "shows" ? saved.shows : saved.movies
        if unwatched {
            var started = Set(saved.spots.values.compactMap(\.titleId))
            // A show with a ✓ on an episode is started too, as the TVs count it (its place leaves Continue Watching as
            // an episode ends or is marked watched): from its folder and its seasons', as last listed here.
            if place == "shows", !saved.watched.isEmpty {
                let folders = saved.folders, marks = saved.watched
                for s in saved.shows where !started.contains(s.id) {
                    for f in folders[s.id] ?? [] {
                        let ticked = f.isFolder
                            ? (folders[f.id] ?? []).contains(where: { marks["drive:\($0.id)"] != nil && $0.isVideo })
                            : marks["drive:\(f.id)"] != nil && f.isVideo
                        if ticked { started.insert(s.id); break }
                    }
                }
            }
            list = list.filter { e in
                if e.kind == "show" { return !started.contains(e.id) }
                guard let f = e.file else { return true }
                return saved.watched["drive:\(f)"] == nil
            }
        }
        if let g = genre, !g.isEmpty { list = list.filter { $0.genres.contains(g) } }
        if let q, !q.trimmingCharacters(in: .whitespaces).isEmpty { list = list.filter { matches($0, q) } }
        let key = sortKeys(list)
        func az(_ a: Entry, _ b: Entry) -> Bool { key[a.id, default: ""] < key[b.id, default: ""] }
        switch sort {
        case "recent": list.sort { $0.added != $1.added ? $0.added > $1.added : az($0, $1) }
        // Newest is by the year it came out, as the TVs sort it ("recent" is when it was added).
        case "year", "newest": list.sort { ($0.year ?? 0) != ($1.year ?? 0) ? ($0.year ?? 0) > ($1.year ?? 0) : az($0, $1) }
        case "rated": list.sort { ($0.rating ?? -1) != ($1.rating ?? -1) ? ($0.rating ?? -1) > ($1.rating ?? -1) : az($0, $1) }
        default: list.sort(by: az)
        }
        var counts: [String: Int] = [:]
        for e in (place == "shows" ? saved.shows : saved.movies) { for g in e.genres { counts[g, default: 0] += 1 } }
        let genres = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        let page = list.dropFirst(offset).prefix(max(1, min(120, limit)))
        return try await decode(["state": "ready", "count": list.count, "offset": offset, "items": page.map(titleJSON),
                           "genres": genres, "rated": saved.movies.contains { $0.rating != nil } || saved.shows.contains { $0.rating != nil }] as [String: Any])
    }

    /// A title's names for searching and sorting, worked out again only when its title changes.
    private func names(_ e: Entry) -> Names {
        if let n = named[e.id], n.title == e.shown { return n }
        let n = Names(title: e.shown, norm: TitleNames.normalize(e.shown), sort: TitleNames.sortKey(e.shown))
        named[e.id] = n
        return n
    }

    /// The names of the titles in [list] that haven't been worked out yet (on the first read after the app opens, every
    /// one of them), worked out off the main thread: each is a few string foldings, and a section's few hundred held
    /// the main thread for several milliseconds just as Watch first showed its rows.
    private func nameAll(_ list: [Entry]) async {
        let missing = list.compactMap { e -> (id: String, title: String)? in named[e.id]?.title == e.shown ? nil : (e.id, e.shown) }
        guard !missing.isEmpty else { return }
        let made = await Task.detached(priority: .userInitiated) {
            missing.map { m in (id: m.id, names: Names(title: m.title, norm: TitleNames.normalize(m.title), sort: TitleNames.sortKey(m.title))) }
        }.value
        for m in made { named[m.id] = m.names }
    }

    /// Each title's sort key, by id, for sorting [list].
    private func sortKeys(_ list: [Entry]) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(list.count)
        for e in list { out[e.id] = names(e).sort }
        return out
    }

    private func matches(_ e: Entry, _ q: String) -> Bool {
        matches(e, words: TitleNames.normalize(q).split(separator: " "))
    }

    private func matches(_ e: Entry, words: [Substring]) -> Bool {
        let t = names(e).norm
        return words.allSatisfy { w in t.contains(w) || (w.count == 4 && Int(w) == e.year) }
    }

    func search(_ q: String) async throws -> SearchResults {
        await nameAll(saved.movies)
        await nameAll(saved.shows)
        let words = TitleNames.normalize(String(q.prefix(60)))
        let each = TitleNames.normalize(q).split(separator: " ")
        // Nothing to look for (a space, a dash): nothing found, as the TVs answer. (Every title matched none of no
        // words, and the whole library came back as the results.)
        if each.isEmpty {
            return try await decode(["state": "ready", "q": q, "first": "movies", "movies": [Any](), "shows": [Any]()] as [String: Any])
        }
        func rank(_ e: Entry) -> Int {
            let n = names(e)
            if n.norm.hasPrefix(words) || n.sort.hasPrefix(words) { return 1 }
            if n.norm.split(separator: " ").contains(where: { $0.hasPrefix(words) }) { return 2 }
            return 3
        }
        func found(_ l: [Entry]) -> [Entry] {
            let hits = l.filter { matches($0, words: each) }
            var ranks: [String: Int] = [:]
            for e in hits { ranks[e.id] = rank(e) }
            let key = sortKeys(hits)
            return hits.sorted {
                let a = ranks[$0.id, default: 3], b = ranks[$1.id, default: 3]
                if a != b { return a < b }
                if ($0.rating ?? 0) != ($1.rating ?? 0) { return ($0.rating ?? 0) > ($1.rating ?? 0) }
                return key[$0.id, default: ""] < key[$1.id, default: ""]
            }.prefix(100).map { $0 }
        }
        let m = found(saved.movies), s = found(saved.shows)
        let first = (s.first.map(rank) ?? 9) < (m.first.map(rank) ?? 9) ? "shows" : "movies"
        return try await decode(["state": "ready", "q": q, "first": first, "movies": m.map(titleJSON), "shows": s.map(titleJSON)] as [String: Any])
    }

    func title(_ id: String) async throws -> TitleDetails {
        guard let e = entry(id) else { throw GoogleDrive.Failure("That title isn’t in the Drive library any more.") }
        var t = titleJSON(e)
        t["kind"] = e.kind
        t.removeValue(forKey: "play")
        if let o = e.overview { t["overview"] = o }
        if let tm = e.tmdb, let d = await TMDB.shared.details(tm, tv: e.kind == "show") {
            if e.kind != "show", let r = d.runtime { t["runtime"] = r }
            if let a = d.ageRating { t["ageRating"] = a }
            t["cast"] = Array(d.cast.prefix(4))
        }
        switch e.kind {
        case "movie":
            if let p = filmPlay(e) {
                t["play"] = p
                if let pos = p["position"] as? Double, pos > 0 {
                    var r = p; r["position"] = 0; r["label"] = "Start Over"; r["resume"] = nil
                    t["restart"] = r
                }
                t["watchKey"] = p["key"]
            }
            t["watched"] = e.file.map { saved.watched["drive:\($0)"] != nil } ?? false
        case "collection":
            let videos = (await folder(e.id)).filter(\.isVideo).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            t["films"] = videos.map { v -> [String: Any] in
                let key = "drive:\(v.id)", p = TitleNames.parse(v.name, stripExtension: true)
                context[key] = Spot(title: p.title, pos: 0, dur: 0, at: 0, titleId: e.id, kind: "movie", name: p.title, poster: e.poster)
                let (pos, dur) = progress(key)
                return ["key": key, "playTitle": p.title, "name": p.title, "special": false, "position": pos, "duration": dur,
                        "watched": saved.watched[key] != nil, "upNext": false, "new": false]
            }
        default:
            let seasons = await seasons(of: e)
            t["seasons"] = seasons.map { ["id": $0.id, "name": $0.name] }
            let go = showResume(e.id)
            // The season to open: the one being watched, else the first numbered one.
            var index = seasons.firstIndex { s in go.map { g in seasonLists[s.id]?.contains(g.key) == true } ?? false }
            if index == nil { index = seasons.firstIndex { ($0.number ?? 1) >= 1 } }
            t["season"] = index ?? 0
            if let go, let p = continuePlay(go.key, go.spot) {
                t["play"] = p
                t["playName"] = [go.spot.code, go.spot.episode].compactMap { $0 }.joined(separator: " · ")
            } else if let s = seasons[safe: index ?? 0] {
                let eps = try await episodeList(e, season: s)
                if let first = eps.first, let key = first["key"] as? String {
                    let code = first["code"] as? String
                    let title: Any = first["playTitle"] ?? e.shown
                    t["play"] = ["key": key, "title": title, "position": 0,
                                 "label": code.map { "Play \($0)" } ?? "Play First Episode", "resume": true] as [String: Any]
                }
            }
        }
        return try await decode(t)
    }

    private struct SeasonFolder { var id: String; var name: String; var number: Int? }

    private func seasons(of show: Entry) async -> [SeasonFolder] {
        let inside = await folder(show.id)
        let folders = inside.filter(\.isFolder)
        if folders.isEmpty { return inside.contains(where: \.isVideo) ? [SeasonFolder(id: "inside", name: "Episodes", number: nil)] : [] }
        return folders.map { SeasonFolder(id: $0.id, name: $0.name, number: TitleNames.seasonNumber($0.name)) }
    }

    func episodes(show: String, season: String) async throws -> EpisodeList {
        guard let e = entry(show) else { throw GoogleDrive.Failure("That show isn’t in the Drive library any more.") }
        let s = (await seasons(of: e)).first { $0.id == season } ?? SeasonFolder(id: season, name: "", number: nil)
        return try await decode(["state": "ready", "episodes": try await episodeList(e, season: s)] as [String: Any])
    }

    private func episodeList(_ show: Entry, season: SeasonFolder) async throws -> [[String: Any]] {
        let files = (await folder(season.id == "inside" ? show.id : season.id)).filter(\.isVideo)
        struct Ep { var file: GoogleDrive.File; var season: Int?; var number: Int? }
        var eps = files.map { f -> Ep in
            let n = TitleNames.episodeNumber(f.name, season: season.number)
            return Ep(file: f, season: n?.season ?? season.number, number: n?.number)
        }
        // By season, then episode: a show whose files are all in its own folder (or a "Complete Series" folder) holds
        // more than one season, and sorted by episode alone it read S1E1, S2E1, S3E1, S1E2…, and finishing S1E1 put
        // S2E1 in Continue Watching on every device.
        eps.sort { a, b in
            let sa = a.season ?? Int.max, sb = b.season ?? Int.max
            if sa != sb { return sa < sb }
            switch (a.number, b.number) {
            case let (x?, y?): return x != y ? x < y : a.file.name.localizedStandardCompare(b.file.name) == .orderedAscending
            case (_?, nil): return true
            case (nil, _?): return false
            default: return a.file.name.localizedStandardCompare(b.file.name) == .orderedAscending
            }
        }
        // Each season's names and pictures from TMDB, looked up by season and number (one season's were given to every
        // season's episode of the same number).
        var meta: [Int: [Int: TMDB.EpisodeMeta]] = [:]
        if let tm = show.tmdb {
            var wanted = Set(eps.compactMap(\.season))
            if wanted.isEmpty, let n = season.number { wanted.insert(n) }
            for n in wanted.sorted().prefix(30) { meta[n] = await TMDB.shared.season(tm, n) }
        }
        let listKey = season.id == "inside" ? show.id : season.id
        seasonLists[listKey] = eps.map { "drive:\($0.file.id)" }
        let now = nowMS
        return eps.map { ep in
            let key = "drive:\(ep.file.id)"
            let m = ep.number.flatMap { n in (ep.season ?? season.number).flatMap { meta[$0]?[n] } }
            let code = ep.number.map { n in ep.season.map { "S\($0) E\(n)" } ?? "E\(n)" }
            let name = m?.name ?? TitleNames.nameAfterCode(ep.file.name) ?? ep.number.map { "Episode \($0)" } ?? (ep.file.name as NSString).deletingPathExtension
            let playTitle: String = {
                guard let s = ep.season, let n = ep.number else { return (ep.file.name as NSString).deletingPathExtension }
                return String(format: "%@ S%02dE%02d %@", show.shown, s, n, m?.name ?? "").trimmingCharacters(in: .whitespaces)
            }()
            context[key] = Spot(title: playTitle, pos: 0, dur: 0, at: 0, titleId: show.id, kind: "show", name: show.shown,
                                code: code, episode: name, poster: show.poster)
            let spot = saved.spots[key]
            let watched = saved.watched[key] != nil
            var d: [String: Any] = ["key": key, "playTitle": playTitle, "name": name, "special": ep.season == 0,
                                    "position": spot?.next == true ? 0 : (spot?.pos ?? 0), "duration": spot?.dur ?? 0,
                                    "watched": watched, "upNext": spot?.next ?? false,
                                    "new": !watched && ep.file.added > 0 && now - ep.file.added < 30 * 86_400_000 && (spot?.pos ?? 0) == 0]
            if let c = code { d["code"] = c }
            if let n = ep.number { d["number"] = n }
            if let o = m?.overview { d["overview"] = o }
            if let s = m?.still { d["still"] = s }
            if let r = m?.runtime { d["runtime"] = r }
            return d
        }
    }

    /// A few other films' files than [id], from across the library (to see whether Google refuses only one file or
    /// all of them).
    func otherFiles(than id: String) -> [(id: String, title: String)] {
        var all: [(id: String, title: String)] = []
        for e in saved.movies {
            if let file = e.file, file != id { all.append((file, e.shown)) }
        }
        guard all.count > 3 else { return all }
        return [all[0], all[all.count / 2], all[all.count - 1]]
    }

    #if os(macOS)
    /// Every film's file, for `FilmCheck`.
    func films() -> [(id: String, title: String)] {
        var all: [(id: String, title: String)] = []
        for e in saved.movies {
            if let file = e.file { all.append((id: file, title: e.shown)) }
        }
        return all
    }

    /// Films with [text] in the title (any case), a title that is exactly [text] first. For `FilmCheck`.
    func films(named text: String) -> [(id: String, title: String)] {
        let want = text.lowercased()
        var all: [(id: String, title: String)] = []
        for e in saved.movies {
            guard let file = e.file, e.title.lowercased().contains(want) else { continue }
            if e.title.lowercased() == want { all.insert((id: file, title: e.title), at: 0) } else { all.append((id: file, title: e.title)) }
        }
        return all
    }
    #endif

    /// The app's own copies of films are looked through once each launch (`GoogleDrive.removeOldCopies`).
    @ObservationIgnored private var copiesLookedAt = false

    /// Once each launch, for the Macs' log: which Google account this app reads Drive as, and whether the films are
    /// that account's own. Google only sends an account so much of someone else's file in a day; the account that
    /// owns it meets no such limit.
    private func noteAccount() async {
        if GoogleDrive.email == nil { await GoogleDrive.loadEmail() }
        guard let file = saved.movies.first(where: { $0.file != nil })?.file,
              let whose = await GoogleDrive.ownership(of: file) else { return }
        let me = GoogleDrive.email ?? "an account Google didn’t name"
        let films = whose.mine ? "the films are its own" : "the films are in \(whose.owner.map { "\($0)’s" } ?? "another account’s") Drive"
        Diagnostics.shared.notePlayback("Google Drive is read as \(me); \(films)")
    }

    nonisolated func artURL(_ s: String?, small: Bool) -> URL? {
        guard var s, s.hasPrefix("http") else { return nil }
        if small { s = s.replacingOccurrences(of: "/t/p/w1280/", with: "/t/p/w300/") }
        return URL(string: s)
    }

    // MARK: Sharing progress with the TVs (their FamilySync files in Drive's hidden app folder)

    /// The share under way, if one is.
    @ObservationIgnored private var sharing: Task<Void, Never>?

    /// Shares with the family's other devices that brought something new here (a place, something taken off Continue
    /// Watching, a ✓ put on or taken off), counted: Watch reads Continue Watching again as each one lands. The share as
    /// the app comes back on screen runs behind Watch, and nothing told it, so the row stayed as it was until its next
    /// look a minute later.
    private(set) var syncedChanges = 0

    /// The other devices' files as last merged here since the app opened (their id → Drive's modifiedTime), as the TVs
    /// keep theirs: one that hasn't changed since isn't downloaded again. (Every device's whole file was, every few
    /// minutes, on every device.)
    @ObservationIgnored private var seen: [String: String] = [:]
    /// The ✓s and ✓s taken off in each of those files, by its id: what another device still holds (`trimMarks`).
    @ObservationIgnored private var othersMarks: [String: Set<String>] = [:]

    /// Another device's file not changed in this long is left out (an old install, a TV long gone), as the TVs leave it
    /// out, so every device goes by the same files. Its old places came back into Continue Watching once their removals
    /// were no longer among the newest kept.
    private static let staleAfter: TimeInterval = 60 * 86_400
    /// The ✓s kept, newest first, as the TVs keep theirs: 4000, and 2000 taken off (`trimMarks`).
    private static let keptMarks = 4000
    private static let keptUnmarks = 2000

    /// Drive's modifiedTime ("2026-11-17T02:18:04.123Z") as a date; nil when it can't be read.
    private static func driveTime(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// The ✓s and ✓s taken off in a device's file (Drive videos' only, as they're merged).
    private static func markKeys(_ file: [String: Any]) -> Set<String> {
        var out = Set<String>()
        for part in ["watched", "unwatched"] {
            for k in (file[part] as? [String: Any] ?? [:]).keys where k.hasPrefix("drive:") { out.insert(k) }
        }
        return out
    }

    /// Why a device's file couldn't be read. (Google's daily limit is worded for a film.)
    private static func unreadWhy(_ error: Error) -> String {
        let m = error.localizedDescription
        return m == GoogleDrive.thisFilmRefused ? "Google Drive won’t send them right now (its daily limit)." : m
    }

    /// The ✓s kept to as many as the TVs keep (the newest `keptMarks`, and `keptUnmarks` taken off), so the files stop
    /// growing: only when that drops no mark another device's file still holds ([held]; nil while not every one has been
    /// read since the app opened). One another device holds is still needed there, and came back with its next file.
    /// Otherwise they're all left as they are. True when some were dropped.
    private func trimMarks(heldElsewhere held: Set<String>?) -> Bool {
        func overflow(_ marks: [String: Double], _ keep: Int) -> [String] {
            guard marks.count > keep else { return [] }
            return marks.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.dropFirst(keep).map(\.key)
        }
        let marks = overflow(saved.watched, Self.keptMarks)
        let unmarks = overflow(saved.unwatched, Self.keptUnmarks)
        guard !marks.isEmpty || !unmarks.isEmpty, let held,
              !marks.contains(where: held.contains), !unmarks.contains(where: held.contains) else { return false }
        for k in marks { saved.watched[k] = nil }
        for k in unmarks { saved.unwatched[k] = nil }
        unsynced = true
        return true
    }

    /// Reads every TV's progress file, merges them in (per title the newest wins; a removal at least as new as the
    /// progress takes it away), then writes this device's file for the TVs to read. One at a time: asked while one is
    /// under way (Watch opening as the app came back on screen and started one), that one is waited for, as what the
    /// others have comes with it. (It was given up on at once, and Watch showed the old row.) Then once more only when
    /// something changed here meanwhile that it didn't send (a film's place as it stopped).
    func sync() async {
        guard GoogleDrive.signedIn else { return }
        if let running = sharing {
            await running.value
            guard unsynced else { return }
            // Another caller waiting with this one has started that already.
            if let next = sharing { await next.value; return }
        }
        // Let go of at its own end, before anyone waiting for it goes on (so one of them can start the next).
        let t = Task { [weak self] in
            await self?.share()
            self?.sharing = nil
        }
        sharing = t
        await t.value
    }

    private func share() async {
        do {
            // Every device's file, newest first, page after page: only the first hundred, in no set order, were read,
            // and a device whose file wasn't among them was never heard from.
            var files: [(id: String, name: String, modified: String)] = []
            var pageToken: String?
            for _ in 0..<10 {
                let list = try await GoogleDrive.get(appDataList(pageToken))
                files += (list["files"] as? [[String: Any]] ?? []).compactMap { f -> (id: String, name: String, modified: String)? in
                    guard let id = f["id"] as? String, let name = f["name"] as? String else { return nil }
                    return (id, name, f["modifiedTime"] as? String ?? "")
                }
                pageToken = list["nextPageToken"] as? String
                if pageToken == nil { break }
            }
            let mine = "woodruff-app-\(deviceID).json"
            if saved.syncFile == nil { saved.syncFile = files.first { $0.name == mine }?.id }
            // The library here started afresh (or signed in again): nothing of the others' is here, so every file is read.
            let first = saved.synced == nil
            if first { seen = [:]; othersMarks = [:] }
            var others: [[String: Any]] = []
            // Files that couldn't be read (Google refusing them, a timeout): counted, said, and read again with the next
            // share. Each was skipped without a word, and the rows quietly stopped matching that device's.
            var unread = 0
            var why: String?
            var ownUnread = false
            // The other devices' files that count: changed in the last 60 days.
            var live: Set<String> = []
            let staleBefore = Date().addingTimeInterval(-Self.staleAfter)
            for f in files where f.name.hasPrefix("woodruff-") && f.name.hasSuffix(".json") {
                let own = f.name == mine
                if own {
                    // This device's own file too, the first time after the library here was started afresh (on Apple TV
                    // it's kept where tvOS may clear it): its places and watched marks were otherwise lost, and its copy
                    // in Drive written over with only the others'.
                    guard first else { continue }
                } else {
                    if let at = Self.driveTime(f.modified), at < staleBefore { continue }
                    live.insert(f.id)
                    // Not changed since it was last merged: nothing new in it.
                    if !f.modified.isEmpty, seen[f.id] == f.modified { continue }
                }
                do {
                    let j = try await download(f.id)
                    others.append(j)
                    if !own {
                        seen[f.id] = f.modified
                        othersMarks[f.id] = Self.markKeys(j)
                    }
                } catch {
                    unread += 1
                    if why == nil { why = Self.unreadWhy(error) }
                    if own { ownUnread = true }
                }
            }
            // Files no longer there, or left out now: forgotten.
            seen = seen.filter { live.contains($0.key) }
            othersMarks = othersMarks.filter { live.contains($0.key) }
            // Something new from the others: Watch shows it now, not after this device's own file has gone up.
            var news = merge(others)
            // What the other devices' files hold, once every one of them has been read since the app opened.
            var held: Set<String>?
            if live.allSatisfy({ othersMarks[$0] != nil }) {
                held = othersMarks.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            }
            if trimMarks(heldElsewhere: held) { news = true }
            if news { syncedChanges += 1 }
            // Uploaded only when something here changed (or there's no file yet). Never over this device's own file when
            // it couldn't be read on this first look: its places and ✓s would go with it.
            if (unsynced || saved.syncFile == nil) && !ownUnread {
                unsynced = false
                do { saved.syncFile = try await upload(mine) } catch { unsynced = true; throw error }
            }
            // Shared only once every file was read: otherwise it goes again with Watch's next look, not minutes later.
            if unread == 0 { saved.synced = nowMS }
            if !copiesLookedAt {
                copiesLookedAt = true
                Task {
                    await GoogleDrive.removeOldCopies()
                    await self.noteAccount()
                }
            }
            store()
            // A TV's place matched to its film or show (an episode shows in Continue Watching only then), or places
            // taken out: Watch shows them too.
            let matched = await resolveContexts()
            let lost = await dropLost()
            if matched || lost { syncedChanges += 1 }
            // What was taken out goes to the TVs at once: this device's file is written again (not over one unread).
            if lost && !ownUnread {
                unsynced = false
                do { saved.syncFile = try await upload(mine) } catch { unsynced = true; throw error }
                store()
            }
            if unread > 0, let why {
                // Said in Settings → Watch ("Continue Watching isn't syncing: …") and in the log.
                let problem = "Couldn’t read \(unread == 1 ? "one device’s" : "\(unread) devices’") progress. " + why
                if syncProblem != problem { syncProblem = problem }
                Self.syncLog.error("Continue Watching sync: \(problem, privacy: .public)")
            } else if syncProblem != nil {
                syncProblem = nil
            }
        } catch {
            // Tried again next time Watch opens or something stops playing; said in Settings → Watch, and in the log
            // (it failed without a word, and Continue Watching just stopped matching the other devices').
            let why = error.localizedDescription
            if syncProblem != why { syncProblem = why }
            Self.syncLog.error("Continue Watching sync failed: \(why, privacy: .public)")
        }
    }

    nonisolated private static let syncLog = Logger(subsystem: "com.woodruff.family", category: "watch")

    @ObservationIgnored private var keeping: Task<Void, Never>?

    /// Continue Watching kept current with the family's other devices for as long as the app runs: at once, then every
    /// few minutes (more often while the app is in use). It was shared only while Watch's page was read or as a film
    /// ended, so a device whose Watch wasn't opened (the Mac Studio, an Apple TV left on Home) went days without it,
    /// and opening Watch showed the old row until the next read a minute on. Called again (coming back on screen),
    /// it shares now if it's been a minute.
    func keepSynced() {
        guard !Demo.isOn else { return }
        if keeping != nil {
            if nowMS - (saved.synced ?? 0) > 60_000 { Task { await sync() } }
            return
        }
        keeping = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                await Fleet.pause(inUse: 180, idle: 600)
            }
        }
    }

    private var deviceID: String {
        if let d = UserDefaults.standard.string(forKey: "watch.deviceID") { return d }
        let d = UUID().uuidString.lowercased()
        UserDefaults.standard.set(d, forKey: "watch.deviceID")
        return d
    }

    private func appDataList(_ pageToken: String? = nil) -> URL {
        var c = URLComponents(string: GoogleDrive.filesBase)!
        c.queryItems = [.init(name: "spaces", value: "appDataFolder"), .init(name: "pageSize", value: "100"),
                        .init(name: "orderBy", value: "modifiedTime desc"),
                        .init(name: "fields", value: "nextPageToken,files(id,name,modifiedTime)")]
        if let pageToken { c.queryItems?.append(.init(name: "pageToken", value: pageToken)) }
        return c.url!
    }

    private func download(_ id: String) async throws -> [String: Any] {
        var c = URLComponents(string: "\(GoogleDrive.filesBase)/\(id)")!
        c.queryItems = [.init(name: "alt", value: "media")]
        return try await GoogleDrive.get(c.url!)
    }

    /// True when it changed anything here (a place, something taken off, a ✓).
    private func merge(_ others: [[String: Any]]) -> Bool {
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        func times(_ v: Any?) -> [String: Double] {
            var out: [String: Double] = [:]
            for (k, t) in v as? [String: Any] ?? [:] where k.hasPrefix("drive:") { out[k] = num(t) }
            return out
        }
        let before = (saved.spots, saved.gone, saved.watched, saved.unwatched)
        var latest = saved.spots
        var removed = saved.gone
        for o in others {
            for r in o["recent"] as? [[String: Any]] ?? [] {
                guard let key = r["key"] as? String, key.hasPrefix("drive:") else { continue }
                let at = num(r["at"])
                if let had = latest[key], had.at >= at { continue }
                var s = latest[key] ?? context[key] ?? Spot(title: r["title"] as? String ?? "", pos: 0, dur: 0, at: 0)
                s.title = (r["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? s.title
                s.pos = max(0, num(r["pos"])); s.dur = max(0, num(r["dur"])); s.at = at
                s.next = (r["nx"] as? Bool) ?? false
                latest[key] = s
            }
            for (k, at) in times(o["gone"]) where at > (removed[k] ?? -1) { removed[k] = at }
        }
        // A removal as new as the progress takes it away; progress newer than a removal brings it back.
        let kept = latest.filter { $0.value.at > (removed[$0.key] ?? -1) }
        for k in kept.keys { removed[k] = nil }
        saved.spots = Dictionary(uniqueKeysWithValues: kept.sorted { $0.value.at > $1.value.at }.prefix(30).map { ($0.key, $0.value) })
        saved.gone = Dictionary(uniqueKeysWithValues: removed.sorted { $0.value > $1.value }.prefix(200).map { ($0.key, $0.value) })
        var marks = saved.watched, unmarks = saved.unwatched
        for o in others {
            for (k, at) in times(o["watched"]) where at > (marks[k] ?? -1) { marks[k] = at }
            for (k, at) in times(o["unwatched"]) where at > (unmarks[k] ?? -1) { unmarks[k] = at }
        }
        saved.watched = marks.filter { $0.value > (unmarks[$0.key] ?? -1) }
        saved.unwatched = unmarks.filter { saved.watched[$0.key] == nil }
        let changed = before != (saved.spots, saved.gone, saved.watched, saved.unwatched)
        if changed { unsynced = true }
        return changed
    }

    /// This device's file, in the TVs' format.
    private func upload(_ name: String) async throws -> String {
        let recent: [[String: Any]] = saved.spots.sorted { $0.value.at > $1.value.at }.prefix(30).map { k, s in
            var r: [String: Any] = ["key": k, "title": s.title, "pos": Int64(s.pos), "dur": Int64(s.dur), "at": Int64(s.at)]
            if s.next { r["nx"] = true }
            return r
        }
        let body: [String: Any] = ["v": 1, "tv": "app-\(deviceID)", "name": PhonePlayback.deviceName, "at": Int64(nowMS),
                                   "recent": recent, "gone": saved.gone.mapValues { Int64($0) },
                                   "watched": saved.watched.mapValues { Int64($0) }, "unwatched": saved.unwatched.mapValues { Int64($0) },
                                   "shows": [String: Any]()]
        let data = try JSONSerialization.data(withJSONObject: body)
        let upload = "https://www.googleapis.com/upload/drive/v3/files"
        if let id = saved.syncFile {
            var r = URLRequest(url: URL(string: "\(upload)/\(id)?uploadType=media&fields=id")!)
            r.httpMethod = "PATCH"
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.setValue("Bearer \(try await GoogleDrive.token())", forHTTPHeaderField: "Authorization")
            r.httpBody = data
            let (_, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { return id }
            if code != 404 { throw GoogleDrive.Failure("Drive answered \(code).") }
        }
        let boundary = "woodruff\(Int(nowMS))"
        let meta = try JSONSerialization.data(withJSONObject: ["name": name, "parents": ["appDataFolder"]] as [String: Any])
        var multipart = Data("--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8)
        multipart += meta
        multipart += Data("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8)
        multipart += data
        multipart += Data("\r\n--\(boundary)--\r\n".utf8)
        var r = URLRequest(url: URL(string: "\(upload)?uploadType=multipart&fields=id")!)
        r.httpMethod = "POST"
        r.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        r.setValue("Bearer \(try await GoogleDrive.token())", forHTTPHeaderField: "Authorization")
        r.httpBody = multipart
        let (d, resp) = try await URLSession.shared.data(for: r)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let id = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["id"] as? String else {
            throw GoogleDrive.Failure("Drive didn’t keep the progress file.")
        }
        return id
    }

    /// Progress from a TV names only the file: which film or show it belongs to, from the library (a film's video)
    /// or its folders in Drive (an episode's season and show). True when one was found.
    private func resolveContexts() async -> Bool {
        // Not before the library has been read: nothing would be found.
        guard !saved.movies.isEmpty || !saved.shows.isEmpty else { return false }
        var changed = false
        for (key, s) in saved.spots where s.titleId == nil && !unresolved.contains(key) {
            let file = String(key.dropFirst(6))
            if let e = saved.movies.first(where: { $0.file == file }) {
                saved.spots[key]?.titleId = e.id; saved.spots[key]?.kind = "movie"; saved.spots[key]?.name = e.shown
                saved.spots[key]?.poster = e.poster
                changed = true
                continue
            }
            var at = file
            var found = false, reached = true
            for _ in 0..<3 {
                let j: [String: Any]
                do { j = try await GoogleDrive.get(URL(string: "\(GoogleDrive.filesBase)/\(at)?fields=parents,name&supportsAllDrives=true")!) } catch {
                    // Drive out of reach (or the file gone): asked again next time.
                    reached = false
                    break
                }
                guard let parent = (j["parents"] as? [String])?.first else { break }
                if let show = saved.shows.first(where: { $0.id == parent }) {
                    let n = TitleNames.episodeNumber(s.title, season: nil)
                    saved.spots[key]?.titleId = show.id; saved.spots[key]?.kind = "show"; saved.spots[key]?.name = show.shown
                    saved.spots[key]?.poster = show.poster
                    if let n { saved.spots[key]?.code = n.season.map { "S\($0) E\(n.number)" } ?? "E\(n.number)" }
                    changed = true
                    found = true
                    break
                }
                at = parent
            }
            if !found && reached { unresolved.insert(key) }
        }
        if changed { store() }
        return changed
    }

    // MARK: Settings

    func signedOut() {
        saved = Saved(spots: saved.spots, watched: saved.watched)
        store()
    }
}

#if os(tvOS)
// MARK: What the Apple TV's player says about a film

extension DriveLibrary {
    /// What the player's title and info panel say about what's playing.
    struct PlayerInfo {
        /// A film's name; an episode's show.
        var title: String
        /// Under it: a film's year; an episode's season, number and name ("S2 E4 · The Pilot").
        var subtitle: String?
        /// The film's story (for an episode its show's, until its own has been looked up: `playerDetails`).
        var story: String?
        var genres: [String] = []
        /// An episode's show's year (a film's is its subtitle).
        var year: Int?
    }

    /// What's kept here about [key], with nothing asked of Drive or TMDB. Nil when the library can't say which film or
    /// episode it is: one played from a TV, a film in a collection, an episode with neither a number nor a name, a
    /// place a TV sent that hasn't been matched to its title yet.
    func playerInfo(_ key: String) -> PlayerInfo? {
        guard key.hasPrefix("drive:"), let s = saved.spots[key] ?? context[key],
              let e = s.titleId.flatMap({ entry($0) }) else { return nil }
        switch e.kind {
        case "movie":
            return PlayerInfo(title: e.shown, subtitle: e.year.map { String($0) }, story: e.overview, genres: e.genres)
        case "show":
            let which = [s.code, s.episode].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
            guard !which.isEmpty else { return nil }
            return PlayerInfo(title: e.shown, subtitle: which, story: e.overview, genres: e.genres, year: e.year)
        default:
            return nil
        }
    }

    /// The rest about an episode, which may ask Drive and TMDB (what they've answered before is kept): its own story,
    /// and the episode after it in its season, to go on to from where that one was left off. Nothing for a film.
    func playerDetails(_ key: String) async -> (story: String?, next: PlayAction?) {
        guard key.hasPrefix("drive:"), let s = saved.spots[key] ?? context[key], s.kind == "show",
              let show = s.titleId.flatMap({ entry($0) }), show.kind == "show" else { return (nil, nil) }
        var story: String?
        if let tm = show.tmdb, let n = TitleNames.episodeNumber(s.title, season: nil), let season = n.season {
            story = await TMDB.shared.season(tm, season)[n.number]?.overview
        }
        // Its season's episodes in order: as listed since the app opened, else listed now (`listSeason`, which every
        // player asks as an episode starts).
        await listSeason(of: key)
        guard let list = seasonLists.values.first(where: { $0.contains(key) }), let i = list.firstIndex(of: key) else { return (story, nil) }
        // After a season's last episode, the next season's first (`nextSeasonFirst`): a season's finale offered none.
        var following: String?
        if i + 1 < list.count { following = list[i + 1] } else { following = await nextSeasonFirst(after: key, nil) }
        guard let next = following, let after = context[next] else { return (story, nil) }
        return (story, PlayAction(key: next, title: after.title, position: resumePosition(next) ?? 0, label: nil,
                                  duration: nil, resume: true, latest: nil))
    }
}
#endif

// Read field by field, so a field added later (or one missing) never loses the library, the progress or the rest.

extension DriveLibrary.Entry {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "movie"
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? name
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        poster = try c.decodeIfPresent(String.self, forKey: .poster)
        backdrop = try c.decodeIfPresent(String.self, forKey: .backdrop)
        genres = try c.decodeIfPresent([String].self, forKey: .genres) ?? []
        rating = try c.decodeIfPresent(Double.self, forKey: .rating)
        overview = try c.decodeIfPresent(String.self, forKey: .overview)
        tmdb = try c.decodeIfPresent(Int.self, forKey: .tmdb)
        added = try c.decodeIfPresent(Double.self, forKey: .added) ?? 0
        file = try c.decodeIfPresent(String.self, forKey: .file)
        label = try c.decodeIfPresent(String.self, forKey: .label)
    }
}

extension DriveLibrary.Spot {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        pos = try c.decodeIfPresent(Double.self, forKey: .pos) ?? 0
        dur = try c.decodeIfPresent(Double.self, forKey: .dur) ?? 0
        at = try c.decodeIfPresent(Double.self, forKey: .at) ?? 0
        next = try c.decodeIfPresent(Bool.self, forKey: .next) ?? false
        titleId = try c.decodeIfPresent(String.self, forKey: .titleId)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        episode = try c.decodeIfPresent(String.self, forKey: .episode)
        poster = try c.decodeIfPresent(String.self, forKey: .poster)
    }
}

extension DriveLibrary.Saved {
    /// Each part on its own: one that can't be read is left empty, the others kept.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        movies = (try? c.decodeIfPresent([DriveLibrary.Entry].self, forKey: .movies)) ?? []
        shows = (try? c.decodeIfPresent([DriveLibrary.Entry].self, forKey: .shows)) ?? []
        updated = try? c.decodeIfPresent(Double.self, forKey: .updated)
        folders = (try? c.decodeIfPresent([String: [GoogleDrive.File]].self, forKey: .folders)) ?? [:]
        spots = (try? c.decodeIfPresent([String: DriveLibrary.Spot].self, forKey: .spots)) ?? [:]
        watched = (try? c.decodeIfPresent([String: Double].self, forKey: .watched)) ?? [:]
        gone = (try? c.decodeIfPresent([String: Double].self, forKey: .gone)) ?? [:]
        unwatched = (try? c.decodeIfPresent([String: Double].self, forKey: .unwatched)) ?? [:]
        syncFile = try? c.decodeIfPresent(String.self, forKey: .syncFile)
        synced = try? c.decodeIfPresent(Double.self, forKey: .synced)
    }
}

/// The same five featured titles all day on every device (a day's seed).
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E3779B97F4A7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}
