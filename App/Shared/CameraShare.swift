import Foundation
import Network
import CryptoKit
import WoodruffKit

/// The Apple TV's cameras: an Apple TV can't play Google's live stream itself (no WebRTC there), but the Mac Studio
/// keeps every camera live. So the Mac Studio hands each camera's current picture to the family's Apple TVs, about
/// once a second, on its home address and its Tailscale address (so an Apple TV away from home with Tailscale sees
/// them too). Only someone holding the family code can ask: each request carries a key made from it.
enum CameraShareKey {
    /// The Mac Studio's addresses, kept with the family's settings so the Apple TVs know where to ask.
    static let hostsKey = "cameraShare.hosts"
    static let port = UInt16(CameraEventMedia.sharePort)

    /// The key a request carries, made from the family code (never the code itself).
    static func token() -> String? {
        guard let code = FamilyCode.load().record?.code else { return nil }
        let k = FamilyCode.derive(FamilyCode.key(code), "woodruff-camera-share")
        return k.withUnsafeBytes { Data($0) }.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

/// A Google Drive sign-in handed from the Mac Studio to an Apple TV (GET /drivetoken on the camera share): an Apple TV
/// away from home couldn't renew its own (Google's sign-in service timed out from there, and Drive refused the old
/// one, so no film would play). Sealed with a key made from the family code, so only the family's devices can open it.
enum DriveTokenRelay {
    private static func key() -> SymmetricKey? {
        FamilyCode.savedKey().map { FamilyCode.derive($0, "woodruff-drive-token") }
    }

    static func seal(token: String, expires: Double) -> Data? {
        guard let k = key(), let plain = try? JSONEncoder().encode(["t": token, "e": String(expires)]) else { return nil }
        return try? AES.GCM.seal(plain, using: k).combined
    }

    static func open(_ data: Data) -> (token: String, expires: Double)? {
        guard let k = key(), let box = try? AES.GCM.SealedBox(combined: data), let plain = try? AES.GCM.open(box, using: k),
              let d = try? JSONDecoder().decode([String: String].self, from: plain),
              let t = d["t"], !t.isEmpty, let e = Double(d["e"] ?? "") else { return nil }
        return (t, e)
    }

    /// The Mac Studio's current sign-in, asked for at each of its addresses (a few seconds each), nil when none answers.
    static func fromMac() async -> (token: String, expires: Double)? {
        guard let k = CameraShareKey.token() else { return nil }
        // (Its home address only on the home network: `CameraShareHosts`.)
        let hosts = CameraShareHosts.usable()
        for h in hosts {
            var c = URLComponents()
            c.scheme = "http"; c.host = h; c.port = Int(CameraShareKey.port); c.path = "/drivetoken"
            c.queryItems = [URLQueryItem(name: "k", value: k)]
            guard let u = c.url else { continue }
            var r = URLRequest(url: u, timeoutInterval: 5)
            r.cachePolicy = .reloadIgnoringLocalCacheData
            if let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200,
               let got = open(d) { return got }
        }
        return nil
    }
}

/// A camera alert the Mac Studio sent, as it hands it to the Apple TVs (GET /events): the Apple TV shows its own small
/// alert for it. [at] is when the Mac sent it, in milliseconds by the Mac's clock (the Apple TV asks for those after
/// the last one it saw).
struct CameraShareEvent: Codable, Equatable {
    /// The event's short id (its picture is GET /event?id=).
    var key: String
    var camera: String
    var name: String
    var title: String
    /// person, door, motion, vehicle or event.
    var kind: String
    var at: Int64
    /// Where who or what was seen is in the picture ("x,y,w,h", unit rectangle from the top left).
    var focus: String?
    /// Google's event id and clip, for the replay when the camera is opened.
    var event: String?
    var clip: String?
    /// When the event happened, in milliseconds by Google's clock (for the Apple TV's line in the family's log).
    var happened: Int64? = nil
}

/// GET /events: the Mac's clock now and the alerts after `since`.
struct CameraShareFeed: Codable {
    var now: Int64
    var events: [CameraShareEvent]
}

#if os(macOS)
@MainActor
final class CameraShare {
    static let shared = CameraShare()
    private var listener: NWListener?
    /// A camera's picture at one size (its longest side in pixels): the Apple TVs' are 1280, an iPhone's tiles 640.
    struct FrameKey: Hashable {
        let id: String
        let side: Int
    }
    /// A picture made for the share: [at] when it was made, [shot] when the camera's stream sent the frame it's made
    /// from (the same as [at] when the stream doesn't say): how old it is, in X-Frame-Age.
    struct Shot {
        let jpeg: Data
        let at: Date
        let shot: Date
    }
    /// Each camera's latest picture at each size asked for (taken again only while asked for, at the rate its
    /// quickest stream wants).
    private var latest: [FrameKey: Shot] = [:]
    /// When each size of each camera was last asked for (its picture is kept fresh for a while after).
    private var sideAskedAt: [FrameKey: Date] = [:]
    /// Connections whose request has all come (being answered): `closeIfStuck` gives them longer.
    private var arrived: Set<ObjectIdentifier> = []
    private var token: String?
    /// When an Apple TV last asked for each camera: its stream is kept live, and its picture fresh, for a while after.
    private var askedAt: [String: Date] = [:]
    /// The cameras whose streams this Mac keeps live for the Apple TVs (started for them).
    private var keptForTV: Set<String> = []
    /// Takes the asked-for cameras' pictures again as they go stale (while any is asked for).
    private var refresher: Task<Void, Never>?
    /// The picture streams open now (GET /mjpeg): which camera, how many pictures a second, and how large.
    private var streamFPS: [ObjectIdentifier: (id: String, fps: Double, side: Int)] = [:]
    /// A picture being taken of each camera at each size now: every device asking meanwhile gets the same one (never
    /// two of the same at once).
    private var taking: [FrameKey: Task<Data?, Never>] = [:]
    /// The last alerts this Mac sent, newest last, for the Apple TVs' own alerts (GET /events).
    private var recent: [CameraShareEvent] = []
    /// Puts this Mac's addresses in the family's settings every ten minutes (one for good, however often it listens again).
    private var publishing: Task<Void, Never>?
    /// `start` again in a little while, while the share couldn't start (`startLater`).
    private var retrying: Task<Void, Never>?
    /// When each alert's picture was taken, when it isn't the moment (the camera's kept picture, up to ten minutes old):
    /// said with it (GET /event and /close), so an iPhone's widgets date it then, not as now.
    private var pictureTaken: [String: Date] = [:]

    /// The picture this Mac keeps for the alert [key] is the camera's kept one, taken at [at]; nil: it's the moment.
    func notePictureTaken(_ key: String, at: Date?) {
        pictureTaken[key] = at
        // (An iPhone asks within minutes: two hours' worth is plenty.)
        pictureTaken = pictureTaken.filter { Date().timeIntervalSince($0.value) < 7200 }
    }

    /// An alert went out (its picture already kept for GET /event): the Apple TVs show it on their next ask. Only on
    /// the Mac that shares the cameras (the hub). Kept while the share is being started again too (its network went
    /// away a moment): the Apple TVs ask for what came meanwhile once it's back. (It was dropped then, and they never
    /// showed it.)
    func noteEvent(key: String, camera: String, name: String, title: String, focus: CGRect?, event: String?, clip: String?,
                   happened: Date? = nil) {
        guard listener != nil || PushRelay.updaterRole() == "hub" else { return }
        let t = title.lowercased()
        let kind = t.contains("door") || t.contains("ring") ? "door" : t.contains("person") ? "person"
            : t.contains("motion") ? "motion" : t.contains("vehicle") ? "vehicle" : "event"
        // Always after the last one, so an Apple TV asking for newer ones never misses one sent the same millisecond.
        let at = max(Int64(Date().timeIntervalSince1970 * 1000), (recent.last?.at ?? 0) + 1)
        // The same alert again, with a better picture: in its place (an Apple TV still showing it takes the new one).
        recent.removeAll { $0.key == key }
        recent.append(CameraShareEvent(key: key, camera: camera, name: name, title: title, kind: kind, at: at,
                                       focus: focus.map { CameraEventMedia.focusText($0) },
                                       event: event.flatMap { $0.isEmpty ? nil : $0 }, clip: clip.flatMap { $0.isEmpty ? nil : $0 },
                                       happened: happened.map { Int64($0.timeIntervalSince1970 * 1000) }))
        if recent.count > 20 { recent.removeFirst(recent.count - 20) }
    }

    /// On the Mac Studio (the updater's hub) only: it's the Mac that's always home with every camera live.
    func start() {
        guard listener == nil, !Demo.isOn else { return }
        // The updater's settings couldn't be read (as the app opened, say): tried again until they can be. (Tried only
        // at launch, the Apple TVs had no cameras and no alerts until the app was next opened.)
        let role = PushRelay.updaterRole()
        guard role == "hub", let port = NWEndpoint.Port(rawValue: CameraShareKey.port) else {
            if role == nil { startLater() }
            return
        }
        // The cameras' history read now, and any clip in it that isn't real video let go, before a phone asks for it.
        CameraHistory.prepare()
        // The port is taken again at once when the app starts again (every release), not refused while the copy
        // before's last answers still hold it (each answer here closes its own connection, and the system keeps the
        // port for those a while). Refused, the share never started, and the Apple TVs had no cameras and no alerts
        // until the app was opened again.
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let l = try? NWListener(using: params, on: port) else { startLater(); return }
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            // An Apple TV that went away mid-request: never left open (`closeIfStuck`).
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                Task { @MainActor in CameraShare.shared.closeIfStuck(c) }
            }
            Task { @MainActor in self?.read(c, Data()) }
        }
        // Failed all the same (the port held, the network gone): listened for again a moment later, not never again.
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard case .failed = state else { return }
            Task { @MainActor in
                guard let self, let l, self.listener === l else { return }
                l.cancel()
                self.listener = nil
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if self.listener == nil { self.start() }
            }
        }
        l.start(queue: .main)
        listener = l
        publish()
        guard publishing == nil else { return }
        publishing = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 600_000_000_000)
                publish()
            }
        }
    }

    /// Fifteen seconds after a connection opened: one whose request still hasn't all come is closed (a device that went
    /// away mid-request). One whose request came is being answered, and has two minutes in all: an event's clip of a few
    /// MB over Tailscale or a phone's network takes a while, and was cut off at fifteen seconds. A picture stream (GET
    /// /mjpeg) ends itself.
    private func closeIfStuck(_ c: NWConnection) {
        let answering = arrived.remove(ObjectIdentifier(c)) != nil
        guard !isStreaming(c) else { return }
        guard answering else { c.cancel(); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 105) {
            Task { @MainActor in if !CameraShare.shared.isStreaming(c) { c.cancel() } }
        }
    }

    /// `start` again in half a minute (the updater's settings are read again once a minute), until it has started.
    private func startLater() {
        guard retrying == nil else { return }
        retrying = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self else { return }
            self.retrying = nil
            self.start()
        }
    }

    /// The addresses the Apple TVs try: this Mac's home network address and its Tailscale one.
    private func publish() {
        token = CameraShareKey.token()
        let hosts = Self.addresses().joined(separator: ",")
        guard !hosts.isEmpty, UserDefaults.standard.string(forKey: CameraShareKey.hostsKey) != hosts else { return }
        UserDefaults.standard.set(hosts, forKey: CameraShareKey.hostsKey)
        Task { await SettingsSync.shared.syncNow() }
    }

    private static func addresses() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var home: [String] = [], tail: [String] = []
        let on = IFF_UP | IFF_RUNNING
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            // Only the Mac's own networks: an interface that's up and running, Ethernet or Wi‑Fi (en*) or Tailscale's
            // (utun*). (Every private address on every interface was published: a virtual machine's, Docker's or
            // Internet Sharing's bridge too, which the Apple TVs and iPhones then asked in vain.)
            guard Int32(truncatingIfNeeded: p.pointee.ifa_flags) & on == on else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("100.") { tail.append(ip) }
            else if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") || Self.isPrivate172(ip) { home.append(ip) }
        }
        return Array(Set(home)).sorted() + Array(Set(tail)).sorted()
    }

    /// 172.16.0.0 to 172.31.255.255, the private part of 172 (the rest of 172 is public).
    nonisolated static func isPrivate172(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count == 4, parts[0] == "172", let second = Int(parts[1]) else { return false }
        return (16...31).contains(second)
    }

    private func read(_ c: NWConnection, _ got: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                var all = got
                if let data { all.append(data) }
                if all.range(of: Data("\r\n\r\n".utf8)) != nil { self.arrived.insert(ObjectIdentifier(c)) }
                if all.range(of: Data("\r\n\r\n".utf8)) != nil, CameraShare.isStream(all) {
                    self.stream(String(decoding: all, as: UTF8.self), c)
                } else if all.range(of: Data("\r\n\r\n".utf8)) != nil {
                    await self.answer(String(decoding: all, as: UTF8.self), c)
                } else if done || error != nil || all.count > 8192 {
                    c.cancel()
                } else {
                    self.read(c, all)
                }
            }
        }
    }

    /// GET /still?id=<camera>&k=<key>: the camera's current picture as a JPEG.
    /// GET /event?id=<event's short id>&k=<key>: the picture this Mac alerted with for that event (full size, for the
    /// iPhones' alerts: their push carries only a small one). GET /close: its close-up.
    private func answer(_ request: String, _ c: NWConnection) async {
        let line = request.components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let url = URLComponents(string: "http://x" + parts[1]),
              ["/still", "/event", "/close", "/events", "/history", "/clip", "/diag", "/drivetoken"].contains(url.path) else {
            return reply(c, "404 Not Found", nil)
        }
        let q = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if token == nil { token = CameraShareKey.token() }
        guard let token, q["k"] == token else { return reply(c, "403 Forbidden", nil) }
        // GET /diag?n=<device>&b=<build>&t=<kind>&d=<detail>&k=<key>: a line of an Apple TV's own diagnostics (how a
        // film played, a freeze), kept in this Mac's appletv.log.
        if url.path == "/diag" {
            Diagnostics.shared.noteRemote(device: q["n"] ?? "Apple TV", build: q["b"] ?? "", kind: q["t"] ?? "", detail: q["d"] ?? "")
            return reply(c, "204 No Content", nil)
        }
        // GET /drivetoken?k=<key>: this Mac's current Google Drive sign-in, sealed with the family code, for an Apple TV
        // that can't renew its own from where it is.
        if url.path == "/drivetoken" {
            guard let t = try? await GoogleDrive.token(minLife: 1800),
                  let sealed = DriveTokenRelay.seal(token: t, expires: GoogleDrive.keptExpiry) else { return reply(c, "503 Service Unavailable", nil) }
            return reply(c, "200 OK", sealed, type: "application/octet-stream")
        }
        // GET /events?since=<ms>&k=<key>: the alerts sent after `since` (the Apple TVs' own alerts).
        if url.path == "/events" {
            let since = Int64(q["since"] ?? "") ?? 0
            let feed = CameraShareFeed(now: Int64(Date().timeIntervalSince1970 * 1000), events: recent.filter { $0.at > since })
            return reply(c, "200 OK", (try? JSONEncoder().encode(feed)) ?? Data("{}".utf8), type: "application/json")
        }
        guard let id = q["id"], !id.isEmpty else { return reply(c, "403 Forbidden", nil) }
        // GET /close?id=<event's short id>&k=<key>: this Mac's close-up of who or what that event's alert is about,
        // cut from its full-size picture (an iPhone's alert shows it as it is).
        if url.path == "/event" || url.path == "/close" {
            guard id.count <= 32, id.allSatisfy(\.isHexDigit) else { return reply(c, "403 Forbidden", nil) }
            let close = url.path == "/close"
            // (An older event's picture is in the camera's history.)
            let jpeg = close ? CameraEventMedia.closeImage(id) : CameraEventMedia.eventImage(id) ?? CameraHistory.picture(id)
            // In the log, which device took which picture of an alert: an iPhone's alert shows this Mac's close-up
            // only when this says its notification step fetched it.
            let what = close ? "close-up" : "picture", who = Self.asker(request)
            let sent = jpeg.map { "\($0.count / 1024) KB sent" } ?? "none kept"
            PushRelay.log.notice("event \(id, privacy: .public): its \(what, privacy: .public) asked for by \(who, privacy: .public), \(sent, privacy: .public)")
            if let jpeg { return reply(c, "200 OK", jpeg, taken: pictureTaken[id]) }
            return reply(c, "404 Not Found", nil)
        }
        // GET /history?id=<camera>&k=<key>: the camera's last events, newest first (its page lists them).
        if url.path == "/history" {
            let list = CameraHistory.events(camera: id)
            return reply(c, "200 OK", (try? JSONEncoder().encode(list)) ?? Data("[]".utf8), type: "application/json")
        }
        // GET /clip?id=<event's short id>&k=<key>: the event's clip, when Google sent one.
        if url.path == "/clip" {
            guard id.count <= 32, id.allSatisfy(\.isHexDigit) else { return reply(c, "403 Forbidden", nil) }
            // Read, and its answer made, off the main thread: a clip is a few MB.
            let file = Self.historyClip(id)
            var made: (reply: Data, size: Int)? = await Task.detached(priority: .userInitiated) { () -> (reply: Data, size: Int)? in
                guard let file, let clip = try? Data(contentsOf: file), !clip.isEmpty else { return nil }
                return (CameraShare.replyData("200 OK", clip, type: "video/mp4"), clip.count)
            }.value
            // (Where CameraHistory keeps it, read on the main thread as before, should that place ever change.)
            if made == nil, CameraHistory.hasClip(id), let clip = CameraHistory.clip(id) {
                made = (Self.replyData("200 OK", clip, type: "video/mp4"), clip.count)
            }
            // In the log, as an event's picture is: which device took its clip (the app itself on an iPhone, as its
            // alert arrives or its camera's page is opened).
            let sent = made.map { "\($0.size / 1024) KB sent" } ?? "none kept"
            PushRelay.log.notice("event \(id, privacy: .public): its clip asked for by \(Self.asker(request), privacy: .public), \(sent, privacy: .public)")
            if let made { return c.send(content: made.reply, completion: .contentProcessed { _ in c.cancel() }) }
            return reply(c, "404 Not Found", nil)
        }
        // [side]: how large (an iPhone's tile asks for a small one); the Apple TVs don't say, and get 1280 as before.
        let key = FrameKey(id: id, side: Self.side(q["side"]))
        watched(key)
        if let kept = latest[key], Date().timeIntervalSince(kept.at) < 0.9 { return replyFrame(c, kept) }
        if await frame(key) != nil, let made = latest[key] { return replyFrame(c, made) }
        // Not live yet (its stream is starting now): the latest picture kept, at once, with its age.
        if let kept = latest[key] { return replyFrame(c, kept) }
        reply(c, "503 Service Unavailable", nil)
    }

    /// The size asked for (side=, 320 to 1920 pixels, in steps of 160), or 1280 when it isn't said.
    static func side(_ text: String?) -> Int {
        guard let text, let n = Int(text) else { return 1280 }
        return min(1920, max(320, n)) / 160 * 160
    }

    /// Who asked, for the log: the app or the step of it named in the request ("NotificationService" is an iPhone's
    /// notification step, "Woodruff Family" the app itself on an iPhone, iPad or Apple TV).
    private static func asker(_ request: String) -> String {
        for line in request.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("user-agent:") {
            let agent = line.dropFirst("user-agent:".count).trimmingCharacters(in: .whitespaces)
            let name = agent.split(separator: "/").first.map(String.init) ?? agent
            return String((name.removingPercentEncoding ?? name).prefix(40))
        }
        return "a device"
    }

    /// The camera's picture now at that size, taken once however many ask at the same moment. Nil when the stream has
    /// no current picture (what's kept stays, with its age).
    private func frame(_ key: FrameKey) async -> Data? {
        if let t = taking[key] { return await t.value }
        let began = Date()
        // When the stream's latest frame came (its native player says): nothing new since the picture kept at this
        // size means nothing to make again, and a stream that stopped sending has no picture now.
        let sent = CameraStreams.shared.frameTime(key.id)
        if let sent, let kept = latest[key], kept.shot >= sent { return kept.jpeg }
        if let sent, began.timeIntervalSince(sent) > 5 { await keepDiskStill(key); return nil }
        let t = Task { await CameraStreams.shared.liveFrame(key.id, maxSide: key.side) }
        taking[key] = t
        let jpeg = await t.value
        taking[key] = nil
        if let jpeg { latest[key] = Shot(jpeg: jpeg, at: began, shot: sent ?? began) }
        if jpeg == nil { await keepDiskStill(key) }
        return jpeg
    }

    /// Not live: the last live picture this Mac kept of the camera (on disk, read off the main thread), dated when it was
    /// taken, until a new one.
    private func keepDiskStill(_ key: FrameKey) async {
        guard latest[key] == nil, let kept = await CameraStreams.shared.latestStillOffMain(key.id), latest[key] == nil else { return }
        let at = CameraStreams.shared.stillAt[key.id] ?? .distantPast
        latest[key] = Shot(jpeg: kept, at: at, shot: at)
    }

    /// [taken]: when the picture was taken, when it isn't the moment, in X-Picture-Taken (seconds since 1970). An iPhone
    /// from before doesn't look for it.
    private func reply(_ c: NWConnection, _ status: String, _ jpeg: Data?, type: String = "image/jpeg", taken: Date? = nil) {
        c.send(content: Self.replyData(status, jpeg, type: type, taken: taken), completion: .contentProcessed { _ in c.cancel() })
    }

    /// An answer as it goes down the connection: its head, then [body].
    nonisolated static func replyData(_ status: String, _ body: Data?, type: String = "image/jpeg", taken: Date? = nil) -> Data {
        let when = taken.map { String(format: "X-Picture-Taken: %.0f\r\n", $0.timeIntervalSince1970) } ?? ""
        var out = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body?.count ?? 0)\r\n\(when)Cache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        if let body { out.append(body) }
        return out
    }

    /// Where CameraHistory keeps an event's clip (its `file(_:_:)`): read here off the main thread.
    nonisolated private static func historyClip(_ key: String) -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Woodruff Family/CameraHistory/\(key).mp4")
    }
}

// MARK: Keeping the Apple TVs' cameras fresh

extension CameraShare {
    /// How long a camera an Apple TV asked for stays live after its last ask.
    static let warmFor: TimeInterval = 300

    /// An Apple TV (or an iPhone) asked for [key]'s camera at that size: its stream is kept live (started now if it
    /// isn't), and its picture at that size taken again as it goes stale, so the next ask is answered at once from what's
    /// kept.
    func watched(_ key: FrameKey) {
        let now = Date()
        askedAt[key.id] = now
        sideAskedAt[key] = now
        keepLive(key.id)
        if refresher == nil { refresher = Task { [weak self] in await self?.refresh() } }
    }

    func isStreaming(_ c: NWConnection) -> Bool { streamFPS[ObjectIdentifier(c)] != nil }

    private func keepLive(_ id: String) {
        guard !CameraStreams.shared.pinned.contains(id),
              let cam = NestCameras.shared.cameras.first(where: { $0.id == id }), cam.webRTC, cam.online else { return }
        CameraStreams.shared.keepPlaying(cam)
        keptForTV.insert(id)
    }

    /// Ten times a second while any camera is asked for (forty while a stream wants more than five pictures a second):
    /// each size of each one's picture is taken again when it's older than its quickest stream wants (once a second for
    /// one asked for in the last few seconds, every five otherwise). A size nobody has asked for in five minutes is no
    /// longer kept, and a camera no device has asked for in that long is let go.
    private func refresh() async {
        var kept = Date()
        while !Task.isCancelled {
            let now = Date()
            var quick = false
            for (id, at) in askedAt {
                let streams = streamFPS.values.filter { $0.id == id }
                if streams.isEmpty, now.timeIntervalSince(at) > Self.warmFor {
                    askedAt[id] = nil
                    for k in sideAskedAt.keys where k.id == id { sideAskedAt[k] = nil }
                    for k in latest.keys where k.id == id && k.side != 1280 { latest[k] = nil }
                    letGo(id)
                    continue
                }
                // Each size wanted: as quick as its quickest stream, else as a picture asked for lately.
                var every: [Int: Double] = [:]
                for st in streams { every[st.side] = min(every[st.side] ?? .infinity, 1 / st.fps) }
                for (k, t) in sideAskedAt where k.id == id && every[k.side] == nil && now.timeIntervalSince(t) <= Self.warmFor {
                    every[k.side] = now.timeIntervalSince(t) < 10 ? 1 : 5
                }
                for (side, interval) in every {
                    if interval < 0.2 { quick = true }
                    let key = FrameKey(id: id, side: side)
                    let age = latest[key].map { now.timeIntervalSince($0.at) } ?? .infinity
                    if age >= interval * 0.9, taking[key] == nil { Task { _ = await self.frame(key) } }
                }
            }
            // Every two seconds: a stream that stopped starts again, and its picture goes back off screen after the
            // camera was open on this Mac.
            if now.timeIntervalSince(kept) >= 2 {
                kept = now
                for id in keptForTV { keepLive(id) }
                // A size nobody has asked for in five minutes (an iPhone's tiles, gone home) isn't kept any more.
                for (k, t) in sideAskedAt where now.timeIntervalSince(t) > Self.warmFor && !streamFPS.values.contains(where: { $0.id == k.id && $0.side == k.side }) {
                    sideAskedAt[k] = nil
                    if k.side != 1280 { latest[k] = nil }
                }
            }
            if askedAt.isEmpty { refresher = nil; return }
            try? await Task.sleep(nanoseconds: quick ? 25_000_000 : 100_000_000)
        }
    }

    private func letGo(_ id: String) {
        guard keptForTV.remove(id) != nil else { return }
        // Kept live for something else too (Vehicle Alerts, or every camera kept ready on this Mac).
        if VehicleWatch.shared.keeps.contains(id) || CameraStreams.shared.warmed.contains(id) { return }
        CameraStreams.shared.stopKeeping(id)
    }

    static func isStream(_ request: Data) -> Bool { request.starts(with: Data("GET /mjpeg?".utf8)) }

    /// GET /mjpeg?id=<camera>&k=<key>&fps=<1–10>: the camera's pictures as they're taken, pushed down one connection
    /// (multipart/x-mixed-replace JPEGs, each with its age in X-Frame-Age): at most [fps] a second, and the latest
    /// again every three seconds when nothing new comes. It ends after ten minutes (the Apple TV asks again).
    func stream(_ request: String, _ c: NWConnection) {
        let line = request.components(separatedBy: "\r\n").first ?? ""
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let url = URLComponents(string: "http://x" + parts[1]) else { return reply(c, "404 Not Found", nil) }
        let q = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        if token == nil { token = CameraShareKey.token() }
        guard let token, q["k"] == token, let id = q["id"], !id.isEmpty else { return reply(c, "403 Forbidden", nil) }
        let fps = min(10, max(0.5, Double(q["fps"] ?? "") ?? 1))
        // [side]: how large (an iPhone's tiles ask for small ones); the Apple TVs don't say, and get 1280 as before.
        let frameKey = FrameKey(id: id, side: Self.side(q["side"]))
        let key = ObjectIdentifier(c)
        streamFPS[key] = (id, fps, frameKey.side)
        watched(frameKey)
        c.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in CameraShare.shared.streamFPS[key] = nil }
            default: break
            }
        }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        // Never longer than its ten minutes, even to an Apple TV that went away without a word (a send waiting on it
        // ends with the connection).
        DispatchQueue.main.asyncAfter(deadline: .now() + 610) { c.cancel() }
        Task { await self.pump(c, key, frameKey, fps) }
    }

    private func pump(_ c: NWConnection, _ key: ObjectIdentifier, _ frameKey: FrameKey, _ fps: Double) async {
        let began = Date()
        var sentAt: Date?
        var lastSend = Date.distantPast
        var lastAsk = Date()
        while streamFPS[key] != nil, Date().timeIntervalSince(began) < 600 {
            let now = Date()
            if now.timeIntervalSince(lastAsk) >= 1 { lastAsk = now; watched(frameKey) }
            if let f = latest[frameKey], now.timeIntervalSince(lastSend) >= 0.9 / fps,
               f.at != sentAt || now.timeIntervalSince(lastSend) >= 3 {
                // How old the camera's frame is (not only the picture made of it): a stream that stopped sending shows.
                let age = min(999_999, max(0, now.timeIntervalSince(f.shot)))
                var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(f.jpeg.count)\r\nX-Frame-Age: \(String(format: "%.1f", age))\r\n\r\n".utf8)
                part.append(f.jpeg)
                part.append(Data("\r\n".utf8))
                guard await send(c, part) else { break }
                sentAt = f.at
                lastSend = Date()
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        streamFPS[key] = nil
        c.cancel()
    }

    /// Sent (handed to the network, so a slow Apple TV is never sent more than it takes); false once it's gone.
    /// A part that hasn't gone in ten seconds (the device walked out of the Wi‑Fi's reach without a word) lets the
    /// connection go: its stream ends with it (`streamFPS`), and this Mac stops making that camera's pictures for it,
    /// which it did at the stream's rate for up to ten minutes.
    private func send(_ c: NWConnection, _ data: Data) async -> Bool {
        let giveUp = DispatchWorkItem { c.cancel() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: giveUp)
        let ok = await withCheckedContinuation { (k: CheckedContinuation<Bool, Never>) in
            c.send(content: data, completion: .contentProcessed { e in k.resume(returning: e == nil) })
        }
        giveUp.cancel()
        return ok
    }

    /// A camera's picture, with how many seconds old it is (X-Frame-Age: the Apple TVs and iPhones don't call one
    /// older than a few seconds live).
    private func replyFrame(_ c: NWConnection, _ shot: Shot) {
        replyFrame(c, shot.jpeg, age: Date().timeIntervalSince(shot.shot))
    }

    /// A picture with how many seconds old it is.
    private func replyFrame(_ c: NWConnection, _ jpeg: Data, age: Double) {
        let a = String(format: "%.1f", min(999_999, max(0, age)))
        var out = Data("HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\nX-Frame-Age: \(a)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)
        out.append(jpeg)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}

// MARK: The Google TVs' and the LG's camera alerts

/// The hub: each camera alert's close-up for the family's Google TVs and the LG, whose Woodruff apps show a camera
/// alert as a card that had no picture (nothing sent them one). Once per alert, as soon as its close-up is picked:
/// POST /api/camera-picture to every Woodruff TV this Mac is paired with (`Fleet.hubs`; the Apple TVs aren't among
/// them, and get theirs from GET /events), with the pairing key as every request to them carries it. It never holds
/// up an alert: it goes on its own, three seconds for each TV and once more at most, and a TV on a build from before
/// (it answers 404) is left be. A better picture of the same alert that comes in its first twenty seconds is sent the
/// same way: a TV puts it in the first one's place when its `rank` is higher (so the same picture reaching a TV twice,
/// from this Mac and passed on by a linked TV, changes nothing the second time; a TV on an older build keeps its first).
enum TVCameraPicture {
    /// How good a picture is, for a TV to tell a better one from the same one sent twice: the event's own picture
    /// over the stream's moment, that over a frame of the stream now, the camera's kept still last; and of two from
    /// the same place, the close-up over the whole picture. [source]: `EventPicture.Source`'s number (0 the best).
    nonisolated static func rank(source: Int?, cropped: Bool) -> Int {
        let place = max(0, 9 - (source ?? 9))
        return place * 2 + (cropped ? 1 : 0)
    }

    /// Added to the rank of a full-size picture that takes a small one's place: above every ordinary rank (19 at
    /// most), since a TV replaces a card's picture only for a higher one and the small picture may have come from a
    /// better place.
    static let overSmall = 20

    /// [kind]: doorbell, person, motion or vehicle. [file]: the close-up, or the whole picture when nothing was found
    /// to close in on ([cropped] false). [taken]: when the picture itself was taken (the event's time, or earlier for
    /// the camera's kept still).
    @MainActor
    static func send(camera: String, name: String, kind: String, event: String?, session: String?, at: Date, cropped: Bool, file: URL,
                     rank: Int = 0, taken: Date? = nil) {
        guard PushRelay.updaterRole() == "hub", !Demo.isOn else { return }
        let hubs = Fleet.shared.hubs
        guard !hubs.isEmpty else { return }
        let ms = Int64(at.timeIntervalSince1970 * 1000)
        let takenMs = taken.map { Int64($0.timeIntervalSince1970 * 1000) }
        Task.detached(priority: .utility) {
            guard let jpeg = await CameraEventMedia.smallJPEG(file, maxSide: 720, bytes: 150_000) else { return }
            // The names the TVs read it by are TVPictureMessage's, tested against the message the TVs' own tests keep.
            let fields = TVPictureMessage.fields(camera: camera, name: name, kind: kind, event: event, session: session, at: ms,
                                                 cropped: cropped, rank: rank, picture: jpeg.base64EncodedString(), taken: takenMs)
            guard let body = try? JSONSerialization.data(withJSONObject: fields) else { return }
            await withTaskGroup(of: Void.self) { group in
                for hub in hubs {
                    group.addTask {
                        let tv = TVTransport(hub.connection)
                        for attempt in 0..<2 {
                            do {
                                _ = try await tv.data("POST", "/api/camera-picture", body: body, timeout: 3)
                                return
                            } catch let e as TVError {
                                // It answered: an older build (404), a key it turns down, or anything else it won't
                                // take is not sent again. Anything but the older build is said in the log (a TV that
                                // turned every picture down left nothing there).
                                if let status = e.status, status < 500 {
                                    if status != 404 {
                                        PushRelay.log.notice("camera picture for \(name, privacy: .public): \(hub.name, privacy: .public) turned it down (\(status, privacy: .public))")
                                    }
                                    return
                                }
                            } catch {}
                            if attempt == 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                        }
                        PushRelay.log.notice("camera picture for \(name, privacy: .public): \(hub.name, privacy: .public) couldn’t be reached")
                    }
                }
            }
        }
    }
}
#endif
/// A Mac, an iPhone or an iPad tells the family's TVs each camera command it sends Google. Google lets the family's
/// sign-in send ten a minute, whichever device sends them, and each TV counts the household's before it starts a
/// stream (the TVs' POST /api/camera-commands: {"spent": {"<device>": [how many ms ago each went out]}}; ages, since
/// clocks differ). A TV passes what it hears on to the TVs linked to it, and forgets each command after a minute by
/// itself. (The iPhones' weren't told: a camera opened on a phone was counted by no TV, and a TV that then started
/// its own streams ran into Google's limit with nothing to say why.)
enum TVCameraCommands {
    private static let lock = NSLock()
    private static var sent: [Date] = []
    private static var telling = false

    /// This device's name among the devices a TV counts: its own, kept, and nothing that says whose it is.
    static let me: String = {
        let key = "cameraCommands.device"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        #if os(macOS)
        let kind = "mac-"
        #elseif os(tvOS)
        let kind = "appletv-"
        #else
        let kind = "phone-"
        #endif
        let made = kind + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        UserDefaults.standard.set(made, forKey: key)
        return made
    }()

    /// The commands of the last minute as ages in ms at [now], oldest first, from when each went out ([sent]).
    static func ages(_ sent: [Date], now: Date) -> [Int] {
        sent.map { Int((now.timeIntervalSince($0) * 1000).rounded()) }.filter { $0 >= 0 && $0 < 60_000 }.sorted(by: >)
    }

    /// A command is going out (any thread). The TVs are told a moment later, so a few sent together are told once.
    static func spent() {
        guard note() else { return }
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            await tell()
        }
    }

    /// Counts a command now. Whether a telling has to be started (none is waiting).
    private static func note() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        sent = sent.filter { now.timeIntervalSince($0) < 60 } + [now]
        if telling { return false }
        telling = true
        return true
    }

    /// What to tell now; the next command starts a new telling. On an iPhone, with the commands its notification
    /// add-on sent in the last minute (`CameraEventMedia.addOnCommands`: the add-on can't reach the TVs itself).
    private static func take() -> [Int] {
        lock.lock(); defer { lock.unlock() }
        telling = false
        #if os(iOS)
        return ages(sent + CameraEventMedia.addOnCommands(), now: Date())
        #else
        return ages(sent, now: Date())
        #endif
    }

    #if os(iOS)
    /// Woodruff came to the front: the commands its notification add-on sent in the last minute (an alert's snapshot,
    /// asked of Google while Woodruff was closed) are told now, if there are any.
    static func tellAddOns() {
        guard !CameraEventMedia.addOnCommands().isEmpty else { return }
        lock.lock()
        let start = !telling
        telling = true
        lock.unlock()
        guard start else { return }
        Task.detached(priority: .utility) { await tell() }
    }
    #endif

    private static func tell() async {
        let ages = take()
        guard !ages.isEmpty, let body = try? JSONSerialization.data(withJSONObject: ["spent": [me: ages]]) else { return }
        let hubs = await MainActor.run { Demo.isOn ? [] : Fleet.shared.hubs }
        await withTaskGroup(of: Void.self) { group in
            for hub in hubs {
                // Not sent again: a TV that's off or on an older build misses this one, and the next command tells it all.
                group.addTask { _ = try? await TVTransport(hub.connection).data("POST", "/api/camera-commands", body: body, timeout: 3) }
            }
        }
    }
}
