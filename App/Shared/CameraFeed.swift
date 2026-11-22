import Foundation
#if os(iOS)
import CoreGraphics
import ImageIO
#endif

#if os(iOS) || os(tvOS)
// MARK: The Mac Studio's camera share, as the Apple TVs, iPhones and iPads ask it

// The Mac Studio keeps every camera live and hands out each one's picture (`CameraShare` on the Mac). The Apple TVs
// show their cameras only this way (App/TV/TVCompat.swift); the iPhone and iPad show it on Home's tiles, and in the big
// view until Google's own stream is up (`LivePlayer`).

/// One of the Mac Studio's pictures, and how many seconds old it was when sent.
struct ShareFrame {
    let jpeg: Data
    let age: Double
}

/// Asking the Mac Studio's camera share (CameraShare on the Mac).
enum TVCameraFeed {
    /// One session for every camera, short waits. No pipelining: the Mac Studio answers one request on each
    /// connection and closes it, so a second request sent down the same one would go unanswered.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 3
        c.httpMaximumConnectionsPerHost = 16
        c.httpShouldUsePipelining = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.urlCache = nil
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    /// [side]: how many pixels across the pictures are wanted (the Mac's own size when not said, as the Apple TVs ask).
    static func url(_ host: String, path: String, id: String, token: String, fps: Double? = nil, side: Int? = nil) -> URL? {
        var c = URLComponents()
        c.scheme = "http"; c.host = host; c.port = Int(CameraShareKey.port); c.path = path
        var q = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "k", value: token)]
        if let fps { q.append(URLQueryItem(name: "fps", value: String(Int(fps.rounded())))) }
        if let side { q.append(URLQueryItem(name: "side", value: String(side))) }
        c.queryItems = q
        return c.url
    }

    /// The camera's current picture from one address (nil if it doesn't answer in time).
    static func still(_ host: String, id: String, token: String, timeout: Double, side: Int? = nil) async -> ShareFrame? {
        guard let url = url(host, path: "/still", id: id, token: token, side: side) else { return nil }
        let r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        guard let (d, resp) = try? await session.data(for: r), let h = resp as? HTTPURLResponse,
              h.statusCode == 200, d.count > 500 else { return nil }
        let age = h.value(forHTTPHeaderField: "X-Frame-Age").flatMap(Double.init) ?? 0
        return ShareFrame(jpeg: d, age: age)
    }

    /// Every address asked at once; the first picture back wins (and the others are let go).
    static func race(_ hosts: [String], id: String, token: String, side: Int? = nil) async -> (String, ShareFrame)? {
        guard !hosts.isEmpty else { return nil }
        return await withTaskGroup(of: (String, ShareFrame)?.self) { g in
            for h in hosts {
                g.addTask { await still(h, id: id, token: token, timeout: 2.5, side: side).map { (h, $0) } }
            }
            for await r in g {
                if let r { g.cancelAll(); return r }
            }
            return nil
        }
    }
}

/// Reads the Mac Studio's picture stream (multipart/x-mixed-replace JPEGs). It reads the parts itself, or, when
/// URLSession splits them (a response for each part), takes each part's body.
final class MJPEGReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let frames: AsyncStream<ShareFrame>
    private let out: AsyncStream<ShareFrame>.Continuation
    private var session: URLSession!
    private var buffer = Data()
    /// Reading the parts itself: the length of the part being read (nil while reading its headers).
    private var need: Int?
    private var age: Double = 0
    /// URLSession hands over one part at a time: its expected length (-1 unknown).
    private var partMode = false
    private var partLength: Int64 = -1
    /// That part's age as its headers say; nil when they don't say, or can't be read (a part handed over that way may
    /// come without them).
    private var partAge: Double?
    /// The picture last handed over that way, by a fingerprint of its bytes, and since when the same one has kept coming.
    private var same: (sum: UInt64, since: Date)?

    init(url: URL) {
        var c: AsyncStream<ShareFrame>.Continuation?
        frames = AsyncStream(bufferingPolicy: .bufferingNewest(2)) { c = $0 }
        out = c!
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        // Nothing for this long (the Mac sends a picture at least every few seconds): it's gone.
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 3600
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
        session.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)).resume()
    }

    func cancel() {
        out.finish()
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let mime = (response.mimeType ?? "").lowercased()
        if let http, http.statusCode != 200 { completionHandler(.cancel); cancel(); return }
        if mime.hasPrefix("image/") {
            // A part of its own: the one before it is done.
            if partMode, partLength < 0, buffer.count > 500 { out.yield(partFrame(buffer)) }
            partMode = true
            buffer = Data()
            partLength = response.expectedContentLength
            partAge = http?.value(forHTTPHeaderField: "X-Frame-Age").flatMap(Double.init)
        } else if !mime.hasPrefix("multipart/") {
            completionHandler(.cancel); cancel(); return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        if partMode {
            if partLength > 0, buffer.count >= Int(partLength) {
                out.yield(partFrame(Data(buffer.prefix(Int(partLength)))))
                buffer = Data()
                partLength = 0
            }
            return
        }
        parse()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The last part (of no stated length) only if the stream ended cleanly: one cut off by a dropped connection
        // is part of a picture, which would show half grey.
        if error == nil, partMode, partLength < 0, buffer.count > 500 { out.yield(partFrame(buffer)) }
        cancel()
    }

    /// A part URLSession handed over: its age as its headers say, else how long the same picture has kept coming. (The
    /// Mac Studio sends its last picture again every few seconds while there's no newer one: taken as new each time,
    /// a stream that had stopped looked live.)
    private func partFrame(_ jpeg: Data) -> ShareFrame {
        let now = Date(), sum = Self.fingerprint(jpeg)
        if same?.sum != sum { same = (sum, now) }
        return ShareFrame(jpeg: jpeg, age: partAge ?? now.timeIntervalSince(same?.since ?? now))
    }

    /// A fingerprint of a picture's bytes (FNV-1a): the same picture again has the same one.
    private static func fingerprint(_ d: Data) -> UInt64 {
        d.withUnsafeBytes { bytes in
            var h: UInt64 = 0xcbf29ce484222325
            for b in bytes { h = (h ^ UInt64(b)) &* 0x100000001b3 }
            return h
        }
    }

    /// Each part: "--frame", its headers (Content-Length, X-Frame-Age), a blank line, then the JPEG.
    private func parse() {
        while true {
            if need == nil {
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if buffer.count > 65_536 { cancel() }
                    return
                }
                let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                buffer = buffer.subdata(in: end.upperBound..<buffer.endIndex)
                var length: Int?
                age = 0
                for line in head.components(separatedBy: "\r\n") {
                    let kv = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard kv.count == 2 else { continue }
                    switch kv[0].lowercased() {
                    case "content-length": length = Int(kv[1])
                    case "x-frame-age": age = Double(kv[1]) ?? 0
                    default: break
                    }
                }
                guard let length, length > 0, length < 20_000_000 else { cancel(); return }
                need = length
            }
            guard let n = need, buffer.count >= n else { return }
            let jpeg = buffer.subdata(in: buffer.startIndex..<(buffer.startIndex + n))
            buffer = buffer.subdata(in: (buffer.startIndex + n)..<buffer.endIndex)
            need = nil
            if jpeg.count > 500 { out.yield(ShareFrame(jpeg: jpeg, age: age)) }
        }
    }
}

// MARK: The iPhone's and iPad's choice between the Mac's picture and Google's stream

/// What a camera's player on the iPhone or iPad runs, and which picture it shows: the Mac Studio's (`ShareFeed`), which
/// costs none of the camera commands Google allows the family a minute, or Google's own stream (full quality, sound).
/// Home's tiles show the Mac's picture alone while it's fresh, and Google's only when the Mac's can't be had; the big
/// view starts Google's at once and shows the Mac's until Google's first frame is up (and again whenever it drops).
/// Worked out afresh at every change and twice a second, from what's true now; nothing is remembered here.
struct CameraPlan: Equatable {
    /// The Mac's picture stream runs.
    var share: Bool
    /// Google's stream runs (or keeps running).
    var google: Bool
    /// The Mac's picture is the one on screen (over Google's).
    var showShare: Bool

    struct Facts {
        /// Open in the big view (or being opened from a tapped alert).
        var open = false
        /// Nothing holds a new Google start back (another camera open over it, nobody watching it, the app away).
        var mayStartGoogle = true
        /// The family code and the Mac's addresses are on this device.
        var shareConfigured = true
        /// The Mac's share didn't answer the last time it was asked (and nothing has come since).
        var shareDown = false
        /// When the Mac's picture on screen was taken (nil: none yet).
        var shareShot: Date?
        /// Since when its pictures have been fresh without a break.
        var shareFreshSince: Date?
        /// When a fresh one last arrived.
        var lastFreshArrival: Date?
        /// When the Mac's picture stream was last started.
        var shareTryingSince: Date?
        /// Google's stream is running, or waiting to try again.
        var googleActive = false
        /// Google's picture is on screen, and its frames keep coming.
        var rtcUp = false
        /// When Google's latest picture came (nil: none).
        var rtcShot: Date?
    }

    /// A picture older than this isn't live.
    static let freshFor: TimeInterval = 3
    /// A tile goes over to Google's stream after this long without a fresh picture from the Mac.
    static let staleFor: TimeInterval = 4
    /// And back to the Mac's once its pictures have been fresh this long (Google's let go after).
    static let backOnShareAfter: TimeInterval = 1

    static func isFresh(_ shot: Date?, now: Date) -> Bool {
        shot.map { now.timeIntervalSince($0) <= freshFor } ?? false
    }

    static func decide(_ f: Facts, now: Date) -> CameraPlan {
        let fresh = isFresh(f.shareShot, now: now)
        // The Mac's picture is newer than the last one Google's stream showed (or Google's has shown none).
        let shareNewer: Bool = {
            guard let s = f.shareShot else { return false }
            return f.rtcShot.map { s > $0 } ?? true
        }()
        if f.open {
            // Google's stream at once, as always; the Mac's picture until Google's is up, and again if it drops.
            let share = f.shareConfigured && !f.rtcUp
            return CameraPlan(share: share, google: true, showShare: !f.rtcUp && shareNewer)
        }
        let failing: Bool = {
            guard f.shareConfigured else { return true }
            if fresh { return false }
            if f.shareDown { return true }
            let since = max(f.lastFreshArrival ?? .distantPast, f.shareTryingSince ?? now)
            return now.timeIntervalSince(since) >= staleFor
        }()
        let google: Bool
        if f.googleActive {
            // On Google's stream: back on the Mac's picture once it has been fresh a moment (and is on screen first).
            let settled = fresh && (f.shareFreshSince.map { now.timeIntervalSince($0) >= backOnShareAfter } ?? false)
            google = !settled
        } else {
            google = failing && f.mayStartGoogle
        }
        let show = fresh || (!f.rtcUp && shareNewer)
        return CameraPlan(share: f.shareConfigured, google: google, showShare: show)
    }

    /// What the tile and the big view say: Live while either picture is fresh, else how Google's stream stands, else
    /// how the Mac's does.
    static func status(shareFresh: Bool, google: String?, shareRunning: Bool, hadFresh: Bool) -> String {
        if shareFresh { return "Live" }
        if let google { return google }
        if shareRunning { return hadFresh ? "Reconnecting…" : "Starting…" }
        return "Starting…"
    }

    /// The Mac's pictures' rate and size: the big view's large and quick (until Google's is up), a tile's small; slower
    /// over Tailscale (away from home), behind a camera that's open, and for one that's off screen.
    static func rate(open: Bool, shown: Bool, behind: Bool, tailscale: Bool) -> (fps: Double, side: Int) {
        if open { return (tailscale ? 5 : 10, 1280) }
        if !shown { return (1, 640) }
        if behind || tailscale { return (2, 640) }
        return (8, 640)
    }

    /// The Mac's Tailscale address (100.x): this device is away from home.
    static func isTailscale(_ host: String) -> Bool { host.hasPrefix("100.") }
}
#endif

#if os(iOS)
// MARK: The Mac's pictures on the iPhone and iPad

/// One camera's pictures from the Mac Studio (its camera share, GET /mjpeg), for Home's tiles and for the big view while
/// Google's stream connects. Read and decoded off the main thread; only the newest picture is handed to it (one it
/// hasn't taken yet is replaced by a newer one, never queued behind it). The address is found the way the Apple TVs
/// find it: every address asked at once, the one that answers kept for next time, and asked again when it stops.
@MainActor
final class ShareFeed {
    struct Picture {
        let image: CGImage
        let jpeg: Data
        /// When the Mac Studio took it (by this device's clock).
        let shot: Date
    }

    struct Rate: Equatable {
        var fps: Double
        var side: Int
    }

    let camera: String
    /// Each new picture, on the main thread.
    var onPicture: ((Picture) -> Void)?
    /// The share stopped answering (true) or answers again (false).
    var onDown: ((Bool) -> Void)?
    /// How quick and how large, for an address at home (false) or over Tailscale (true).
    var rate: (Bool) -> Rate = { tail in Rate(fps: tail ? 2 : 8, side: 640) }

    private var task: Task<Void, Never>?
    private var reader: MJPEGReader?
    private var readerRate: Rate?
    private var readerTailscale = false
    private var readerHost: String?
    /// The stream was ended here for a new rate (not by the Mac or the network).
    private var cutForRate = false
    /// Waiting before asking again, after the share didn't answer.
    private var resting = false
    /// The share didn't answer the last time (nothing has come since).
    private(set) var down = false
    private lazy var sink: ShareSink = {
        let s = ShareSink()
        s.feed = self
        return s
    }()

    var isRunning: Bool { task != nil }

    init(camera: String) { self.camera = camera }

    func start() {
        guard task == nil else { checkRate(); return }
        // A new run asks afresh: what the last one found (no answer, perhaps long ago and away from home) isn't held
        // against it. (A tile shown again at home started Google's stream at once for it: a camera command for nothing,
        // the Mac's picture there a moment later. A miss in the last minute still counts: `isDown`.)
        if down { down = false; onDown?(false) }
        task = Task { [weak self] in await self?.run() }
    }

    func stop() {
        task?.cancel(); task = nil
        reader?.cancel(); reader = nil
        resting = false
    }

    /// The network came back (or changed): a feed waiting after the share didn't answer asks again now, and one on the
    /// Tailscale address goes over to the home one when that can be asked now (home again).
    func nudge() {
        Self.hostsAt = .distantPast
        if resting { stop(); start(); return }
        if let h = readerHost, CameraPlan.isTailscale(h), Self.hosts().contains(where: { !CameraPlan.isTailscale($0) }) {
            reader?.cancel()
        }
    }

    /// Opened, closed, or now behind an open camera: the stream starts again at its new rate now. And a stream that
    /// has gone quiet (the Mac sends a picture at least every three seconds: this device was asleep, or its network
    /// changed) is asked for again now, rather than once its connection gives up eight seconds in.
    func checkRate() {
        guard let r = reader else { return }
        if let had = readerRate, had != rate(readerTailscale) {
            cutForRate = true
            r.cancel()
        } else if Date().timeIntervalSince(sink.lastArrival) > 3.5, sink.arrivals > 0 {
            r.cancel()
        }
    }

    /// From the sink, on the main thread.
    fileprivate func received(_ p: Picture) {
        guard task != nil else { return }
        let now = Date()
        Self.answeredAt = now
        if CameraPlan.isFresh(p.shot, now: now) { Self.freshAt = now }
        if down { down = false; onDown?(false) }
        onPicture?(p)
    }

    private func run() async {
        var misses = 0
        while !Task.isCancelled {
            let hosts = Self.hosts()
            var host: String?
            if let token = Self.token(), !hosts.isEmpty {
                // The address that answered last, unless it's the Tailscale one while the home one can be asked (they
                // race again then: at home, the home one answers first).
                let home = hosts.contains { !CameraPlan.isTailscale($0) }
                host = Self.good.flatMap { hosts.contains($0) && !(home && CameraPlan.isTailscale($0)) ? $0 : nil }
                if host == nil, let won = await TVCameraFeed.race(hosts, id: camera, token: token, side: rate(false).side) {
                    guard !Task.isCancelled else { return }
                    Self.good = won.0
                    host = won.0
                    sink.take(won.1)
                }
                if let host, !Task.isCancelled {
                    let began = Date()
                    let got = await stream(host, token: token)
                    guard !Task.isCancelled else { return }
                    if got > 0 {
                        misses = 0
                        // (A stream that keeps ending at once isn't asked for again in a tight loop.)
                        if Date().timeIntervalSince(began) < 1 { try? await Task.sleep(nanoseconds: 500_000_000) }
                        continue
                    }
                    // Nothing came from there (this device has left that network, say): whichever answers first, next.
                    if Self.good == host { Self.good = nil }
                    if misses == 0 { misses = 1; continue }
                }
            }
            guard !Task.isCancelled else { return }
            // No answer: said at once (a tile goes over to Google's stream), asked again soon at first, then every 15 s.
            misses += 1
            Self.missedAt = Date()
            if !down { down = true; onDown?(true) }
            resting = true
            let wait = min(15, pow(2, Double(min(misses, 4))))
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            resting = false
        }
    }

    /// The pictures pushed down one connection until it ends (or stops answering); at a new rate from the same address
    /// at once when it changes. How many came.
    private func stream(_ host: String, token: String) async -> Int {
        var got = 0
        let tail = CameraPlan.isTailscale(host)
        while !Task.isCancelled {
            let r = rate(tail)
            guard let url = TVCameraFeed.url(host, path: "/mjpeg", id: camera, token: token, fps: r.fps, side: r.side) else { break }
            let reader = MJPEGReader(url: url)
            self.reader = reader
            readerRate = r
            readerTailscale = tail
            readerHost = host
            cutForRate = false
            let sink = self.sink
            let before = sink.arrivals
            sink.connected()
            // Nothing in three seconds (the Mac sends one at once): it isn't answering from there.
            let deadline = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled, sink.arrivals == before { reader.cancel() }
            }
            let n = await withTaskCancellationHandler {
                await Task.detached(priority: .userInitiated) { await sink.read(reader) }.value
            } onCancel: {
                reader.cancel()
            }
            deadline.cancel()
            reader.cancel()
            if self.reader === reader { self.reader = nil }
            got += n
            guard !Task.isCancelled, cutForRate else { break }
        }
        return got
    }

    // MARK: Shared by every camera

    /// The address that answered last, tried first next time.
    private static var good: String?
    /// When any camera's picture last came, and a fresh one.
    private(set) static var answeredAt: Date?
    private(set) static var freshAt: Date?
    /// When the share last didn't answer.
    private(set) static var missedAt: Date?

    /// The Mac's pictures are coming now (a fresh one in the last half minute, and no miss since).
    static var answering: Bool {
        guard let f = freshAt, Date().timeIntervalSince(f) < 30 else { return false }
        return missedAt.map { $0 <= f } ?? true
    }

    /// The share didn't answer in the last minute, and nothing fresh has come since.
    static var isDown: Bool {
        guard let m = missedAt, Date().timeIntervalSince(m) < 60 else { return false }
        return freshAt.map { $0 < m } ?? true
    }

    private static var keptToken: String?
    private static var tokenAt = Date.distantPast

    /// The key the requests carry (made from the family code: read again each minute, not for every look).
    static func token() -> String? {
        if Date().timeIntervalSince(tokenAt) > 60 {
            keptToken = CameraShareKey.token()
            tokenAt = Date()
        }
        return keptToken
    }

    private static var keptHosts: [String] = []
    private static var hostsAt = Date.distantPast

    /// The Mac's addresses this device should ask now, best first (`CameraShareHosts`: its home address only while this
    /// device is on the home network, never on another Wi‑Fi, where the family's key would go to whoever has that
    /// address there). Looked at again every few seconds, and at once when the network changes (`nudge`).
    static func hosts() -> [String] {
        if Date().timeIntervalSince(hostsAt) > 5 {
            keptHosts = CameraShareHosts.usable()
            hostsAt = Date()
        }
        return keptHosts
    }

    /// This device can ask the Mac Studio for its pictures (the family code and the Mac's addresses are here).
    static var configured: Bool { token() != nil && !hosts().isEmpty }
}

/// Between a feed's reading (off the main thread) and its player (on it): decodes each new picture there, and hands the
/// main thread only the newest.
final class ShareSink: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: ShareFeed.Picture?
    private var scheduled = false
    private var count = 0
    private var lastAt = Date.distantPast
    weak var feed: ShareFeed?

    /// When a picture last came down the stream (or the stream was last asked for).
    var lastArrival: Date {
        lock.lock(); defer { lock.unlock() }
        return lastAt
    }

    /// A new stream was asked for: its quiet is counted from now.
    func connected() {
        lock.lock(); lastAt = Date(); lock.unlock()
    }

    /// A picture came down the stream (kept out of `read`: no lock is taken in an async function itself).
    private func arrived() {
        lock.lock(); count += 1; lastAt = Date(); lock.unlock()
    }

    /// How many pictures have come down the stream (the same one again included).
    var arrivals: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    /// Reads [reader] until it ends: each new picture decoded here, never on the main thread. How many came.
    func read(_ reader: MJPEGReader) async -> Int {
        var n = 0
        var last: Data?
        for await f in reader.frames {
            n += 1
            arrived()
            // The same picture again (the Mac has no newer one): nothing new to show.
            if let last, last == f.jpeg { continue }
            last = f.jpeg
            let shot = Date().addingTimeInterval(-max(0, f.age))
            guard let image = Self.decode(f.jpeg) else { continue }
            put(ShareFeed.Picture(image: image, jpeg: f.jpeg, shot: shot))
        }
        return n
    }

    /// The race's picture (the first one), decoded off the main thread too.
    func take(_ f: ShareFrame) {
        let shot = Date().addingTimeInterval(-max(0, f.age))
        Task.detached(priority: .userInitiated) { [self] in
            guard let image = Self.decode(f.jpeg) else { return }
            self.put(ShareFeed.Picture(image: image, jpeg: f.jpeg, shot: shot))
        }
    }

    private func put(_ p: ShareFeed.Picture) {
        lock.lock()
        // Not older than the one waiting (the race's picture and the stream's first can cross).
        if let waiting = pending, waiting.shot > p.shot { lock.unlock(); return }
        pending = p
        let go = !scheduled
        scheduled = true
        lock.unlock()
        guard go else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let p = self.pending
            self.pending = nil
            self.scheduled = false
            self.lock.unlock()
            guard let p else { return }
            MainActor.assumeIsolated { self.feed?.received(p) }
        }
    }

    /// The picture, decoded now (ImageIO, ready to draw: nothing is left to decode on the main thread).
    static func decode(_ jpeg: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
#endif
