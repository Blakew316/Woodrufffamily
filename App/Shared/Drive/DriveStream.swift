import Foundation
import AVFoundation
import UniformTypeIdentifiers
import os
import WoodruffKit

/// Every Drive stream's work, one thing at a time: the player's requests, Google's answers and what's fetched ahead.
private let streamQueue = DispatchQueue(label: "woodruff.drive-stream", qos: .userInitiated)

/// One session for every Drive stream, so the connection to Google opened when a title's page opens (or by the
/// last film) is the one the player uses. Nothing is kept in the URL cache: a film's parts would only fill the disk.
private let streamSession: URLSession = {
    let q = OperationQueue()
    q.underlyingQueue = streamQueue
    q.maxConcurrentOperationCount = 1
    let config = URLSessionConfiguration.default
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    // Google can take a while to start sending from deep inside a big film: waited for, rather than given up on.
    config.timeoutIntervalForRequest = 45
    config.httpMaximumConnectionsPerHost = 6
    return URLSession(configuration: config, delegate: StreamRouter.shared, delegateQueue: q)
}()

/// Plays a Drive video in Apple's player straight from Google: the player asks for the parts it needs (where it
/// starts, wherever it's moved to) and each part is fetched with a current Google token, so a film longer than the
/// token's hour keeps playing. The start of the file can be fetched ahead, when the title's page opens, so the
/// player has it as soon as Play is pressed.
final class DriveStream: NSObject {
    let fileID: String
    private let loader: Loader

    /// [name] is the film's title, for the Macs' log.
    init(fileID: String, name: String = "") {
        self.fileID = fileID
        loader = Loader(fileID: fileID, name: name)
        super.init()
    }

    deinit {
        let l = loader
        streamQueue.async { l.cancelAll() }
    }

    /// What Google said when it refused this file for good, if it did (its daily limit for the file, say).
    func refusalNow() -> String? { loader.notes.refusal }

    /// Whether what Google refused it with was its daily limit.
    func overLimitNow() -> Bool { loader.notes.overLimit }

    /// Whether the start fetched ahead turned out to be another file's (the film was saved over in Drive since), and
    /// Apple's player's requests and the app's own player's reads were turned away for it: the film is opened again on
    /// a new stream, which asks Google for its start itself, rather than said to be one that can't be played.
    func savedOverNow() -> Bool { loader.notes.savedOver }

    /// The file's size once Google has said, and the fastest the film has arrived here (megabits a second; 0 when
    /// not enough of it has been timed yet).
    func sizeNow() -> Int64? { loader.notes.size }
    func fastestNow() -> Double { loader.notes.fastest }

    /// An asset for the player (this object must be kept while it plays).
    func asset() -> AVURLAsset {
        // A scheme of its own, so the player asks this object instead of fetching it itself.
        let asset = AVURLAsset(url: URL(string: "gdrive-stream://file/\(fileID).mp4")!)
        asset.resourceLoader.setDelegate(loader, queue: streamQueue)
        return asset
    }

    /// What the player is waiting for, in words (`Loader.waitingNow`), handed to [then] on the main thread.
    func waiting(_ then: @escaping @MainActor (String) -> Void) {
        let l = loader
        streamQueue.async {
            let words = l.waitingNow()
            DispatchQueue.main.async { MainActor.assumeIsolated { then(words) } }
        }
    }

    /// What it has asked Google for so far, been sent and handed to the player ("3.2 GB in 61 requests, 3.2 GB sent,
    /// 3.1 GB to the player, 130 MB kept at most"), for the Macs' log.
    func askedNow() -> String { loader.notes.tally }

    /// How many of Apple's player's requests were made while it read this film from two places far apart: requests
    /// open 64 MB or more from each other at that moment. A film read the usual way makes none (The Hunger Games on a
    /// Mac: 56 requests in six minutes, none of them; the same on an iPad simulator); on one iPad the same film made
    /// 410 in a few minutes, two places 542 MB apart, was handed 822 MB for 286 MB of film, and stopped for good.
    func farAsksNow() -> Int { loader.notes.farAsks }

    /// Whether the player has been waiting on Google for [seconds] or more: something it asked for isn't held and
    /// nothing has been handed to it since. A film that stands still while this is false has everything it asked for:
    /// it's the player that stopped, not the connection.
    func waitingOnGoogleNow(for seconds: Double = 5) -> Bool { loader.notes.owedFor >= seconds }

    /// Whether the player is owed anything at this moment: something it asked for that isn't held yet. A film that
    /// stops to wait while this is false wasn't waiting for the connection.
    func owingNow() -> Bool { loader.notes.owedFor > 0 }

    /// Whether the film is arriving soundly: Google has said how big it is and sent some of it, nothing asked for is
    /// overdue, and neither Google nor the connection has failed in the last seconds. A film that stops in Apple's
    /// player while this is true wasn't stopped by the connection: it's the player's trouble with the film. (A stream
    /// that has brought nothing yet, one just made for a film opened again, can't be called sound.)
    func soundNow() -> Bool {
        // A failure stands until something has arrived after it, however long ago it was: a film whose connection
        // failed while nobody was looking (the iPad locked, a call) had no request open and no failure "in the last
        // seconds" when it was looked at again, and was handed to the app's own player, and kept for it, for a
        // failure that was the connection's.
        if let then = loader.failure.broughtAtLast, broughtNow() <= then { return false }
        return recentFailure == nil && refusalNow() == nil && !waitingOnGoogleNow() && sizeNow() != nil && broughtNow() > 0
    }

    /// How much of the film Google has sent so far (bytes; only ever more): while a film stands still, this going up
    /// says it's waiting for a slow connection, not frozen (`FilmFreeze`). Not what the player was handed: a player
    /// that has stopped can go on asking and be handed the same kept parts again, which brings the film no further.
    func broughtNow() -> Int64 { loader.notes.brought }

    /// Whether the player is hopping between two places in the film all the time (its sound and its picture, stored
    /// far apart): some hundreds of requests made while it read from both.
    func hoppingNow() -> Bool { loader.notes.hopping }

    /// The memory is short: less of the film is kept from here on.
    func shrink() {
        let l = loader
        streamQueue.async { l.shrink() }
    }

    /// The memory has been fine for a while since: as much is kept as at the start again.
    func grow() {
        let l = loader
        streamQueue.async { l.grow() }
    }

    /// The app's own player has read the file's index and keeps it (`FilmIndexFile`): Apple's reader, which read it,
    /// isn't answered any more, so nothing more of the film is fetched on its account.
    func indexRead() {
        let l = loader
        streamQueue.async { l.dropPlayerRequests() }
    }

    /// The file's size and every part of it held now: its start and its index, wherever Apple's reader looked.
    func heldNow() async -> (total: Int64, parts: [(offset: Int64, data: Data)]) {
        let l = loader
        return await withCheckedContinuation { waiting in
            streamQueue.async { waiting.resume(returning: l.held()) }
        }
    }

    /// Why the last part couldn't be fetched, in the last few seconds: Google's reason or the connection's (the
    /// player passes on only a number, "OSStatus -1001").
    var recentFailure: Error? { loader.failure.recent(within: 20) }

    /// Gets a token that will last the film's start and fetches the file's first part, kept for a while for the
    /// player. Asked again for the same file, it does nothing. (Its index too, when that was further on, until a page
    /// opened without Play being pressed cost up to 9 MB: nothing more than the start is fetched now.)
    static func prefetch(fileID: String) {
        Task {
            // One that lasts: the film's first minutes then never wait for a new sign-in.
            guard let token = try? await GoogleDrive.token(minLife: 2700) else { return }
            streamQueue.async { Prefetch.start(fileID, token: token) }
        }
    }

    /// Why Apple's player can't open a file Drive says is of this type, or nil when it can.
    static func unplayable(_ mime: String?) -> String? {
        guard let m = mime?.lowercased() else { return nil }
        let bad = ["video/x-matroska", "video/webm", "video/x-msvideo", "video/avi", "video/msvideo", "video/x-ms-wmv",
                   "video/x-ms-asf", "video/x-flv", "video/mp2t", "video/ogg"]
        guard bad.contains(where: { m.hasPrefix($0) }) else { return nil }
        return "Apple’s player can’t open this kind of file (MKV, AVI or WebM). Play it on a TV instead."
    }

    /// The file's type as Google sent it (nil when it didn't say).
    fileprivate static func mime(_ response: URLResponse) -> String? {
        response.mimeType.flatMap { $0.hasPrefix("application/octet-stream") ? nil : $0 }
    }

    /// The whole file's size from "bytes a-b/total".
    fileprivate static func total(_ response: URLResponse) -> Int64? {
        guard let range = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range") else { return nil }
        return range.split(separator: "/").last.flatMap { Int64($0) }
    }

    fileprivate static func fill(_ info: AVAssetResourceLoadingContentInformationRequest, total: Int64, mime: String?) {
        info.contentType = UTType(mimeType: mime ?? "video/mp4")?.identifier ?? UTType.mpeg4Movie.identifier
        info.contentLength = total
        info.isByteRangeAccessSupported = true
    }
}

/// The app's own player (`FilmPlayer`) reads the film through the same pieces Apple's player is answered from: each
/// of its tracks straight on from its own place.
extension DriveStream: FilmBytes {
    func read(from offset: Int64, count: Int, lane: Int, then: @escaping (Result<Data, Error>) -> Void) {
        let l = loader
        streamQueue.async { l.read(from: offset, count: count, lane: lane, then: then) }
    }

    func forgetReads() {
        let l = loader
        streamQueue.async { l.forgetReads() }
    }

    func done(lane: Int) {
        let l = loader
        streamQueue.async { l.done(lane: lane) }
    }
}

/// Why a stream's last part couldn't be fetched, and when: set on the stream queue, read from the main thread.
private final class LastFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?
    private var at = Date.distantPast
    private var brought: Int64?

    /// [e], with how much Google had sent of the film by then ([brought]).
    func set(_ e: Error, brought: Int64) {
        lock.lock(); error = e; at = Date(); self.brought = brought; lock.unlock()
    }

    /// How much Google had sent when the last failure came; nil when nothing has failed.
    var broughtAtLast: Int64? { lock.lock(); defer { lock.unlock() }; return brought }

    /// The last one, if it was within [within] seconds.
    func recent(within: TimeInterval) -> Error? {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(at) < within ? error : nil
    }
}

/// Something waiting on one of the session's tasks.
private protocol StreamTask: AnyObject {
    func received(_ task: URLSessionDataTask, response: URLResponse, _ answer: @escaping (URLSession.ResponseDisposition) -> Void)
    func received(_ task: URLSessionDataTask, data: Data)
    func completed(_ task: URLSessionTask, error: Error?)
}

/// Hands each of the session's answers to whoever asked (on the stream queue).
private final class StreamRouter: NSObject, URLSessionDataDelegate {
    static let shared = StreamRouter()
    /// By task; only touched on the stream queue.
    var handlers: [Int: StreamTask] = [:]

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let h = handlers[dataTask.taskIdentifier] else { completionHandler(.cancel); return }
        h.received(dataTask, response: response, completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handlers[dataTask.taskIdentifier]?.received(dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        handlers.removeValue(forKey: task.taskIdentifier)?.completed(task, error: error)
    }
}

/// The start of files fetched ahead of Play, kept for a while. Only touched on the stream queue.
private enum Prefetch {
    struct Entry { var total: Int64; var mime: String?; var head: Data; var at: Date }

    static var cache: [String: Entry] = [:]
    /// Files being fetched ahead, and what's waiting for them (the player's first requests).
    static var waiting: [String: [() -> Void]] = [:]

    static let headBytes: Int64 = 1 << 20

    static func start(_ id: String, token: String) {
        if let e = cache[id], Date().timeIntervalSince(e.at) < 1800 { return }
        guard waiting[id] == nil else { return }
        waiting[id] = []
        // The player waits for it until it has come or failed (its request gives up after a few seconds without a
        // word from Google): let go of sooner, after five seconds as it was, the player asked Google for the same
        // start again whenever Google took longer than that to answer.
        PartFetch.run(id, token: token, from: 0, count: headBytes) { head in
            if let head, head.total > 0 {
                Prefetch.cache[id] = Entry(total: head.total, mime: head.mime, head: head.data, at: Date())
                Prefetch.trim()
            }
            Prefetch.release(id)
        }
    }

    /// True when [id] is being fetched ahead: [then] runs once it has been (or it's given up).
    static func wait(_ id: String, then: @escaping () -> Void) -> Bool {
        guard waiting[id] != nil else { return false }
        waiting[id]?.append(then)
        return true
    }

    static func release(_ id: String) {
        guard let w = waiting.removeValue(forKey: id) else { return }
        w.forEach { $0() }
    }

    /// The eight most recent files only (a megabyte each): going back to a title's page a moment later doesn't
    /// fetch its start again.
    static func trim() {
        while cache.count > 8, let oldest = cache.min(by: { $0.value.at < $1.value.at })?.key { cache[oldest] = nil }
    }
}

/// One part of a file fetched ahead.
private final class PartFetch: StreamTask {
    struct Got { let total: Int64; let mime: String?; let data: Data }
    private let count: Int64
    private let done: (Got?) -> Void
    private var data = Data()
    private var total: Int64 = 0
    private var mime: String?
    private var delivered = false

    private init(count: Int64, done: @escaping (Got?) -> Void) {
        self.count = count
        self.done = done
    }

    static func run(_ id: String, token: String, from: Int64, count: Int64, done: @escaping (Got?) -> Void) {
        var r = URLRequest(url: GoogleDrive.mediaURL(id))
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("bytes=\(from)-\(from + count - 1)", forHTTPHeaderField: "Range")
        r.timeoutInterval = 8
        let f = PartFetch(count: count, done: done)
        let t = streamSession.dataTask(with: r)
        StreamRouter.shared.handlers[t.taskIdentifier] = f
        t.resume()
    }

    func received(_ task: URLSessionDataTask, response: URLResponse, _ answer: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 else { answer(.cancel); return }
        total = DriveStream.total(response) ?? (code == 200 ? max(0, response.expectedContentLength) : 0)
        mime = DriveStream.mime(response)
        answer(.allow)
    }

    func received(_ task: URLSessionDataTask, data more: Data) {
        data.append(more)
        // Google sending more than asked for (the whole file): only what was asked for is kept.
        if Int64(data.count) >= count {
            data = Data(data.prefix(Int(count)))
            task.cancel()
            deliver(true)
        }
    }

    func completed(_ task: URLSessionTask, error: Error?) { deliver(error == nil) }

    private func deliver(_ ok: Bool) {
        guard !delivered else { return }
        delivered = true
        done(ok && total > 0 && !data.isEmpty ? Got(total: total, mime: mime, data: data) : nil)
    }
}

/// What a stream has asked Google for, been sent and handed to the player, and what Google said if it refused the
/// file. Written on the stream queue and read from the main thread, which never waits for the stream queue: the
/// player's own calls run there, and the main thread waiting on it could leave the app not answering.
private final class StreamNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var requests = 0
    private var asked: Int64 = 0
    private var sent: Int64 = 0
    private var handed: Int64 = 0
    private var most: Int64 = 0
    /// Every part asked of Google so far, and how much of what was asked had been asked for before.
    private var askedFor = ByteRanges()
    private var twice: Int64 = 0
    /// Pieces asked for at a place that didn't carry on from the last one, the player's requests and how many of
    /// them it dropped, and the most places it read from at once (and how far apart the furthest two were).
    private var starts = 0
    private var wanted = 0
    private var dropped = 0
    private var mostPlaces = 0
    private var widest: Int64 = 0
    /// The player's requests for a set length (not "to the end"), those made while it read from two places, and
    /// those of them made while the two were 64 MB or more apart.
    private var fixed = 0
    private var apart = 0
    private var far = 0
    /// Pieces put into files, and whether one couldn't be.
    private var files = 0
    private var filesFailed = false
    /// What the app's own player has read: how many runs, and their bytes.
    private var runs = 0
    private var read: Int64 = 0
    private var refused: String?
    private var limit = false
    /// The start fetched ahead was another file's (`Loader.startWasAnother`).
    private var another = false
    /// The file's size, once Google has said.
    private var whole: Int64?
    /// Since when the request that has waited longest has waited for a part that isn't held (`Loader.settle`).
    private var owedSince: Date?
    /// What arrived in each of the last seconds, and the most that arrived in any three seconds running (bytes): how
    /// fast the connection brings the film when it's asked for all it can give.
    private var perSecond: [Int: Int64] = [:]
    private var second = 0
    private var bestThree: Int64 = 0

    /// Google is asked for the bytes from [lo] up to, not including, [hi].
    func asking(from lo: Int64, to hi: Int64) {
        lock.lock(); defer { lock.unlock() }
        requests += 1
        asked += hi - lo
        twice += askedFor.add(lo, hi)
    }
    /// A piece is asked for at a place that doesn't carry on from the last one.
    func freshStart() { lock.lock(); starts += 1; lock.unlock() }
    /// The player asked for something ([bounded]: a set length, not "to the end"); its requests are now at
    /// [positions].
    func playerAsked(at positions: [Int64], bounded: Bool) {
        let p = StreamKeep.places(positions, near: 16 << 20)
        lock.lock(); defer { lock.unlock() }
        wanted += 1
        if bounded { fixed += 1 }
        if p.count > 1 { apart += 1 }
        if p.count > 1, p.spread >= (64 << 20) { far += 1 }
        mostPlaces = max(mostPlaces, p.count)
        widest = max(widest, p.spread)
    }
    /// A piece went into a file ([ok]), or couldn't.
    func filed(_ ok: Bool) {
        lock.lock(); defer { lock.unlock() }
        if ok { files += 1 } else { filesFailed = true }
    }
    func playerDropped() { lock.lock(); dropped += 1; lock.unlock() }
    /// The app's own player was handed a run of [bytes].
    func readerGot(_ bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        runs += 1
        read += bytes
    }
    func got(_ bytes: Int64) {
        lock.lock(); defer { lock.unlock() }
        sent += bytes
        let now = Int(Date().timeIntervalSince1970)
        if now != second {
            // The three whole seconds before this one.
            bestThree = max(bestThree, (1...3).reduce(Int64(0)) { $0 + (perSecond[now - $1] ?? 0) })
            if perSecond.count > 30 { perSecond = perSecond.filter { $0.key >= now - 10 } }
            second = now
        }
        perSecond[now, default: 0] += bytes
    }
    func sized(_ bytes: Int64) { lock.lock(); whole = bytes; lock.unlock() }

    /// The file's size, and the fastest the film has arrived (megabits a second, over three seconds; 0 when no three
    /// seconds of it have been timed yet).
    var size: Int64? { lock.lock(); defer { lock.unlock() }; return whole }
    var fastest: Double { lock.lock(); defer { lock.unlock() }; return Double(bestThree) * 8 / 3 / 1_000_000 }
    func gave(_ bytes: Int64) { lock.lock(); handed += bytes; lock.unlock() }
    /// Since when the longest-waiting request has waited for a part that isn't held (nil: none is waiting).
    func owed(since: Date?) { lock.lock(); owedSince = since; lock.unlock() }
    /// How long the request that has waited longest has been waiting for Google (0: none is).
    var owedFor: Double { lock.lock(); defer { lock.unlock() }; return owedSince.map { Date().timeIntervalSince($0) } ?? 0 }
    func keeping(_ bytes: Int64) { lock.lock(); most = max(most, bytes); lock.unlock() }
    func refuse(_ why: String, limit isLimit: Bool) { lock.lock(); refused = why; limit = isLimit; lock.unlock() }

    /// How many times the player has asked while reading two places 64 MB or more apart.
    var farAsks: Int { lock.lock(); defer { lock.unlock() }; return far }

    /// Everything Google has sent: only ever more.
    var brought: Int64 { lock.lock(); defer { lock.unlock() }; return sent }

    var refusal: String? { lock.lock(); defer { lock.unlock() }; return refused }
    /// Google refused the file with its daily limit.
    var overLimit: Bool { lock.lock(); defer { lock.unlock() }; return limit }
    func startWasAnother() { lock.lock(); another = true; lock.unlock() }
    var savedOver: Bool { lock.lock(); defer { lock.unlock() }; return another }
    /// The player has asked this many times while reading from two places: a film stored the usual way is asked
    /// for a handful of times in all, one with its sound and picture far apart thousands of times a minute.
    var hopping: Bool { lock.lock(); defer { lock.unlock() }; return apart >= 500 }

    var tally: String {
        lock.lock(); defer { lock.unlock() }
        // (Put together a part at a time: one long sum of strings takes the compiler too long to check.)
        var text = "\(Self.size(asked)) in \(requests == 1 ? "1 request" : "\(requests) requests")"
        text += ", \(Self.size(sent)) sent, \(Self.size(handed)) to the player"
        if bestThree > 0 { text += String(format: ", up to %.0f Mb/s", Double(bestThree) * 8 / 3 / 1_000_000) }
        text += ", \(Self.size(most)) kept at most"
        text += ", \(Self.size(twice)) of it asked twice, \(starts) fresh starts"
        text += ", the player asked \(wanted) times (\(fixed) for a set length, \(apart) while reading two places"
        text += far > 0 ? ", \(far) of those far apart)" : ")"
        text += " and dropped \(dropped)"
        text += mostPlaces == 1 ? ", 1 place at once at most" : ", \(mostPlaces) places at once at most"
        if widest > 0 { text += " (\(Self.size(widest)) apart)" }
        text += ", \(files) pieces kept in files"
        if filesFailed { text += " until one couldn’t be written" }
        if runs > 0 { text += ", the app’s own player read \(Self.size(read)) in \(runs) runs" }
        return text
    }

    private static func size(_ bytes: Int64) -> String {
        bytes >= 1_000_000_000 ? String(format: "%.1f GB", Double(bytes) / 1e9) : String(format: "%.0f MB", Double(bytes) / 1e6)
    }
}

/// Answers each part of the film the player asks for: from what has already been fetched where it can, else from
/// Google. Everything here runs on the stream queue.
///
/// Google counts what the family's TVs and apps download together over a day (they share one set of Google keys;
/// its documentation gives a terabyte a day for a set of keys) and, once that is used up, refuses every film to all
/// of them until it clears: a real part of any film is refused, though a byte or two is still answered. How it
/// counts isn't published, so nothing is asked for that isn't used. The player drops what it asked for all the
/// time: it looks at many places as it opens a film, and stops and asks again from nearly the same place every time
/// it has read far enough ahead. So:
///
/// - Google is asked for one piece at a time, never for "everything from here to the end".
/// - A piece asked for is fetched whole and kept for a while, whether or not the player's request it was fetched
///   for is still wanted: when the player asks again from nearly the same place, it's answered from what's kept,
///   and nothing asked of Google goes unused.
/// - The first piece at a new place in the film is small; each one that carries straight on from the last is
///   twice it, so a film playing is few requests and a place only looked at costs little.
/// - The player reads from more than one place at a time (its picture and its sound each at their own). When more
///   is held than may be, what the film has gone past goes first and what a place is about to come to goes last
///   (`StreamKeep`), so no place's fetched-ahead piece is thrown away for another's and asked of Google again.
private final class Loader: NSObject, AVAssetResourceLoaderDelegate, StreamTask {
    let fileID: String
    /// The film's title, for the Macs' log.
    let name: String
    let notes = StreamNotes()
    /// Why the last piece couldn't be fetched, for the player's message (it passes on only a number).
    let failure = LastFailure()

    /// How big a piece is asked for, by how far along a straight read it is.
    private static let sizes: [Int64] = [4 << 20, 8 << 20, 16 << 20, 32 << 20, 64 << 20]
    /// How much of the film is kept in memory at most: a quarter of the memory the app may still take as the film
    /// opens, never less than three of the biggest pieces nor more than ten (ten on a Mac). One place being read
    /// needs the piece it's in and the one fetched ahead of it; the player reads its picture and its sound each at a
    /// place of their own, and what lies between two of them is still to come for the slower one. Three pieces
    /// (192 MB, as it was) left no room for a second place: each one's fetched-ahead piece pushed the other's out,
    /// and Google was asked for it again.
    private static func room() -> Int64 {
        let piece = sizes.last ?? (64 << 20)
        #if os(macOS)
        return 10 * piece
        #else
        let free = Int64(os_proc_available_memory())
        return min(max(free / 4, 3 * piece), 10 * piece)
        #endif
    }
    /// How much a request of the player's is handed at once from what's kept, and how fast after that (bytes a
    /// second). The player asks for "everything from here on" and lets the request go a moment later, once it has
    /// the next part it needed. Handed all that's kept as fast as memory allows, one film (its sound and picture
    /// stored far apart, so the player hopped between them seven times a second) was given 367 GB in three minutes,
    /// for a film that plays at 36 megabits a second, and the Apple TV had that to carry. With everything it asked
    /// for kept on the device (nothing asked of Google twice), that film still stopped 18 times in seven minutes.
    /// Paced, a request gets what it came for at once and the rest no faster than this: still several times faster
    /// than the heaviest film plays.
    private static let burst: Int64 = 4 << 20
    private static let pace: Double = 64 * 1_048_576
    /// How much of the film is kept in files at most, and the smallest piece worth a file of its own.
    /// Each kept piece is a file mapped into the app: it costs no memory, but it does take the app's address space,
    /// and an Apple TV or iPhone has far less of that than a Mac. With 3 GB allowed, a film stopped 35 minutes in
    /// with 1.7 GB kept: Apple's decoder was refused the room it asked for ("Cannot allocate memory") while 2 GB
    /// of memory stood free. Kept well under that there; the Mac keeps the 3 GB.
    /// (768 MB there didn't end it: a small film stopped the same way. 256 MB, until the Macs' log says what it is
    /// that runs out: `PlayCrumb.resources`.)
    #if os(macOS)
    private static let onDisk: Int64 = 3 << 30
    #else
    private static let onDisk: Int64 = 256 << 20
    #endif
    private static let worthFiling = 1 << 20
    /// Writing and removing the pieces' files, off the stream's own queue.
    private static let disk = DispatchQueue(label: "woodruff.drive-stream.files", qos: .utility)
    /// Where every film's pieces are kept, emptied once as the app starts (a film that ended with the app left its
    /// pieces behind); nil when the device's cache folder can't be used.
    private static let filmsFolder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        // (A film check's copy of the app has a folder of its own: emptying the family's would take the pieces from
        // under a film playing in the app itself.)
        let dir = caches.appendingPathComponent(GoogleDrive.checkURL == nil ? "FilmPieces" : "FilmPiecesCheck", isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        return dir
    }()
    /// A folder of its own for one film's pieces.
    private static func newFolder() -> URL? {
        guard let base = filmsFolder else { return nil }
        let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        return dir
    }
    /// How far behind a place still counts as where it is, and how close together two places are one.
    private static let behind: Int64 = 8 << 20
    private static let near: Int64 = 16 << 20
    /// How much of what's kept is handed to the player at a time.
    private static let slice: Int64 = 2 << 20
    /// From this far along a straight read, the next piece is asked for as soon as this one starts being read, so
    /// the film never waits for Google to start sending between pieces.
    private static let aheadFrom = 1
    /// How many pieces after the one being read are asked for ahead (`ahead`): on a Mac two (it keeps 3 GB); on an
    /// iPhone, iPad or Apple TV one, as what's kept there was sized for (`onDisk`, `room`): with two, the one furthest
    /// ahead was let go to make room as soon as it came, and asked of Google again, over and over.
    #if os(macOS)
    private static let aheadPieces = 2
    private static let fetchingAhead = 3
    #else
    private static let aheadPieces = 1
    private static let fetchingAhead = 2
    #endif
    /// Pieces being fetched at once, at most, before the one used longest ago that nobody is waiting for is let go.
    private static let fetchingAtMost = 4
    /// The same while the app's own player reads: its picture and its sound each have the piece they're in and the
    /// next one on the way.
    private static let fetchingAtMostOwn = 6
    /// The app's own player reading its sound far from its picture: the sound's pieces stay small (eight megabytes
    /// is minutes of sound). Near the picture, the picture's pieces hold the sound too.
    private static let soundStep = 1
    private static let nearPicture: Int64 = 128 << 20

    /// A piece of the film: asked of Google once, fetched whole and kept for a while.
    private final class Piece {
        let offset: Int64
        /// How many bytes were asked for (fewer once it's in, if the file ended first or Google stopped short).
        var asked: Int64
        /// How far along a straight read it is (an index into `sizes`).
        let step: Int
        var data = Data()
        /// The file its bytes are in once it's whole (`store`; they're then read from the file as they're needed),
        /// and whether it's being written there now.
        var file: URL?
        var storing = false
        /// Still being fetched: waiting for Google, for a sign-in or for another try.
        var fetching = true
        var task: URLSessionDataTask?
        /// When it was last asked of Google (for the Macs' log, when the film stops to wait for it).
        var sentAt: Date?
        var used = Date()
        /// Times it has been asked for again after a slow or dropped connection, and after Google was busy.
        var attempts = 0
        var busy = 0
        var signedInAgain = false
        /// Its last request said Google's flag on the file was acknowledged (`refused`).
        var acknowledged = false
        /// Times running a sign-in couldn't be had for it for want of the connection (`fetch`).
        var tokenTries = 0
        /// Google's refusal (its status and the reason it sent), read whole before anything is decided.
        var status = 0
        var body = Data()

        init(offset: Int64, asked: Int64, step: Int) {
            self.offset = offset
            self.asked = asked
            self.step = step
        }

        /// One past the last byte that has arrived, and one past the last byte asked for.
        var end: Int64 { offset + Int64(data.count) }
        var limit: Int64 { offset + asked }
    }

    /// One of the player's requests, and how far it has been answered.
    private final class Want {
        let request: AVAssetResourceLoadingRequest
        /// The next byte it's owed.
        var at: Int64
        /// One past the last byte it asked for, or nil when it asked for everything to the end of the file.
        let end: Int64?
        /// Whether it has been told what the file is (when it asked).
        var told = false
        /// How much it has been handed, when it may next be handed more (`pace`), and whether a later turn is
        /// already set for that.
        var handed: Int64 = 0
        /// (On the device's steady clock, `systemUptime`, as the turn set for it is: a wall clock put back while a
        /// request was paced held it for as long as the clock went back.)
        var notBefore: TimeInterval = 0
        var waiting = false
        /// Since when it has waited for a part that isn't held (nil: it isn't waiting for Google).
        var owedSince: Date?

        init(request: AVAssetResourceLoadingRequest, at: Int64, end: Int64?) {
            self.request = request
            self.at = at
            self.end = end
        }
    }

    /// A read by the app's own player (`FilmPlayer`): the bytes from `at` up to `end`, gathered from the pieces as
    /// they arrive and handed over whole.
    private final class Read {
        let lane: Int
        var at: Int64
        let end: Int64
        var data = Data()
        let then: (Result<Data, Error>) -> Void
        /// Since when it has waited for a part that isn't held (nil: it isn't waiting for Google).
        var owedSince: Date?

        init(lane: Int, at: Int64, end: Int64, then: @escaping (Result<Data, Error>) -> Void) {
            self.lane = lane
            self.at = at
            self.end = end
            self.then = then
        }
    }

    private var pieces: [Piece] = []
    private var byTask: [Int: Piece] = [:]
    private var wants: [Want] = []
    /// The app's own player's reads still being gathered, and where each of its readers has got to (its picture 0,
    /// its sound 1, its subtitles 2): places the film is read from, like the player's requests. Not its chapters
    /// (`FilmLane.chapters`), read once.
    private var reads: [Read] = []
    private var lanes: [Int: Int64] = [:]
    /// The app's own player has the file's index: Apple's reader isn't answered any more (`dropPlayerRequests`).
    private var own = false
    /// The file's size and type, once Google has said.
    private var total: Int64?
    private var mime: String?
    /// What was fetched ahead of Play has been looked for (`adopt`).
    private var adopted = false
    /// The size the start fetched ahead came with, and that start, until Google's first answer to this stream has said
    /// whether the file is still the one they were fetched from (`said`).
    private var adoptedTotal: Int64?
    private weak var adoptedHead: Piece?
    /// The start fetched ahead was another file's (`startWasAnother`): what the app's own player's reads are turned
    /// away with from then on.
    private var anotherFile: GoogleDrive.Failure?
    /// Google flagged the file: asked for with that acknowledged (allowed for its owner).
    private var acknowledge = false
    /// Why Apple's player can't open this file, once known.
    private var unplayable: String?
    /// The memory is short: less is kept (`shrink`).
    private var keepNow = Loader.room()
    /// The folder this film's whole pieces are kept in, each in a file of its own (nil when it couldn't be made), and
    /// whether pieces still go there: not once one couldn't be written (the storage full). Without it, pieces stay
    /// in memory, as they did.
    private let folder: URL? = Loader.newFolder()
    private var filing = true
    /// Where the player's requests had got to when it let go of them, lately (`StreamPlaces`: half a minute at most).
    private var lately = StreamPlaces(life: 30, near: Loader.near)
    /// Nothing is asked ahead until then: Google refused a piece (`ahead`).
    private var quietUntil = Date.distantPast

    /// Failures worth asking again for (the connection, not the file).
    private static let transient: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .cannotConnectToHost,
                                                         .dnsLookupFailed, .cannotFindHost, .secureConnectionFailed,
                                                         .notConnectedToInternet, .badServerResponse, .cannotParseResponse,
                                                         .dataNotAllowed]
    /// Whether [error] is the connection's, worth asking again for, in whichever form it's reported: URLSession's own
    /// kind, or the system's underneath handed up as it is (a socket that went away while the app or the device was
    /// put away comes as NSPOSIXErrorDomain 53 or 57 on the first transfer after, a stream the server reset as 54 or
    /// 100). Those got none of a piece's tries, and the app's own player stopped on them.
    private static func passes(_ error: Error?) -> Bool {
        guard let error else { return false }
        // (Not the device having no room for something, which comes this way too: asking again can't help while
        // the film holds what it holds. Given up at once, so the film is let go of and opened again within seconds,
        // not after minutes of tries.)
        if PlayCrumb.outOfRoom(error) { return false }
        if let e = error as? URLError { return transient.contains(e.code) }
        let domain = (error as NSError).domain
        return domain == NSPOSIXErrorDomain || domain == "kCFErrorDomainCFNetwork"
    }
    /// Times a piece is asked for again after the connection failed, with nothing of it arriving in between: about half
    /// a minute in all (`again` waits 0.5, 1, 2, 4 s and then 5 s each time). Three, half a second apart, were over
    /// before an iPad waking with a film paused had its Wi‑Fi back, and the film stopped with "No connection".
    private static let connectionTries = 9

    init(fileID: String, name: String) {
        self.fileID = fileID
        self.name = name
    }

    func cancelAll() {
        for (id, piece) in byTask {
            StreamRouter.shared.handlers[id] = nil
            piece.task?.cancel()
        }
        byTask = [:]
        pieces = []
        wants = []
        reads = []
        lanes = [:]
        lately.clear()
        // Nothing is owed any more (a file Apple's player can't open still said the player waited on Google).
        settle()
        // The film is over: its pieces' files go.
        filing = false
        if let gone = folder { Loader.disk.async { try? FileManager.default.removeItem(at: gone) } }
    }

    /// The memory is short: only the piece being read and the next are kept in memory from here on. (What's in
    /// files isn't memory: it stays.)
    func shrink() {
        keepNow = min(keepNow, 2 * (Loader.sizes.last ?? 0))
        trim()
    }

    /// As much as the memory left allows again (`room`), after a while with no warning.
    func grow() {
        keepNow = max(keepNow, Loader.room())
    }

    // MARK: The player's requests

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        begin(loadingRequest)
        return true
    }

    /// The player has dropped a request. What Google is sending for it carries on and is kept: the player nearly
    /// always asks again from the same place, or a little before it, a moment later.
    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        if let want = wants.first(where: { $0.request === loadingRequest }) {
            remember(want)
            notes.playerDropped()
        }
        wants.removeAll { $0.request === loadingRequest }
        rank()
        settle()
    }

    /// What the stream owes just now, told to the notes: since when the request that has waited longest (of Apple's
    /// player's, and of the app's own player's reads) has waited for a part that isn't held. Each request is marked
    /// as it's found waiting and cleared as it's handed something; looked at again whenever one goes away.
    ///
    /// One mark for the whole stream said the wrong thing both ways. Cleared by anything handed over, a film whose
    /// sound was still read from parts held while its picture waited on Google looked as if it waited for nothing.
    /// And never cleared by a request the player dropped while it waited, a film Apple's player had stopped on by
    /// itself looked as if it waited on Google for ever.
    private func settle() {
        var oldest: Date?
        for since in wants.compactMap({ $0.owedSince }) + reads.compactMap({ $0.owedSince }) {
            if oldest.map({ since < $0 }) ?? true { oldest = since }
        }
        notes.owed(since: oldest)
    }

    private func owe(_ want: Want) {
        if want.owedSince == nil { want.owedSince = Date() }
        settle()
    }

    private func owe(_ read: Read) {
        if read.owedSince == nil { read.owedSince = Date() }
        settle()
    }

    /// A request of the player's is over (dropped, answered in full or failed): where it had got to stays a place
    /// the film is read from for a while (not the places it read on past: `StreamPlaces`).
    private func remember(_ want: Want) {
        lately.letGo(from: want.request.dataRequest?.requestedOffset ?? want.at, at: want.at, now: Date().timeIntervalSince1970)
    }

    /// Every place the film is being read from: the player's requests, and where the ones it let go of lately had
    /// got to.
    private func readingAt() -> [Int64] {
        wants.map { $0.at } + Array(lanes.values) + lately.now(Date().timeIntervalSince1970)
    }

    /// Whether something is waiting for [piece], or reading in it: one of the player's requests, or one of the app's
    /// own player's reads or readers.
    private func wanted(_ piece: Piece) -> Bool {
        wants.contains { piece.offset <= $0.at && $0.at < piece.limit }
            || reads.contains { piece.offset <= $0.at && $0.at < piece.limit }
            || lanes.values.contains { piece.offset <= $0 && $0 < piece.limit }
    }

    /// What the player is waiting for comes first: a piece still arriving that none of its requests is waiting for
    /// any more (it has moved elsewhere in the film) gives way to the ones that are waited for.
    private func rank() {
        for piece in pieces where piece.fetching {
            piece.task?.priority = wanted(piece) ? URLSessionTask.highPriority : URLSessionTask.lowPriority
        }
    }

    private func begin(_ req: AVAssetResourceLoadingRequest) {
        guard !req.isCancelled, !req.isFinished else { return }
        // The app's own player has what Apple's reader was for.
        if own { req.finishLoading(with: URLError(.cancelled)); return }
        // Its start is on the way already: that, rather than asking Google a second time. Only for a stream's first
        // requests: a film already playing whose page was opened (its start fetched ahead again) had every new request
        // held until that megabyte came, with none of them counted as owed.
        if !adopted, Prefetch.wait(fileID, then: { [weak self] in self?.begin(req) }) { return }
        adopt()
        let d = req.dataRequest
        let want = Want(request: req, at: d?.requestedOffset ?? 0, end: d.flatMap(Loader.wantedEnd))
        // It asks again from where it let go of a request, or near it: that place is this request's now.
        lately.asked(at: want.at)
        wants.append(want)
        notes.playerAsked(at: wants.map { $0.at }, bounded: want.end != nil)
        pump(want)
    }

    /// One past the last byte the player asked for, or nil when it asked for everything to the end of the file.
    private static func wantedEnd(_ d: AVAssetResourceLoadingDataRequest) -> Int64? {
        if d.requestsAllDataToEndOfResource { return nil }
        let (end, overflow) = d.requestedOffset.addingReportingOverflow(Int64(d.requestedLength))
        return overflow ? nil : end
    }

    /// What was fetched ahead of Play (the file's start) becomes a piece like any other. Looked for once, as the
    /// stream is first asked for something (nothing has been asked of Google yet then), and only a start fetched in
    /// the last half hour; it's taken out as it's taken in, so a film opened again, or handed to the other player,
    /// asks Google for its start itself. Its size isn't told on as Google's (`notes.sized`, which says whether a kept
    /// index is still the film's): Google's first answer says that, and whether this start is the file's (`said`).
    /// (Kept for every stream after, however old, a film saved over in Drive under the same file was handed the old
    /// file's start and size beside the new one's bytes, and couldn't be played on that device until the app was quit.)
    private func adopt() {
        guard !adopted else { return }
        adopted = true
        guard let e = Prefetch.cache.removeValue(forKey: fileID), Date().timeIntervalSince(e.at) < 1800 else { return }
        if e.total > 0 { total = e.total; adoptedTotal = e.total }
        mime = e.mime
        unplayable = DriveStream.unplayable(e.mime)
        guard !e.head.isEmpty, piece(holding: 0) == nil, piece(bringing: 0) == nil else { return }
        let p = Piece(offset: 0, asked: Int64(e.head.count), step: 0)
        p.data = e.head
        p.fetching = false
        pieces.append(p)
        adoptedHead = p
    }

    /// Google has said the file's size ([size]): kept, once it's been seen whether the start fetched ahead was this
    /// file's.
    private func said(size: Int64) {
        if let had = adoptedTotal {
            adoptedTotal = nil
            if had != size { startWasAnother(had: had, now: size) }
            adoptedHead = nil
        }
        total = size
    }

    /// Google's first answer gives the file another size than the start fetched ahead came with: the film was saved
    /// over in Drive since. That start goes, and every request of Apple's player open now is turned away (it was told
    /// the other file's size, and may have read its start), and every read of the app's own player, now and from then
    /// on, so the film is opened again on a new stream that asks Google for its start itself.
    private func startWasAnother(had: Int64, now: Int64) {
        if let head = adoptedHead {
            pieces.removeAll { $0 === head }
            unfile(head)
        }
        // (Its type too is the new file's, as this answer says it.)
        mime = nil
        unplayable = nil
        // (Said before the requests are turned away: the player looks as soon as its item has failed. A film that
        // hadn't started yet, as most haven't at Google's first answer, was said to be one that can't be played here.)
        notes.startWasAnother()
        let all = wants
        wants = []
        for want in all where !want.request.isCancelled && !want.request.isFinished {
            want.request.finishLoading(with: URLError(.resourceUnavailable))
        }
        // The app's own player's too, those waiting now and any it makes after (`read`): it may have read the other
        // file's start, and the index in it, and would go on reading this file at that file's places. Not with the
        // connection's kind of failure, which it asks again for (and would then be handed this file's bytes): with
        // this, it stops at once, and its film is opened again on a new stream.
        let gone = GoogleDrive.Failure("The film was changed in Google Drive as it opened. Play it again.")
        anotherFile = gone
        for read in reads { fail(read, gone) }
        settle()
        let what = (name.isEmpty ? "A Drive film" : name) + " is \(now) bytes in Drive, not the \(had) its start fetched ahead came with (saved over since): that start let go"
        Task { @MainActor in Diagnostics.shared.notePlayback(what) }
    }

    /// The piece that holds the byte at [at], and the one being fetched that will.
    private func piece(holding at: Int64) -> Piece? {
        pieces.first { $0.offset <= at && at < $0.end }
    }
    private func piece(bringing at: Int64) -> Piece? {
        pieces.first { $0.fetching && $0.offset <= at && at < $0.limit }
    }

    /// Answers every request of the player's, and every read of the app's own player, as far as it can be.
    private func feed() {
        for want in wants { pump(want) }
        for read in reads { pump(read) }
    }

    // MARK: The app's own player

    /// The bytes from [offset], [count] of them, for the app's own player's reader [lane]: from what's held where it
    /// can be, else as the pieces arrive. Answered on the stream queue.
    func read(from offset: Int64, count: Int, lane: Int, then: @escaping (Result<Data, Error>) -> Void) {
        adopt()
        // Not from a stream whose start fetched ahead was another file's (`startWasAnother`).
        if let gone = anotherFile {
            then(.failure(gone))
            return
        }
        let read = Read(lane: lane, at: offset, end: offset + Int64(max(0, count)), then: then)
        read.data.reserveCapacity(max(0, count))
        reads.append(read)
        if lane != FilmLane.chapters { lanes[lane] = offset }
        pump(read)
    }

    /// The app's own player wants nothing it asked for before (it was moved to another place, or closed). What's
    /// on its way from Google carries on and is kept, as for the player's dropped requests. Where its readers had got
    /// to is no place the film is read from any more: each says where it reads next. (Kept as places, the old ones
    /// kept what was around them for the rest of the film, and what the picture had just left went first.)
    func forgetReads() {
        reads = []
        lanes = [:]
        settle()
    }

    /// The app's own player has stopped reading with [lane] (its subtitles turned off, say): what that reader asked
    /// for and hasn't had is dropped, and where it had got to is no longer a place the film is read from.
    func done(lane: Int) {
        reads.removeAll { $0.lane == lane }
        lanes[lane] = nil
        settle()
    }

    /// Apple's reader has done what it was for (it read the file's index, which the app's own player now keeps):
    /// its requests end here, and any more it makes are turned away.
    func dropPlayerRequests() {
        own = true
        let all = wants
        wants = []
        // Nor are the places it let go of lately places the film is read from: kept for their half minute, they kept
        // the pieces around them (its index, where it had played to) while the app's own player's next piece went.
        lately.clear()
        for want in all where !want.request.isCancelled && !want.request.isFinished {
            want.request.finishLoading(with: URLError(.cancelled))
        }
        settle()
    }

    /// What the player is waiting for, in words, for the Macs' log when the film stops to wait: where each of its
    /// requests has got to, and whether that part is held, on its way from Google (for how long, how much has come) or
    /// not asked for; how many pieces are on their way, and how much is kept.
    func waitingNow() -> String {
        let now = Date()
        var parts: [String] = []
        for want in wants.prefix(4) {
            let at = "\(want.at >> 20) MB in"
            if piece(holding: want.at) != nil {
                parts.append("\(at): held")
            } else if let p = piece(bringing: want.at) {
                let waited = p.sentAt.map { String(format: "%.1f", now.timeIntervalSince($0)) } ?? "?"
                parts.append("\(at): on its way from Google for \(waited) s, \(p.data.count >> 20) of \(p.asked >> 20) MB come"
                             + (p.attempts > 0 ? ", asked \(p.attempts + 1) times" : ""))
            } else {
                parts.append("\(at): not asked for")
            }
        }
        let coming = pieces.filter { $0.fetching }.count
        let kept = pieces.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        let waiting = parts.isEmpty ? "no request of the player's open" : parts.joined(separator: "; ")
        return waiting + ", \(coming) pieces on their way, \(kept >> 20) MB kept"
            + (Date() < quietUntil ? ", not asking ahead (Google refused a piece)" : "")
    }

    /// The file's size (0 until Google has said) and every part of it held now.
    func held() -> (total: Int64, parts: [(offset: Int64, data: Data)]) {
        (total ?? 0, pieces.filter { !$0.data.isEmpty }.map { (offset: $0.offset, data: $0.data) })
    }

    /// How big a piece the reader [lane] may ask for at [at] (an index into `sizes`): the picture's grow as far as
    /// they go, and so does anything read near the picture (the same pieces hold both); sound read far from the
    /// picture stays small.
    private func mostStep(lane: Int, at: Int64) -> Int {
        let full = Loader.sizes.count - 1
        guard lane != 0, let picture = lanes[0] else { return lane == 0 ? full : Loader.soundStep }
        return abs(picture - at) < Loader.nearPicture ? full : Loader.soundStep
    }

    /// Gathers [read] as far as it can be: from the pieces that are held, else it waits for the one on its way,
    /// else Google is asked for the piece it needs next. The chapters, read once, are asked for no further than the
    /// read goes, and nothing is fetched after them: a few hundred bytes of names cost a 4 MB piece and an 8 MB one
    /// ahead of it, every time a film was opened part-way, and that again for each chapter in a film whose names are
    /// spread through it.
    private func pump(_ read: Read) {
        guard reads.contains(where: { $0 === read }) else { return }
        let once = read.lane == FilmLane.chapters
        while read.at < read.end {
            // Past the end of the file: what there is.
            if let size = total, read.at >= size { break }
            guard let piece = piece(holding: read.at) else {
                if let coming = piece(bringing: read.at) {
                    coming.used = Date()
                    owe(read)
                    return
                }
                owe(read)
                if !ask(from: read.at, upTo: once ? read.end : nil, sizeOnly: false, most: mostStep(lane: read.lane, at: read.at)) {
                    fail(read, URLError(.resourceUnavailable))
                } else if !once, let asked = piece(bringing: read.at) {
                    // And the piece after it, at the same moment: a film starts with two pieces on their way, not
                    // with the second asked for only once the first has come.
                    ahead(reading: asked, lane: read.lane)
                }
                return
            }
            let upTo = min(piece.end, read.end)
            let lo = piece.data.startIndex + Int(read.at - piece.offset), hi = piece.data.startIndex + Int(upTo - piece.offset)
            read.data.append(piece.data[lo..<hi])
            read.at = upTo
            read.owedSince = nil
            piece.used = Date()
            if !once {
                lanes[read.lane] = upTo
                ahead(reading: piece, lane: read.lane)
            }
        }
        reads.removeAll { $0 === read }
        notes.readerGot(Int64(read.data.count))
        settle()
        read.then(.success(read.data))
    }

    /// The app's own player reading [piece]: the piece after it is asked for at once, so the film never waits for
    /// Google to start sending between pieces. (From a film's first piece on: it reads only where it plays, where
    /// Apple's player looks at many places as it opens a film.) Sound read near the picture leaves that to the
    /// picture's reader, whose pieces hold both. Not for the subtitles or the chapters: read a little at a time, well
    /// before they're shown, they wait for a piece as well as anything (subtitles stored apart from the picture
    /// fetched 8 MB ahead of them each time, where a few kilobytes of them were read). Not for a minute after Google
    /// refused a piece, as for Apple's player (`ahead(of:)`): with Google's daily limit reached part-way, the next
    /// piece was asked again at every read while the film played what it held, 34 times in 23 seconds.
    private func ahead(reading piece: Piece, lane: Int) {
        guard lane == FilmLane.picture || lane == FilmLane.sound, Date() >= quietUntil else { return }
        let next = piece.limit
        guard next < (total ?? .max) else { return }
        if lane != 0, let picture = lanes[0], abs(picture - next) < Loader.nearPicture { return }
        guard self.piece(holding: next) == nil, self.piece(bringing: next) == nil else { return }
        guard pieces.filter({ $0.fetching }).count < Loader.fetchingAtMostOwn else { return }
        ask(from: next, upTo: nil, sizeOnly: false, most: mostStep(lane: lane, at: next))
    }

    private func fail(_ read: Read, _ error: Error) {
        guard reads.contains(where: { $0 === read }) else { return }
        reads.removeAll { $0 === read }
        failure.set(error, brought: notes.brought)
        settle()
        read.then(.failure(error))
    }

    // MARK: Apple's player

    /// Answers [want] as far as it can be: from a piece that's held, else it waits for the piece that's on its way,
    /// else Google is asked for the piece it needs next.
    private func pump(_ want: Want) {
        let req = want.request
        guard wants.contains(where: { $0 === want }) else { return }
        guard !req.isCancelled, !req.isFinished else { forget(want); return }
        if let why = unplayable { fail(want, GoogleDrive.Failure(why)); return }
        if let info = req.contentInformationRequest, !want.told {
            // What the file is isn't known yet: it comes with the first piece.
            guard let size = total else {
                if !pieces.contains(where: { $0.fetching }), !ask(from: want.at, for: want) {
                    fail(want, URLError(.resourceUnavailable))
                } else {
                    owe(want)
                }
                return
            }
            DriveStream.fill(info, total: size, mime: mime)
            want.told = true
        }
        guard let d = req.dataRequest else { finish(want); return }
        let end = min(want.end ?? .max, total ?? .max)
        if want.at >= end { finish(want); return }
        if let piece = piece(holding: want.at) {
            // Paced once it has had its first part (`burst`): the next part at a later turn of the queue.
            if want.handed >= Loader.burst {
                let wait = want.notBefore - ProcessInfo.processInfo.systemUptime
                if wait > 0 {
                    if !want.waiting {
                        want.waiting = true
                        streamQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                            want.waiting = false
                            self?.pump(want)
                        }
                    }
                    return
                }
            }
            let upTo = min(piece.end, end, want.at + Loader.slice)
            let lo = piece.data.startIndex + Int(want.at - piece.offset), hi = piece.data.startIndex + Int(upTo - piece.offset)
            let bytes = piece.data.subdata(in: lo..<hi)
            want.at = upTo
            want.handed += Int64(bytes.count)
            if want.handed >= Loader.burst { want.notBefore = ProcessInfo.processInfo.systemUptime + Double(bytes.count) / Loader.pace }
            piece.used = Date()
            notes.gave(Int64(bytes.count))
            want.owedSince = nil
            settle()
            d.respond(with: bytes)
            // Before a request answered in full is finished: most of the iPhone's are a few hundred kilobytes, answered
            // at once, and looked ahead for only after they were finished, never.
            ahead(of: want, reading: piece)
            if want.at >= end { finish(want); return }
            // The rest at the queue's next turn, so the player dropping the request is heard in between.
            streamQueue.async { [weak self] in self?.pump(want) }
            return
        }
        // On its way: answered as it arrives.
        if let coming = piece(bringing: want.at) {
            coming.used = Date()
            owe(want)
            return
        }
        // Nothing to ask for where it has got to (it shouldn't happen): said, rather than left waiting for ever.
        if !ask(from: want.at, for: want) { fail(want, URLError(.resourceUnavailable)) } else { owe(want) }
    }

    /// A film being read straight through: the pieces after [piece] are asked for while this one is still being
    /// read, as far as `aheadPieces` of them, so the film never waits for Google to start sending between pieces.
    /// Whether or not the player's request goes that far: the iPhone and iPad's player reads much of a film in
    /// requests of a set length, and a look ahead that stopped at the request's end didn't look ahead for them. (A
    /// place only looked at, its first small piece, fetches nothing ahead.) Not for a minute after Google refused a
    /// piece: each refusal was asked again at once, every round trip, while the film played what it had.
    private func ahead(of want: Want, reading piece: Piece) {
        guard piece.step >= Loader.aheadFrom, Date() >= quietUntil else { return }
        let size = total ?? .max
        var next = piece.limit
        var count = 0
        while next < size, count < Loader.aheadPieces {
            if let held = self.piece(holding: next) ?? self.piece(bringing: next) {
                next = max(held.limit, held.end)
                count += 1
                continue
            }
            // Pieces on their way for places the film has left (moved elsewhere) give way to this place's.
            if pieces.filter({ $0.fetching }).count >= Loader.fetchingAhead { dropLeftBehind() }
            guard pieces.filter({ $0.fetching }).count < Loader.fetchingAhead else { return }
            guard ask(from: next, upTo: nil, sizeOnly: false, most: Loader.sizes.count - 1),
                  let asked = self.piece(bringing: next) else { return }
            next = asked.limit
            count += 1
        }
    }

    /// Stops fetching the pieces on their way that nothing reads in and that aren't just ahead of a place the film is
    /// read from (the film was moved elsewhere): what has come of them is kept. After a move, the look ahead of the
    /// old place went on arriving and the new place had none until it had. A place inside a piece keeps it too (a
    /// request the player let go of a moment ago, part-way through the piece it read in: it asks again from there,
    /// and the piece was cut off under it while the one after it was kept).
    private func dropLeftBehind() {
        let places = readingAt()
        let reach = Int64(Loader.aheadPieces + 1) * (Loader.sizes.last ?? (64 << 20))
        for p in pieces where p.fetching && !wanted(p) {
            let near = places.contains { $0 - Loader.behind < p.limit && p.offset - $0 <= reach }
            if !near { drop(p) }
        }
    }

    /// Asks Google for the piece that starts at [at], for one of the player's requests: no further than it asked for
    /// at a new place (the player looks at many places as it opens a film), a whole piece where it carries straight on
    /// from the last one (a request of a set length there is the film being read, and the next request carries on
    /// from where it ends).
    @discardableResult
    private func ask(from at: Int64, for want: Want) -> Bool {
        let straight = pieces.contains { $0.limit == at }
        return ask(from: at, upTo: straight ? nil : want.end, sizeOnly: want.request.dataRequest == nil, most: Loader.sizes.count - 1)
    }

    /// Asks Google for the piece that starts at [at]: small at a new place in the film, twice the last one when it
    /// carries straight on from it (up to the size [most] stands for), and never past [end] (what was asked for), the
    /// end of the file, or a piece that's already held or on its way further on. [sizeOnly]: only what the file is
    /// was asked for.
    @discardableResult
    private func ask(from at: Int64, upTo end: Int64?, sizeOnly: Bool, most: Int) -> Bool {
        let before = pieces.first { $0.limit == at }
        let step = before.map { min($0.step + 1, max(0, most)) } ?? 0
        var length = Loader.sizes[step]
        if let end { length = min(length, end - at) }
        if let size = total { length = min(length, size - at) }
        if let next = pieces.filter({ $0.offset > at }).map(\.offset).min() { length = min(length, next - at) }
        // Only what the file is was asked for: its first two bytes are enough.
        if sizeOnly { length = min(length, 2) }
        guard length > 0 else { return false }
        if before == nil, length > 2 { notes.freshStart() }
        let piece = Piece(offset: at, asked: length, step: step)
        piece.data.reserveCapacity(Int(length))
        pieces.append(piece)
        // Too many at once (the player has moved about): the one nobody is waiting for that was used longest ago stops
        // being fetched (what has come of it is kept).
        let fetching = pieces.filter { $0.fetching }
        if fetching.count > (lanes.isEmpty ? Loader.fetchingAtMost : Loader.fetchingAtMostOwn),
           let idle = fetching.filter({ p in p !== piece && !wanted(p) }).min(by: { $0.used < $1.used }) {
            drop(idle)
        }
        fetch(piece)
        return true
    }

    /// The player's request has all it asked for.
    private func finish(_ want: Want) {
        forget(want)
        want.request.finishLoading()
    }

    /// Tells the player its request can't be had, keeping why.
    private func fail(_ want: Want, _ error: Error) {
        forget(want)
        failure.set(error, brought: notes.brought)
        if !want.request.isCancelled && !want.request.isFinished { want.request.finishLoading(with: error) }
    }

    private func forget(_ want: Want) {
        if wants.contains(where: { $0 === want }) { remember(want) }
        wants.removeAll { $0 === want }
        settle()
    }

    // MARK: Google

    /// A current token (a fresh one after Google refused the last), then what's left of [piece] is asked for.
    private func fetch(_ piece: Piece, fresh: Bool = false) {
        // Usually in memory: sent at once, without waiting for the main thread.
        if !fresh, let token = GoogleDrive.cachedToken() {
            send(piece, token: token)
            return
        }
        Task {
            do {
                if fresh { await GoogleDrive.dropToken() }
                let token = try await GoogleDrive.token()
                streamQueue.async { self.send(piece, token: token) }
            } catch {
                let ns = error as NSError
                streamQueue.async {
                    // The connection, not the sign-in (the Wi‑Fi hiccuping as the hour's sign-in runs out): asked again
                    // in a moment, as a piece is, instead of the film stopping with "No connection". With a count of
                    // its own and a dropped transfer's patience (half a minute): counted with the piece's tries and
                    // three at most, a MacBook opened after an hour with a film paused had about six seconds for its
                    // Wi‑Fi to be back, and none if the transfer under way had already failed three times.
                    // (Or Google's sign-in service in trouble for a moment: the same.)
                    let passing = (error as? GoogleDrive.Failure)?.mayPass ?? Loader.passes(error)
                    let again = passing && piece.tokenTries < Loader.connectionTries
                    // (Written down the first time and the last, not nine times over.)
                    if !again || piece.tokenTries == 0 {
                        Task { @MainActor in
                            Diagnostics.shared.notePlayback("Drive sign-in couldn’t be renewed (\(ns.domain) \(ns.code))" + (again ? ", asked again" : ""))
                        }
                    }
                    guard again else { self.gaveUp(piece, error); return }
                    piece.tokenTries += 1
                    self.again(piece, after: min(5, 0.5 * pow(2, Double(piece.tokenTries - 1))))
                }
            }
        }
    }

    /// Asks Google for what's left of [piece]: from the last byte of it that has arrived to the last one asked for.
    private func send(_ piece: Piece, token: String) {
        guard pieces.contains(where: { $0 === piece }), piece.fetching else { return }   // let go meanwhile
        piece.tokenTries = 0
        // No further than the file's end, now that its size is known: a piece asked for before it was (the second of a
        // film's first two, say, for a file smaller than both) was asked for again from past the end after a drop.
        let start = piece.end, last = min(piece.limit, total ?? .max) - 1
        guard start <= last else { arrived(piece); return }
        piece.acknowledged = acknowledge
        var r = URLRequest(url: piece.acknowledged ? GoogleDrive.mediaURL(fileID, acknowledgeAbuse: true) : GoogleDrive.mediaURL(fileID))
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("bytes=\(start)-\(last)", forHTTPHeaderField: "Range")
        r.timeoutInterval = 45
        let t = streamSession.dataTask(with: r)
        piece.task = t
        piece.sentAt = Date()
        piece.status = 0
        piece.body = Data()
        byTask[t.taskIdentifier] = piece
        StreamRouter.shared.handlers[t.taskIdentifier] = self
        notes.asking(from: start, to: last + 1)
        t.resume()
        rank()
    }

    func received(_ dataTask: URLSessionDataTask, response: URLResponse, _ answer: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let piece = byTask[dataTask.taskIdentifier] else { answer(.cancel); return }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 || code == 206 else {
            if code == 401 && !piece.signedInAgain {
                byTask[dataTask.taskIdentifier] = nil
                piece.task = nil
                piece.signedInAgain = true
                answer(.cancel)
                Task { @MainActor in Diagnostics.shared.notePlayback("Drive answered 401 (sign-in refused)") }
                fetch(piece, fresh: true)
                return
            }
            if code == 416 {
                // Asked for from past the end of the file: its size is in the answer.
                if let size = DriveStream.total(response), size > 0 { said(size: size); notes.sized(size) }
                byTask[dataTask.taskIdentifier] = nil
                piece.task = nil
                answer(.cancel)
                if total != nil { drop(piece); feed() } else { gaveUp(piece, URLError(.badServerResponse)) }
                return
            }
            // Anything else: Google's reason is read in full first (its body), then acted on when it's done.
            piece.status = code
            answer(.allow)
            return
        }
        if code == 200 {
            // The whole file instead of the piece: that only fits a piece from the file's very start.
            guard piece.end == 0 else {
                byTask[dataTask.taskIdentifier] = nil
                piece.task = nil
                answer(.cancel)
                gaveUp(piece, URLError(.badServerResponse))
                return
            }
            if total == nil, response.expectedContentLength > 0 { total = response.expectedContentLength }
        }
        if let size = DriveStream.total(response), size > 0 { said(size: size) }
        if let size = total { notes.sized(size) }
        if mime == nil { mime = DriveStream.mime(response) }
        // A file Apple's player can't open: said at once, instead of the player reading on before giving up.
        if unplayable == nil, let why = DriveStream.unplayable(mime) {
            unplayable = why
            answer(.cancel)
            let all = wants, waiting = reads, f = GoogleDrive.Failure(why)
            cancelAll()
            failure.set(f, brought: notes.brought)
            for want in all where !want.request.isCancelled && !want.request.isFinished { want.request.finishLoading(with: f) }
            for read in waiting { read.then(.failure(f)) }
            return
        }
        answer(.allow)
        // What the file is can be said now.
        feed()
    }

    func received(_ dataTask: URLSessionDataTask, data: Data) {
        guard let piece = byTask[dataTask.taskIdentifier] else { return }
        if piece.status != 0 {
            if piece.body.count < 16_384 { piece.body.append(data) }
            return
        }
        let room = max(0, piece.limit - piece.end)
        if Int64(data.count) > room {
            // More than was asked for (Google sending the whole file instead of the piece): only what was asked for
            // is kept, and the rest isn't waited for.
            piece.data.append(data.prefix(Int(room)))
            notes.got(room)
            byTask[dataTask.taskIdentifier] = nil
            StreamRouter.shared.handlers[dataTask.taskIdentifier] = nil
            dataTask.cancel()
            arrived(piece)
            return
        }
        piece.data.append(data)
        notes.got(Int64(data.count))
        // Coming again: a later drop gets its full number of tries (a big piece over a shaky Wi‑Fi gave up on its
        // fourth drop, whatever had come in between).
        piece.attempts = 0
        feed()
    }

    func completed(_ task: URLSessionTask, error: Error?) {
        guard let piece = byTask.removeValue(forKey: task.taskIdentifier) else { return }
        piece.task = nil
        if piece.status != 0 {
            refused(piece)
            return
        }
        // A slow or dropped connection (Google slow to start deep inside a big film, the Wi‑Fi hiccuping): what's
        // left of it is asked for again, instead of the film stopping with a timeout.
        if Loader.passes(error), piece.attempts < Loader.connectionTries {
            piece.attempts += 1
            again(piece, after: min(5, 0.5 * pow(2, Double(piece.attempts - 1))))
            return
        }
        if let error {
            // (Told on as the connection's, when it was but came in the system's own form: the app's own player asks
            // again for those.)
            let told: Error = error is URLError || !Loader.passes(error)
                ? error : URLError(.networkConnectionLost, userInfo: [NSUnderlyingErrorKey: error])
            gaveUp(piece, told)
            return
        }
        arrived(piece)
    }

    /// [piece] is in (all of it, or as much as Google sent before the file ended).
    private func arrived(_ piece: Piece) {
        piece.task = nil
        if piece.end < piece.limit {
            // Nothing at all, and not because the file ended there: said, rather than asked for again for ever.
            if piece.data.isEmpty, !(total.map { piece.offset >= $0 } ?? false) {
                gaveUp(piece, URLError(.zeroByteResource))
                return
            }
            // The file ended first (or Google stopped short): nothing more of it is expected.
            piece.asked = Int64(piece.data.count)
        }
        piece.fetching = false
        if piece.data.isEmpty { pieces.removeAll { $0 === piece } } else { store(piece) }
        trim()
        feed()
    }

    /// A whole piece goes into a file of its own and is read from there from then on. Kept that way it costs
    /// storage, not memory, so far more of the film can be kept (`onDisk`), and what the player reads a second
    /// time comes from here instead of being asked of Google again: on one film, 18 of the 21 GB asked of Google had
    /// been asked for before, with 600 MB the most that memory could keep. If a piece can't be written (the storage
    /// is full), it and the ones after it stay in memory, as they did.
    private func store(_ piece: Piece) {
        guard filing, let folder, piece.file == nil, !piece.storing, piece.data.count >= Loader.worthFiling else { return }
        piece.storing = true
        let bytes = piece.data
        let file = folder.appendingPathComponent(String(piece.offset))
        Loader.disk.async { [weak self] in
            var mapped: Data?
            do {
                try bytes.write(to: file)
                mapped = try Data(contentsOf: file, options: .alwaysMapped)
            } catch {
                try? FileManager.default.removeItem(at: file)
            }
            let read = mapped
            streamQueue.async {
                piece.storing = false
                guard let self, self.pieces.contains(where: { $0 === piece }) else {
                    // Let go of meanwhile, or the film is over.
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                if let read, read.count == piece.data.count {
                    piece.data = read
                    piece.file = file
                    self.notes.filed(true)
                } else {
                    try? FileManager.default.removeItem(at: file)
                    self.filing = false
                    self.notes.filed(false)
                }
                self.trim()
            }
        }
    }

    /// [piece] is no longer kept: its file goes.
    private func unfile(_ piece: Piece) {
        guard let file = piece.file else { return }
        piece.file = nil
        Loader.disk.async { try? FileManager.default.removeItem(at: file) }
    }

    /// What's left of [piece] is asked for again after a moment.
    private func again(_ piece: Piece, after delay: Double) {
        streamQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.pieces.contains(where: { $0 === piece }), piece.fetching, piece.task == nil else { return }
            self.fetch(piece)
        }
    }

    /// [piece] can't be had: every request of the player's that was waiting for it is told why. What did arrive of
    /// it is kept.
    private func gaveUp(_ piece: Piece, _ error: Error) {
        guard pieces.contains(where: { $0 === piece }) else { return }   // let go meanwhile
        let from = piece.end, to = piece.limit
        piece.task = nil
        piece.fetching = false
        piece.asked = Int64(piece.data.count)
        if piece.data.isEmpty { pieces.removeAll { $0 === piece } }
        for want in wants where want.at >= from && want.at < max(to, from + 1) { fail(want, error) }
        for read in reads where read.at >= from && read.at < max(to, from + 1) { fail(read, error) }
        feed()
    }

    /// Stops fetching [piece]. What has arrived of it is kept, as a piece that ends there (Google has sent it: it
    /// isn't asked for again); with nothing arrived, it goes.
    private func drop(_ piece: Piece) {
        if let t = piece.task {
            byTask[t.taskIdentifier] = nil
            StreamRouter.shared.handlers[t.taskIdentifier] = nil
            t.cancel()
        }
        piece.task = nil
        piece.fetching = false
        guard !piece.data.isEmpty else {
            pieces.removeAll { $0 === piece }
            unfile(piece)
            return
        }
        piece.asked = Int64(piece.data.count)
        // Kept in memory (too small for a file of its own, or none to go to): only what came, not the room set aside
        // for the whole piece.
        if !filing || folder == nil || piece.data.count < Loader.worthFiling {
            piece.data = piece.data.subdata(in: piece.data.startIndex..<piece.data.endIndex)
        }
        store(piece)
    }

    /// Google refused a piece. Busy (its rate limits, a server error): asked again after a growing pause, half a
    /// minute in all; busy still, the player is told so as something that may pass (the app's own player asks again
    /// a few more times, Apple's is opened again), not as Google refusing the film. A file it flagged: asked again
    /// with that acknowledged. Anything else (its daily limit for the file, say): the player is told Google's
    /// reason, which is what's shown.
    private func refused(_ piece: Piece) {
        let code = piece.status, reason = GoogleDrive.reason(piece.body)
        let what = "Drive answered \(code)" + (reason.isEmpty ? "" : " (\(reason))") + (name.isEmpty ? "" : " for \(name)")
            + ", asked for \(max(1, (piece.limit - piece.end) >> 20)) MB"
        Task { @MainActor in Diagnostics.shared.notePlayback(what) }
        let busy = code == 429 || code == 408 || code >= 500
            || ["rateLimitExceeded", "userRateLimitExceeded", "backendError", "internalError"].contains(reason)
        if busy, piece.busy < 6 {
            piece.busy += 1
            again(piece, after: min(8, pow(2, Double(piece.busy - 1))))
            return
        }
        if busy {
            // (Fifteen seconds of it, four tries, ended a film with "Google Drive is busy" and OK closed it, while a
            // connection gone altogether was waited out for minutes.)
            var passing = GoogleDrive.failure(code, piece.body)
            passing.mayPass = true
            quietUntil = Date().addingTimeInterval(60)
            gaveUp(piece, passing)
            return
        }
        // (Whether this piece's own request said so, not the stream: a film opened part-way sends two requests at
        // once, and the second refusal, sent before the first was answered, ended the film as refused.)
        if reason == "cannotDownloadAbusiveFile", !piece.acknowledged {
            acknowledge = true
            again(piece, after: 0)
            return
        }
        let f = GoogleDrive.failure(code, piece.body)
        notes.refuse(f.message, limit: reason == "downloadQuotaExceeded")
        quietUntil = Date().addingTimeInterval(60)
        gaveUp(piece, f)
    }

    /// Keeps what's held within what it may be: the pieces in files within `onDisk`, the whole ones still in memory
    /// (being written to their files, too small for one, or with no files to go to) within `keepNow`.
    private func trim() {
        var filed: Int64 = 0, loose: Int64 = 0, all: Int64 = 0
        for p in pieces {
            let n = Int64(p.data.count)
            all += n
            if p.file != nil { filed += n } else if !p.fetching { loose += n }
        }
        notes.keeping(all)
        if filed > Loader.onDisk { release(to: Loader.onDisk, filed: true) }
        if loose > keepNow { release(to: keepNow, filed: false) }
    }

    /// Lets go of what `StreamKeep` picks among the pieces in files ([filed]) or the whole ones in memory, so that
    /// they fit [budget]: what the film has gone past goes first, then what's furthest ahead of the place that will
    /// come to it; never a piece that one of the player's requests is reading or about to.
    private func release(to budget: Int64, filed: Bool) {
        var parts: [StreamKeep.Part] = []
        var which: [Int] = []
        for (i, p) in pieces.enumerated() {
            guard !p.fetching, (p.file != nil) == filed else { continue }
            let reading = wants.contains(where: { p.offset <= $0.at && $0.at <= p.limit })
                || lanes.values.contains(where: { p.offset <= $0 && $0 <= p.limit })
            parts.append(StreamKeep.Part(offset: p.offset, length: Int64(p.data.count),
                                         used: p.used.timeIntervalSince1970, busy: reading))
            which.append(i)
        }
        let picked = StreamKeep.letGo(parts, places: readingAt(), budget: budget, back: Loader.behind)
        guard !picked.isEmpty else { return }
        let going = Set(picked.map { which[$0] })
        var kept: [Piece] = []
        kept.reserveCapacity(pieces.count)
        for (i, p) in pieces.enumerated() {
            if going.contains(i) { unfile(p) } else { kept.append(p) }
        }
        pieces = kept
    }
}
