import Foundation
import SwiftUI
import WoodruffKit

/// Films and episodes kept on this device to watch with no connection (Settings → Watch → Downloads). They download
/// in the background, carry on with the app closed, use Wi‑Fi only unless cellular is allowed, and play from here
/// when Play is set to play on this device.
///
/// One that stops part way (the app swiped away, a connection or the disk that failed, the cellular rule changed) goes
/// on from where it got to: iOS's resume data for it is kept beside it, and the request in it given a fresh sign-in
/// and the cellular rule as they are when it goes on. (Each began again from its first byte, and Google counts every
/// byte it sends against the one daily allowance the family's devices share.)
@Observable @MainActor
final class DriveDownloads: NSObject {
    static let shared = DriveDownloads()

    struct Item: Codable, Identifiable, Hashable {
        var file: String        // the Drive file
        var title: String       // as the player shows it
        var name: String        // the film or show, for the list
        var detail: String?     // "S2 E4 · Name"
        var poster: String?
        var bytes: Int64 = 0
        var done: Int64 = 0
        var state: String = "waiting"   // waiting, downloading, ready, failed
        var error: String?
        /// When the sign-in its request carries runs out (seconds since 1970): resume data made from that request can
        /// be used as it is until then.
        var until: Double?
        var id: String { file }
        var key: String { "drive:\(file)" }
        /// A kind of file Apple's player can't open: not downloaded, and not tried again.
        var cantPlay: Bool { state == "failed" && error == DriveDownloads.cantOpen }

        enum CodingKeys: String, CodingKey { case file, title, name, detail, poster, bytes, done, state, error, until }
    }

    private(set) var items: [Item] = []
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    /// Getting a token to start (counted with the ones running).
    @ObservationIgnored private var starting: Set<String> = []
    /// Started again once after Google refused the token (or what a download went on from).
    @ObservationIgnored private var retried: Set<String> = []
    /// Going on from where they stopped (made from their resume data), since the app opened.
    @ObservationIgnored private var resumed: Set<String> = []
    /// Files Google flagged (`cannotDownloadAbusiveFile`): asked for with that acknowledged, which their owner may, as
    /// a film's stream does. (Never acknowledged, a film that streamed could never be downloaded, with "Google Drive
    /// answered 403." each time.)
    @ObservationIgnored private var flagged: Set<String> = []
    /// Stopped to be picked up again with another cellular rule (`applyCellular`).
    @ObservationIgnored private var restarting: Set<String> = []
    /// Tasks the app itself stopped, until the session says they've ended: what stopped each says what's next.
    @ObservationIgnored private var cancelledHere: [Int: URLSessionTask] = [:]
    /// Starts under way (`begin`, and `start` looking for them): iOS is told the downloads' news has been heard only
    /// once they're done (`finishEvents`).
    @ObservationIgnored private var underWay = 0
    /// One session for good: the system carries on its downloads with the app closed.
    @ObservationIgnored private lazy var session: URLSession = makeSession()
    /// Downloading at once; the rest wait their turn.
    private static let atOnce = 2
    nonisolated static let sessionID = "woodruff.watch.downloads"
    /// Said for a kind of file Apple's player can't open (as `DriveStream` says it).
    nonisolated static let cantOpen = "Apple’s player can’t open this kind of file (MKV, AVI or WebM). Play it on a TV instead."
    /// Set when a launch found the app had ended while the system read changed resume data: saved requests are then
    /// used as they are (`refreshed` not asked again).
    private static let keepRequestsKey = "watch.downloadsKeepRequests"
    /// A saved request that couldn't be changed here has been met since the app opened (and noted in the Macs' log).
    @ObservationIgnored private var cantChangeRequests = false

    /// Cellular is allowed or not per download (the session allows it, each request says). The setting travels with
    /// the family's settings: a change, here or from another device, reaches the downloads under way (`applyCellular`).
    static var cellular: Bool {
        get { UserDefaults.standard.bool(forKey: "watch.cellularDownloads") }
        set { UserDefaults.standard.set(newValue, forKey: "watch.cellularDownloads") }
    }
    /// Whether a download may use a network the system calls expensive: on a Mac always (it has no cellular data, and a
    /// Mac on an iPhone's hotspot, which counts as one, waited for a network it was never allowed, with nothing to turn
    /// on there); elsewhere as Use Cellular Data says.
    static var expensive: Bool {
        #if os(macOS)
        return true
        #else
        return cellular
        #endif
    }
    /// The setting as last applied to the downloads under way.
    @ObservationIgnored private var cellularInUse = false
    @ObservationIgnored private var defaultsWatch: NSObjectProtocol?

    nonisolated private static let folder: URL = {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Watch/Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Not in the iCloud backup: films are large and can be downloaded again.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()
    nonisolated private static let list = folder.appendingPathComponent("downloads.json")
    /// On disk while a task is made from resume data (`resumeTask`), naming its download.
    nonisolated private static let resumingMark = folder.appendingPathComponent("resuming")

    override private init() {
        super.init()
        items = (try? JSONDecoder().decode([Item].self, from: Data(contentsOf: Self.list))) ?? []
        cellularInUse = Self.cellular
        // The app ended while the system read a download's resume data (data it can't read can end the app right
        // there): that download starts again from the beginning, and saved requests are no longer changed here, so it
        // can't happen at every launch.
        if let mark = try? Data(contentsOf: Self.resumingMark) {
            let file = String(decoding: mark, as: UTF8.self)
            Self.dropResume(file)
            try? FileManager.default.removeItem(at: Self.resumingMark)
            UserDefaults.standard.set(true, forKey: Self.keepRequestsKey)
            Diagnostics.shared.notePlayback("Downloads: the app ended as \(item(file)?.title ?? "a download") went on from where it stopped; it starts again from the beginning")
        }
        defaultsWatch = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, DriveDownloads.cellular != self.cellularInUse else { return }
                self.cellularInUse = DriveDownloads.cellular
                self.applyCellular()
            }
        }
    }

    private func makeSession() -> URLSession {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.allowsCellularAccess = true
        c.allowsExpensiveNetworkAccess = true
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }

    /// Picks up downloads that went on while the app was closed, and starts the ones waiting. One the system stopped
    /// (the app swiped away) is said as the session opens, with what it had received: a moment is given for that, so
    /// it goes on from there rather than from the start.
    func start() {
        // Nothing asked for: the session isn't made (it's made when a download is).
        guard !items.isEmpty else { return }
        underWay += 1
        session.getAllTasks { [weak self] running in
            Task { @MainActor in
                guard let self else { return }
                for t in running where t.state != .completed {
                    if let f = t.taskDescription, let d = t as? URLSessionDownloadTask { self.tasks[f] = d }
                }
                // The setting may have changed while the app was closed (it travels).
                self.applyCellular()
                if self.items.contains(where: { $0.state == "downloading" && self.tasks[$0.file] == nil }) {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                }
                for i in self.items where i.state == "waiting" || (i.state == "downloading" && self.tasks[i.file] == nil) {
                    await self.begin(i.file)
                }
                self.underWay -= 1
            }
        }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: Self.list, options: .atomic) }
    }

    nonisolated static func localFile(_ file: String) -> URL { folder.appendingPathComponent("\(file).mp4") }

    /// iOS's resume data for a download that stopped part way: what it had received, and its request.
    nonisolated private static func resumeFile(_ file: String) -> URL { folder.appendingPathComponent("\(file).resume") }
    nonisolated private static func hasResume(_ file: String) -> Bool { FileManager.default.fileExists(atPath: resumeFile(file).path) }
    nonisolated private static func dropResume(_ file: String) { try? FileManager.default.removeItem(at: resumeFile(file)) }

    /// The downloaded copy, when there's a finished one.
    func local(_ key: String) -> URL? {
        let f = String(key.dropFirst(key.hasPrefix("drive:") ? 6 : 0))
        guard items.contains(where: { $0.file == f && $0.state == "ready" }) else { return nil }
        let u = Self.localFile(f)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    func item(_ file: String) -> Item? { items.first { $0.file == file } }

    var usedBytes: Int64 { items.filter { $0.state == "ready" }.reduce(0) { $0 + $1.bytes } }

    // MARK: Adding and removing

    func add(file: String, title: String, name: String, detail: String?, poster: String?) {
        guard !items.contains(where: { $0.file == file }), Self.playable(file) else { return }
        items.append(Item(file: file, title: title, name: TitleText.withoutYear(name), detail: detail, poster: poster))
        save()
        spawn(file)
    }

    func remove(_ file: String) {
        if let t = tasks[file] {
            cancelledHere[t.taskIdentifier] = t
            t.cancel()
        }
        tasks[file] = nil
        try? FileManager.default.removeItem(at: Self.localFile(file))
        Self.dropResume(file)
        cantPlayCopies[file] = nil
        items.removeAll { $0.file == file }
        save()
        startWaiting()
    }

    func retry(_ file: String) {
        guard let i = item(file), !i.cantPlay else { return }
        // What it had received stays, when it can go on from there.
        let part = Self.hasResume(file)
        update(file) { $0.state = "waiting"; $0.error = nil; if !part { $0.done = 0 } }
        retried.remove(file)
        save()
        spawn(file)
    }

    private func update(_ file: String, _ f: (inout Item) -> Void) {
        guard let i = items.firstIndex(where: { $0.file == file }) else { return }
        f(&items[i])
    }

    /// [file] started, or set waiting its turn, counted while that's under way.
    private func spawn(_ file: String) {
        underWay += 1
        Task {
            await self.begin(file)
            self.underWay -= 1
        }
    }

    /// Starts [file] when there's room (two at a time), else it waits its turn: from where it stopped when there's
    /// resume data for it, else from the start.
    private func begin(_ file: String) async {
        guard tasks[file] == nil, !starting.contains(file), let had = item(file), had.state != "ready" else { return }
        // A kind of file Apple's player can't open: never downloaded (the copy would never play here).
        guard Self.playable(file) else {
            if !had.cantPlay {
                update(file) { $0.state = "failed"; $0.error = Self.cantOpen }
                save()
            }
            return
        }
        guard tasks.count + starting.count < Self.atOnce else {
            if had.state != "waiting" {
                update(file) { $0.state = "waiting" }
                save()
            }
            return
        }
        starting.insert(file)
        defer { starting.remove(file) }
        do {
            // A sign-in with most of its hour left: the system may start the request a while from now (the app in
            // the background), and picks it up again by itself after a dropped connection, with the sign-in it carries.
            let token = try await GoogleDrive.token(minLife: 3000)
            let until = GoogleDrive.cachedTokenUntil(minLife: 0).flatMap { $0.token == token ? $0.expires : nil }
                ?? Date().timeIntervalSince1970 + 3000
            // Removed while the token came, or finished meanwhile (an earlier request for it that ended).
            guard let now = item(file), now.state != "ready" else { startWaiting(); return }
            // Going on from where it stopped: Google is asked first whether it sends the film now (`sends`, kept for an
            // hour). Refused with its daily limit, it stays as it is, all it has received kept for Try Again: sent
            // anyway, that request was refused, then the next from the start, and the 18 GB already here were lost.
            if Self.hasResume(file), await GoogleDrive.sends(file) == false {
                guard item(file) != nil else { startWaiting(); return }
                update(file) { $0.state = "failed"; $0.error = GoogleDrive.thisFilmRefused }
                save()
                startWaiting()
                return
            }
            guard let still = item(file), still.state != "ready", tasks[file] == nil else { startWaiting(); return }
            let made = task(for: file, token: token, until: until)
            let t = made.task
            t.taskDescription = file
            tasks[file] = t
            if made.resumed { resumed.insert(file) } else { resumed.remove(file) }
            update(file) { i in
                i.state = "downloading"; i.error = nil; i.until = made.until
                if !made.resumed { i.done = 0 }
            }
            t.resume()
            // What it went on from is the task's now.
            Self.dropResume(file)
        } catch {
            let why = error.localizedDescription
            // Started a second time while it waited (as below can) and failed this same way again: nothing new to keep.
            // (As it is now, not as it was when this start began: Try Again pressed meanwhile set it waiting, and
            // passed over here it would wait for good.)
            let same = item(file).map { $0.state == "failed" && $0.error == why } ?? false
            if !same { update(file) { $0.state = "failed"; $0.error = why } }
            // Its turn is over: the ones waiting behind it take theirs (they stayed waiting until the app opened again).
            startWaiting()
            if same { return }
        }
        save()
    }

    /// [file]'s task: picked up from where it stopped when there's resume data for it, with the sign-in [token] and
    /// the cellular rule as they are now when its saved request can be changed to them, or as saved while the
    /// sign-in that one carries lasts; else from the start. With whether it goes on, and when its sign-in runs out.
    private func task(for file: String, token: String, until: Double) -> (task: URLSessionDownloadTask, resumed: Bool, until: Double) {
        if let saved = try? Data(contentsOf: Self.resumeFile(file)) {
            let name = item(file)?.title ?? "A download"
            if !UserDefaults.standard.bool(forKey: Self.keepRequestsKey) {
                if let fresh = Self.refreshed(saved, token: token, cellular: Self.cellular) {
                    return (resumeTask(fresh, file), true, until)
                }
                if !cantChangeRequests {
                    cantChangeRequests = true
                    Diagnostics.shared.notePlayback("Downloads: \(name)’s saved request couldn’t be given a new sign-in here")
                }
            }
            let carried = item(file)?.until ?? 0
            if carried - Date().timeIntervalSince1970 > 600 {
                return (resumeTask(saved, file), true, carried)
            }
            Diagnostics.shared.notePlayback("Downloads: \(name) couldn’t go on from where it stopped (the sign-in its request carries had run out); it starts again from the beginning")
        }
        var r = URLRequest(url: GoogleDrive.mediaURL(file, acknowledgeAbuse: flagged.contains(file)))
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.allowsCellularAccess = Self.cellular
        r.allowsExpensiveNetworkAccess = Self.expensive
        return (session.downloadTask(with: r), false, until)
    }

    /// A task made from resume data, with a mark on disk while it's made: the system reads that data itself, and data
    /// it can't read can end the app right there. The next launch then finds the mark (`init`).
    private func resumeTask(_ data: Data, _ file: String) -> URLSessionDownloadTask {
        try? Data(file.utf8).write(to: Self.resumingMark, options: .atomic)
        let t = session.downloadTask(withResumeData: data)
        try? FileManager.default.removeItem(at: Self.resumingMark)
        return t
    }

    /// The ones waiting, started while there's room.
    private func startWaiting() {
        for i in items where i.state == "waiting" && tasks[i.file] == nil && !starting.contains(i.file) {
            spawn(i.file)
        }
    }

    /// What [file] had received when it stopped (iOS's resume data), kept for it to go on from.
    private func keepResume(_ data: Data, for file: String) {
        try? data.write(to: Self.resumeFile(file), options: .atomic)
    }

    // MARK: Resume data

    /// The keys of a download's resume data that hold its request (as first asked, and as last sent).
    nonisolated private static let requestKeys = ["NSURLSessionResumeCurrentRequest", "NSURLSessionResumeOriginalRequest"]

    /// [data] (iOS's resume data for a download) with the request in it carrying the sign-in [token] and the cellular
    /// rule [cellular], or nil when that can't be done here. The request it holds carries the sign-in of when it was
    /// asked, which Google refuses an hour on: going on with that lost what had been received. Everything changed is
    /// read back here first, the way the system reads it, so nothing it can't read is handed to it.
    nonisolated static func refreshed(_ data: Data, token: String, cellular: Bool) -> Data? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let top = (try? PropertyListSerialization.propertyList(from: data, options: [], format: &format)) as? [String: Any] else { return nil }
        // A property list (its usual form), or the same in a keyed archive (as some versions of iOS made it).
        if top["$archiver"] == nil {
            guard let changed = withSignIn(top, token: token, cellular: cellular),
                  let out = try? PropertyListSerialization.data(fromPropertyList: changed, format: format, options: 0),
                  let back = (try? PropertyListSerialization.propertyList(from: out, options: [], format: nil)) as? [String: Any],
                  carries(back, token: token) else { return nil }
            return out
        }
        for rootKey in ["NSKeyedArchiveRootObjectKey", NSKeyedArchiveRootObjectKey] {
            guard let dict = archivedDictionary(data, key: rootKey) else { continue }
            guard let changed = withSignIn(dict, token: token, cellular: cellular) else { return nil }
            let archiver = NSKeyedArchiver(requiringSecureCoding: false)
            archiver.encode(changed as NSDictionary, forKey: rootKey)
            archiver.finishEncoding()
            let out = archiver.encodedData
            guard let back = archivedDictionary(out, key: rootKey), carries(back, token: token) else { return nil }
            return out
        }
        return nil
    }

    /// The dictionary kept under [key] in the keyed archive [data], read without raising.
    nonisolated private static func archivedDictionary(_ data: Data, key: String) -> [String: Any]? {
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        u.requiresSecureCoding = false
        defer { u.finishDecoding() }
        return (try? u.decodeTopLevelObject(forKey: key)) as? [String: Any]
    }

    /// [dict] (resume data's contents) with each request in it carrying [token] and the cellular rule; nil when it
    /// holds none, or one that can't be read.
    nonisolated private static func withSignIn(_ dict: [String: Any], token: String, cellular: Bool) -> [String: Any]? {
        var out = dict
        var count = 0
        for k in requestKeys {
            guard let value = dict[k] else { continue }
            if let d = value as? Data {
                guard let r = request(d), let c = request(r, token: token, cellular: cellular),
                      let again = try? NSKeyedArchiver.archivedData(withRootObject: c, requiringSecureCoding: true),
                      request(again)?.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)" else { return nil }
                out[k] = again
            } else if let r = value as? NSURLRequest {
                guard let c = request(r, token: token, cellular: cellular) else { return nil }
                out[k] = c
            } else {
                return nil
            }
            count += 1
        }
        return count > 0 ? out : nil
    }

    /// [r] carrying the sign-in [token] and the cellular rule (a plain request, as the system made it).
    nonisolated private static func request(_ r: NSURLRequest, token: String, cellular: Bool) -> NSURLRequest? {
        guard let m = r.mutableCopy() as? NSMutableURLRequest else { return nil }
        m.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        m.allowsCellularAccess = cellular
        #if os(macOS)
        m.allowsExpensiveNetworkAccess = true
        #else
        m.allowsExpensiveNetworkAccess = cellular
        #endif
        return m.copy() as? NSURLRequest
    }

    /// A request kept in resume data (a keyed archive of one), read without raising.
    nonisolated private static func request(_ d: Data) -> NSURLRequest? {
        if let r = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURLRequest.self, from: d) { return r }
        guard let u = try? NSKeyedUnarchiver(forReadingFrom: d) else { return nil }
        u.requiresSecureCoding = false
        defer { u.finishDecoding() }
        return (try? u.decodeTopLevelObject(forKey: NSKeyedArchiveRootObjectKey)) as? NSURLRequest
    }

    /// Whether every request in [dict] (resume data's contents, read back) carries [token].
    nonisolated private static func carries(_ dict: [String: Any], token: String) -> Bool {
        var seen = 0
        for k in requestKeys {
            guard let value = dict[k] else { continue }
            let r = (value as? Data).flatMap { Self.request($0) } ?? (value as? NSURLRequest)
            guard r?.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)" else { return false }
            seen += 1
        }
        return seen > 0
    }

    // MARK: Cellular

    /// Each download under way whose request carries another cellular rule than the setting's (it changed, here or on
    /// another of the family's devices: it travels) is stopped where it is and picked up again with the setting's;
    /// those waiting take it as they start. Not one that has received part of its film when it can't be picked up
    /// again from there with the new rule (Google's answer named no version of the file, or saved requests can't be
    /// changed here): that one carries on as it is, rather than starting over.
    private func applyCellular() {
        let now = Self.cellular
        let canChange = !UserDefaults.standard.bool(forKey: Self.keepRequestsKey) && !cantChangeRequests
        for (f, t) in tasks where !restarting.contains(f) {
            guard let r = t.currentRequest ?? t.originalRequest, r.allowsCellularAccess != now else { continue }
            let held = max(item(f)?.done ?? 0, t.countOfBytesReceived)
            let answer = t.response as? HTTPURLResponse
            let versioned = resumed.contains(f)
                || (answer.map { $0.value(forHTTPHeaderField: "ETag") != nil || $0.value(forHTTPHeaderField: "Last-Modified") != nil } ?? false)
            guard held == 0 || (versioned && canChange) else { continue }
            restarting.insert(f)
            cancelledHere[t.taskIdentifier] = t
            t.cancel(byProducingResumeData: { data in
                Task { @MainActor [weak self] in self?.restart(f, after: t, data) }
            })
        }
    }

    /// [t] stopped for the cellular rule: [file] picked up again with it, from what it had received.
    private func restart(_ file: String, after t: URLSessionDownloadTask, _ data: Data?) {
        restarting.remove(file)
        if tasks[file] === t { tasks[file] = nil }
        resumed.remove(file)
        // Removed meanwhile, or it finished just as it was stopped.
        guard let had = item(file), had.state != "ready" else { startWaiting(); return }
        if let data {
            keepResume(data, for: file)
        } else if had.done > 0 {
            Diagnostics.shared.notePlayback("Downloads: \(had.title) couldn’t keep what it had received; it starts again from the beginning")
        }
        update(file) { i in
            i.state = "waiting"
            if data == nil { i.done = 0 }
        }
        save()
        spawn(file)
    }

    // MARK: What can be kept

    /// Whether [file] is a kind of video Apple's player can open, by its name and type as Drive listed them: an MKV,
    /// AVI or WebM copy would never play here (and the error said to download it again). Unknown counts as yes.
    static func playable(_ file: String) -> Bool {
        unplayable(among: [file]).isEmpty
    }

    /// Those of [files] Apple's player can't open, from the library's listings in one pass.
    static func unplayable(among files: [String]) -> Set<String> {
        var out = Set<String>()
        for (id, f) in DriveLibrary.shared.videoFiles(Set(files)) {
            let ext = (f.name as NSString).pathExtension.lowercased()
            if PhonePlayback.unplayable.contains(ext) || DriveStream.unplayable(f.mimeType.isEmpty ? nil : f.mimeType) != nil {
                out.insert(id)
            }
        }
        return out
    }

    /// Copies here Apple's player can't open, looked at once each (`unplayableCopy`).
    @ObservationIgnored private var cantPlayCopies: [String: Bool] = [:]

    /// Whether [file]'s downloaded copy is one Apple's player can't open (kept before such files stopped being offered).
    func cantPlayCopy(_ file: String) -> Bool {
        if let known = cantPlayCopies[file] { return known }
        let v = Self.unplayableCopy(Self.localFile(file))
        cantPlayCopies[file] = v
        return v
    }

    /// Whether the file at [url] is a kind Apple's player can't open, by its first bytes: Matroska and WebM, AVI,
    /// Windows Media, Flash, Ogg, RealMedia, MPEG program and transport streams. (A copy is kept as ".mp4" whatever it
    /// is, so its name doesn't say.)
    nonisolated static func unplayableCopy(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 200), d.count >= 12 else { return false }
        let b = [UInt8](d)
        func bytes(_ i: Int, _ s: [UInt8]) -> Bool { i + s.count <= b.count && Array(b[i..<(i + s.count)]) == s }
        func text(_ i: Int, _ s: String) -> Bool { bytes(i, Array(s.utf8)) }
        // An MP4 or QuickTime file: its first box.
        if ["ftyp", "moov", "mdat", "free", "wide", "skip", "pnot"].contains(where: { text(4, $0) }) { return false }
        if bytes(0, [0x1A, 0x45, 0xDF, 0xA3]) { return true }
        if text(0, "RIFF") && text(8, "AVI ") { return true }
        if bytes(0, [0x30, 0x26, 0xB2, 0x75, 0x8E, 0x66, 0xCF, 0x11]) { return true }
        if text(0, "FLV") || text(0, "OggS") || text(0, ".RMF") { return true }
        if bytes(0, [0x00, 0x00, 0x01, 0xBA]) { return true }
        if b.count > 188, b[0] == 0x47, b[188] == 0x47 { return true }
        if b.count > 196, b[4] == 0x47, b[196] == 0x47 { return true }
        return false
    }

    // MARK: News with the app closed (iPhone and iPad)

    #if os(iOS)
    /// iOS's word to call once the downloads' news has been heard (`backgroundEvents`).
    @ObservationIgnored private var eventsHeard: (() -> Void)?

    /// iOS opened the app in the background with news of the downloads (one finished or stopped with the app closed):
    /// the session is made again to hear it, and the ones waiting started, so the next goes on with the app closed
    /// too (they stayed "Waiting" until the app was next opened). iOS is told once that's done (`finishEvents`).
    func backgroundEvents(_ identifier: String, _ done: @escaping () -> Void) {
        guard identifier == Self.sessionID else { done(); return }
        eventsHeard?()
        eventsHeard = done
        _ = session
        start()
    }

    /// Every message about the downloads has come: iOS is told so once the downloads started meanwhile have their
    /// requests (twenty seconds at most: iOS allows about thirty).
    fileprivate func finishEvents() {
        guard let done = eventsHeard else { return }
        eventsHeard = nil
        Task {
            var waited = 0
            while self.underWay > 0 && waited < 200 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 1
            }
            done()
        }
    }
    #endif
}

// Read field by field, so a field added later never loses the list of downloads.
extension DriveDownloads.Item {
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        file = try c.decode(String.self, forKey: .file)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        // The film's or show's name, shown without its year (downloads kept from before names were cleaned too).
        name = try TitleText.withoutYear(c.decodeIfPresent(String.self, forKey: .name) ?? title)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        poster = try c.decodeIfPresent(String.self, forKey: .poster)
        bytes = try c.decodeIfPresent(Int64.self, forKey: .bytes) ?? 0
        done = try c.decodeIfPresent(Int64.self, forKey: .done) ?? 0
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "waiting"
        error = try c.decodeIfPresent(String.self, forKey: .error)
        until = try c.decodeIfPresent(Double.self, forKey: .until)
    }
}

extension DriveDownloads: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let f = downloadTask.taskDescription else { return }
        let mime = downloadTask.response?.mimeType
        MainActor.assumeIsolated {
            // A kind of file Apple's player can't open, which its name and Drive's listing didn't show: stopped at
            // once, before the rest of it is asked of Google.
            if DriveStream.unplayable(mime) != nil, tasks[f] === downloadTask {
                tasks[f] = nil
                resumed.remove(f)
                cancelledHere[downloadTask.taskIdentifier] = downloadTask
                downloadTask.cancel()
                Self.dropResume(f)
                update(f) { $0.state = "failed"; $0.error = Self.cantOpen; $0.done = 0 }
                save()
                startWaiting()
                return
            }
            // Shown in whole percents, not at every chunk.
            let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : (item(f)?.bytes ?? 0)
            if let had = item(f), had.state == "downloading", total > 0, had.bytes == total,
               (totalBytesWritten - had.done) * 100 < total { return }
            update(f) { i in
                i.done = totalBytesWritten
                if totalBytesExpectedToWrite > 0 { i.bytes = totalBytesExpectedToWrite }
                i.state = "downloading"
            }
        }
    }

    /// A download made from resume data has started again: from where (nothing, when Google sent the whole file again).
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                                expectedTotalBytes: Int64) {
        guard let f = downloadTask.taskDescription else { return }
        MainActor.assumeIsolated {
            guard let had = item(f), tasks[f] === downloadTask else { return }
            Diagnostics.shared.notePlayback(fileOffset > 0
                ? "Downloads: \(had.title) went on from \(ByteCountFormatter.string(fromByteCount: fileOffset, countStyle: .file)), not from the start"
                : "Downloads: \(had.title) couldn’t go on from where it stopped (Google sent it from the start)")
            update(f) { i in
                i.done = fileOffset
                if expectedTotalBytes > 0 { i.bytes = expectedTotalBytes }
                i.state = "downloading"
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let f = downloadTask.taskDescription else { return }
        let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let sent = (200...299).contains(code)
        // (The session's queue is the main one.) Read and moved now: the system deletes the file when this returns.
        MainActor.assumeIsolated {
            // An older request for it, since replaced by another (picked up again, removed and added back): not this.
            let current = tasks[f] == nil || tasks[f] === downloadTask
            let target = DriveDownloads.localFile(f)
            var moved = false
            var refused: String?
            var why = ""
            if sent {
                // Removed as it finished: not kept, where nothing would list it or count its space.
                if current, item(f) != nil {
                    try? FileManager.default.removeItem(at: target)
                    moved = (try? FileManager.default.moveItem(at: location, to: target)) != nil
                }
            } else if code != 0 {
                // Google's answer says why (its daily limit, a file that's gone): read before the system deletes it.
                let small = ((try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.intValue ?? 0) < 65_536
                var body: Data?
                if small { body = try? Data(contentsOf: location) }
                refused = GoogleDrive.failure(code, body).message
                why = GoogleDrive.reason(body)
            }
            guard current else { return }
            let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value ?? 0
            if tasks[f] === downloadTask { tasks[f] = nil }
            let wentOn = resumed.remove(f) != nil
            guard item(f) != nil else { startWaiting(); return }
            // A file Google flagged: asked for again from the start with that acknowledged (`flagged`).
            if !sent, why == "cannotDownloadAbusiveFile", !flagged.contains(f) {
                flagged.insert(f)
                Self.dropResume(f)
                update(f) { $0.state = "waiting"; $0.done = 0 }
                save()
                spawn(f)
                return
            }
            // Once more from the start, with a fresh sign-in, when Google refused the one it carried (it ran out on the
            // way), or refused what a download going on from where it stopped asked for (that may be out of date).
            if code == 401 || (wentOn && !sent && code != 0), !retried.contains(f) {
                retried.insert(f)
                Self.dropResume(f)
                update(f) { $0.state = "waiting"; $0.done = 0 }
                save()
                if code == 401 { GoogleDrive.dropToken() }
                spawn(f)
                return
            }
            retried.remove(f)
            update(f) { i in
                if moved { i.state = "ready"; i.bytes = size; i.done = size; i.error = nil; i.until = nil } else {
                    i.state = "failed"; i.error = refused ?? (sent ? "The download couldn’t be kept on this device." : "The download stopped.")
                }
            }
            if moved { Self.dropResume(f) }
            save()
            startWaiting()
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let f = task.taskDescription else { return }
        let ns = error as NSError
        let resume = ns.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let cancelled = ns.code == NSURLErrorCancelled
        let received = task.countOfBytesReceived
        // Whether Google's answer named the file's version (iOS can go on from where a download stopped only then).
        let versioned = (task.response as? HTTPURLResponse).map {
            $0.value(forHTTPHeaderField: "ETag") != nil || $0.value(forHTTPHeaderField: "Last-Modified") != nil
        }
        MainActor.assumeIsolated {
            let wasCurrent = tasks[f] === task
            if wasCurrent {
                tasks[f] = nil
                resumed.remove(f)
            }
            // Stopped by the app itself: what stopped it says what's next (removed, a kind it can't play, the cellular rule).
            if cancelled, let mine = cancelledHere[task.taskIdentifier], mine === task {
                cancelledHere[task.taskIdentifier] = nil
                return
            }
            guard let had = item(f) else { return }
            // An older request for it, since replaced by one under way: nothing more to it.
            guard wasCurrent || tasks[f] == nil else { return }
            // What it had received, kept to go on from (also while its next start is getting a sign-in: it then goes
            // on from there).
            if let resume {
                keepResume(resume, for: f)
            } else if received > 0 {
                let why = versioned == false ? " (Google’s answer named no version of the file)" : ""
                Diagnostics.shared.notePlayback("Downloads: \(had.title) stopped at \(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) with nothing to go on from\(why); it starts again from the beginning")
            }
            guard !starting.contains(f) else { return }
            // Stopped by the system (the app swiped away, which iOS says as the app next opens): picked up again.
            if cancelled {
                update(f) { i in
                    i.state = "waiting"
                    if resume == nil { i.done = 0 }
                }
                save()
                startWaiting()
                return
            }
            update(f) { i in
                i.state = "failed"; i.error = error.localizedDescription
                if resume == nil { i.done = 0 }
            }
            save()
            startWaiting()
        }
    }

    #if os(iOS)
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { finishEvents() }
    }
    #endif
}

// MARK: - Settings → Watch → Downloads

struct DownloadsView: View {
    private let downloads = DriveDownloads.shared
    @State private var cellular = DriveDownloads.cellular

    var body: some View {
        Form {
            Section {
                PageLink("Add Downloads") { DownloadPicker() }
                    .disabled(!GoogleDrive.signedIn)
                // (Not on a Mac: it has no cellular data to use.)
                #if !os(macOS)
                Toggle("Use Cellular Data", isOn: $cellular)
                    .onChange(of: cellular) { _, v in DriveDownloads.cellular = v }
                #endif
                LabeledContent("Space Used", value: ByteCountFormatter.string(fromByteCount: downloads.usedBytes, countStyle: .file))
            } footer: {
                Text(GoogleDrive.signedIn ? "Downloads play with no connection when Play is set to play on this device. They carry on with the app closed."
                                          : "Sign in to Google Drive in Settings → Watch to download.")
            }
            if !downloads.items.isEmpty {
                Section("Downloads") {
                    ForEach(downloads.items) { i in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(i.name).font(.body)
                            if let d = i.detail { Text(d).font(.caption).foregroundStyle(.secondary) }
                            switch i.state {
                            case "ready":
                                HStack(spacing: 6) {
                                    Text(ByteCountFormatter.string(fromByteCount: i.bytes, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                                    // Kept before such files stopped being offered: Apple's player can't open it.
                                    if downloads.cantPlayCopy(i.file) {
                                        Text("Can’t play here").font(.caption).foregroundStyle(Palette.attention)
                                    }
                                }
                            case "failed":
                                HStack {
                                    Text(i.error ?? "Didn’t download.").font(.caption).foregroundStyle(Palette.attention)
                                    Spacer()
                                    if !i.cantPlay { Button("Try Again") { downloads.retry(i.file) }.font(.caption) }
                                }
                            default:
                                ProgressView(value: i.bytes > 0 ? Double(i.done) / Double(i.bytes) : 0)
                                Text(progress(i)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { Button("Remove", role: .destructive) { downloads.remove(i.file) } }
                        .contextMenu { Button("Remove", role: .destructive) { downloads.remove(i.file) } }
                    }
                }
            }
        }
        .familyFormStyle()
        .navigationTitle("Downloads")
        .inlineTitle()
    }

    /// "4.2 GB of 30 GB", "Waiting", or "Waiting · 25 GB of 30 GB" for one that goes on from there.
    private func progress(_ i: DriveDownloads.Item) -> String {
        let amount = i.bytes > 0 ? "\(ByteCountFormatter.string(fromByteCount: i.done, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: i.bytes, countStyle: .file))" : nil
        if i.state == "waiting" { return amount.map { "Waiting · \($0)" } ?? "Waiting" }
        return amount ?? "Starting"
    }
}

/// The Drive library, to pick what to download: films, and a show's seasons and episodes.
private struct DownloadPicker: View {
    private let library = DriveLibrary.shared
    private let downloads = DriveDownloads.shared
    @State private var movies: [Title] = []
    @State private var shows: [Title] = []
    @State private var loaded = false
    /// What's typed in the search field (iPhone and iPad): only the films and shows with it in their names are listed.
    @State private var query = ""
    /// Films Apple's player can't open (MKV and the like): nothing to download.
    @State private var tvOnly: Set<String> = []

    private func matching(_ list: [Title]) -> [Title] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? list : list.filter { $0.title.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        let foundMovies = matching(movies)
        let foundShows = matching(shows)
        Form {
            if movies.isEmpty && shows.isEmpty && !loaded {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if movies.isEmpty && shows.isEmpty {
                Text(library.error ?? "Nothing in the Drive library yet. Open Watch once to read Google Drive.")
                    .foregroundStyle(.secondary)
            }
            if !foundMovies.isEmpty {
                Section("Movies") {
                    ForEach(foundMovies) { t in
                        if let p = t.play {
                            let file = String(p.key.dropFirst(6))
                            DownloadRow(file: file, title: p.title, name: t.title, detail: nil, poster: t.poster, tvOnly: tvOnly.contains(file))
                        }
                    }
                }
            }
            if !foundShows.isEmpty {
                Section("TV Shows") {
                    ForEach(foundShows) { t in
                        PageLink(t.title, named: true) { ShowDownloads(show: t) }
                    }
                }
            }
        }
        .familyFormStyle()
        .navigationTitle("Add Downloads")
        .inlineTitle()
        #if os(iOS)
        // Find a film or show by name, instead of scrolling the whole library.
        .pageSearch(text: $query, prompt: "Movies and TV Shows")
        .overlay {
            if !(movies.isEmpty && shows.isEmpty) && foundMovies.isEmpty && foundShows.isEmpty {
                EmptyState(symbol: "magnifyingglass", title: "No Results", message: "Nothing in Movies or TV Shows matches “\(query)”.")
            }
        }
        #endif
        .task {
            // Nothing kept here yet: Drive is read now, with the spinner meanwhile. (Watch reads it only while Drive is
            // its library: with the TV's chosen, this page stayed empty whatever was opened.)
            let nothing = library.titleCount == 0
            if nothing { await library.refresh() }
            await fill()
            loaded = true
            // What's kept shows at once. Drive is read again behind it (at most every ten minutes), and the lists
            // filled again from what it found: a film added since is here to download.
            guard !nothing else { return }
            let before = library.updated
            await library.refresh()
            if library.updated != before, !Task.isCancelled { await fill(shown: true) }
        }
    }

    /// The kept library's films and shows, into the lists: the first films, then the shows, then the rest of the
    /// films. [shown]: the lists are on the page already, so each is replaced whole once it's read (not cut back to
    /// its first films meanwhile).
    private func fill(shown: Bool = false) async {
        var films: [Title] = (try? await library.library(place: "movies", sort: "title", unwatched: false, genre: nil, q: nil, offset: 0, limit: 120).items) ?? []
        if !shown {
            movies = films
            tvOnly = DriveDownloads.unplayable(among: Self.files(films))
        }
        var all: [Title] = []
        var offset = 0
        while let page = try? await library.library(place: "shows", sort: "title", unwatched: false, genre: nil, q: nil, offset: offset, limit: 120), !page.items.isEmpty {
            all += page.items; offset += page.items.count
            if offset >= page.count { break }
        }
        shows = all
        offset = films.count
        while let page = try? await library.library(place: "movies", sort: "title", unwatched: false, genre: nil, q: nil, offset: offset, limit: 120), !page.items.isEmpty {
            films += page.items; offset += page.items.count
            if !shown { movies = films }
            if offset >= page.count { break }
        }
        movies = films
        tvOnly = DriveDownloads.unplayable(among: Self.files(films))
    }

    /// The films' files.
    private static func files(_ list: [Title]) -> [String] {
        list.compactMap { $0.play.map { String($0.key.dropFirst(6)) } }
    }
}

private struct ShowDownloads: View {
    let show: Title
    private let downloads = DriveDownloads.shared
    @State private var details: TitleDetails?
    @State private var picked = 0
    @State private var episodes: [Episode] = []
    @State private var loading = true
    @State private var failed: String?
    /// Episodes Apple's player can't open (MKV and the like): nothing to download.
    @State private var tvOnly: Set<String> = []

    private static func file(_ e: Episode) -> String { String(e.key.dropFirst(6)) }

    var body: some View {
        // The ones that can be kept here (Download All leaves out the ones Apple's player can't open).
        let keepable = episodes.filter { !tvOnly.contains(Self.file($0)) }
        Form {
            if loading && episodes.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
            } else if let failed, episodes.isEmpty {
                Text(failed).foregroundStyle(Palette.attention)
            }
            if let seasons = details?.seasons, seasons.count > 1 {
                Picker("Season", selection: $picked) {
                    ForEach(Array(seasons.enumerated()), id: \.offset) { i, s in Text(s.name).tag(i) }
                }
            }
            if !episodes.isEmpty {
                if !keepable.isEmpty {
                    Section {
                        Button("Download All \(keepable.count)") {
                            // Another season just picked, its episodes not here yet: these rows are still the season
                            // shown before, and aren't what was asked for.
                            guard !loading else { return }
                            for e in keepable { add(e) }
                        }
                        .disabled(keepable.allSatisfy { downloads.item(Self.file($0)) != nil })
                    }
                }
                Section {
                    ForEach(episodes) { e in
                        DownloadRow(file: Self.file(e), title: e.playTitle, name: show.title,
                                    detail: [e.code, e.name].compactMap { $0 }.joined(separator: " · "), poster: show.poster,
                                    tvOnly: tvOnly.contains(Self.file(e)))
                    }
                }
            }
        }
        .familyFormStyle()
        .navigationTitle(show.title)
        .inlineTitle()
        .task {
            do {
                details = try await DriveLibrary.shared.title(show.id)
            } catch {
                failed = error.localizedDescription
                loading = false
                return
            }
            // The season the show is at: picking it reads its episodes (below); the one already picked is read here.
            let start = details?.season ?? 0
            if picked != start { picked = start } else { await load() }
        }
        .onChange(of: picked) { _, _ in Task { await load() } }
    }

    private func load() async {
        guard let s = details?.seasons?[safe: picked] else {
            loading = false
            if details != nil { failed = "No episodes in \(show.title)." }
            return
        }
        loading = true
        do {
            let list = try await DriveLibrary.shared.episodes(show: show.id, season: s.id).episodes
            // Another season picked meanwhile: its own read shows instead.
            guard details?.seasons?[safe: picked]?.id == s.id else { return }
            tvOnly = DriveDownloads.unplayable(among: list.map(Self.file))
            episodes = list
            failed = list.isEmpty ? "No episodes in \(s.name)." : nil
        } catch {
            guard details?.seasons?[safe: picked]?.id == s.id else { return }
            episodes = []
            failed = error.localizedDescription
        }
        loading = false
    }

    private func add(_ e: Episode) {
        downloads.add(file: Self.file(e), title: e.playTitle, name: show.title,
                      detail: [e.code, e.name].compactMap { $0 }.joined(separator: " · "), poster: show.poster)
    }
}

#if os(iOS)
/// "Download" in a film's or an episode's own menu (iPhone and iPad): keeps the one file [play] plays on this device, to
/// watch with no connection, or removes the copy that's here (Settings → Watch → Downloads lists them). Nothing when
/// it isn't one file in Google Drive, Google Drive isn't signed in here, or it's a kind of file Apple's player can't
/// open (MKV and the like: the copy would never play here).
struct DownloadMenuItem: View {
    var play: PlayAction
    /// The film or show, for the list of downloads; and for an episode, which one ("S2 E4 · Name").
    var name: String
    var detail: String? = nil
    var poster: String? = nil
    private let downloads = DriveDownloads.shared

    /// Whether what [play] plays can be kept here at all (or, kept already, removed).
    @MainActor static func offered(_ play: PlayAction) -> Bool {
        guard play.isDrive, play.latest != true, GoogleDrive.signedIn else { return false }
        let file = String(play.key.dropFirst(6))
        return DriveDownloads.shared.item(file) != nil || DriveDownloads.playable(file)
    }

    var body: some View {
        if Self.offered(play) {
            let file = String(play.key.dropFirst(6))
            if downloads.item(file) == nil {
                Button("Download") { downloads.add(file: file, title: play.title, name: name, detail: detail, poster: poster) }
            } else {
                Button("Remove Download", role: .destructive) { downloads.remove(file) }
            }
        }
    }
}
#endif

private struct DownloadRow: View {
    let file: String
    let title: String
    let name: String
    let detail: String?
    let poster: String?
    /// A kind of file Apple's player can't open (MKV and the like): it plays on a TV, and isn't downloaded.
    var tvOnly = false
    private let downloads = DriveDownloads.shared

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                if let d = detail, !d.isEmpty { Text(d).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            let kept = downloads.item(file)
            if kept?.state == "ready" {
                Text("Downloaded").font(.caption).foregroundStyle(.secondary)
            } else if kept?.state == "downloading" || kept?.state == "waiting" {
                ProgressView().controlSize(.small)
            } else if tvOnly || kept?.cantPlay == true {
                Text("TV only").font(.caption).foregroundStyle(.secondary)
            } else if kept?.state == "failed" {
                Button("Try Again") { downloads.retry(file) }
            } else {
                Button("Download") { downloads.add(file: file, title: title, name: name, detail: detail, poster: poster) }
            }
        }
    }
}
