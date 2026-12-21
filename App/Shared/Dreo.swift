import SwiftUI
import CryptoKit
import WoodruffKit

/// Dreo fans (and purifiers), through the Dreo account, the way the Dreo app does it (Dreo has no public API;
/// this follows the open-source homebridge-dreo plugin). Sign in once with the Dreo email and password; the
/// fans show with the other devices on iPhone and Mac. Commands and live changes go over Dreo's web socket.
@Observable @MainActor
final class Dreo {
    static let shared = Dreo()

    // The Dreo app's own client (from homebridge-dreo).
    private static let clientID = "d8a56a73d93b427cad801116dc4d3188"
    private static let clientSecret = "2ac9b179f7e84be58bb901d6ed8bf374"
    private static let himei = "463299817f794e52a228868167df3f34"
    private static let ua = "dreo/2.8.1 (iPhone; iOS 18.0.0; Scale/3.00)"
    private static let fanPrefixes = ["DR-HTF", "DR-HAF", "DR-HPF", "DR-HCF", "DR-HAP"]
    /// How many speeds a model has, for when Dreo's list doesn't say (for the pedestal and floor circulators it
    /// only names a template): from homebridge-dreo and, the later ones, the Home Assistant Dreo integration, which
    /// keep these by model. A model in neither is taken to have 4. (A 9-speed DR-HPF022S taken for a 4-speed one
    /// went no higher than its speed 4 at "100%", and showed 100% for every speed above that.)
    private static let fallbackMaxSpeed = [
        "DR-HPF004S": 9, "DR-HPF007S": 9, "DR-HPF008S": 9, "DR-HTF024S": 9,
        "DR-HPF005S": 10, "DR-HPF015S": 12, "DR-HPF017S": 12, "DR-HPF020S": 9, "DR-HPF022S": 9, "DR-HPF025S": 9,
        "DR-HAF008S": 9, "DR-HTF011S": 9, "DR-HTF018S": 9, "DR-HTF021S": 12, "DR-HTF021AS": 12, "DR-HTF518S": 9,
        "DR-HCF001S": 12, "DR-HCF002S": 12, "DR-HCF007S": 12, "DR-HCF008S": 12, "DR-HCF010S": 12, "DR-HCF521S": 12,
    ]

    private(set) var error: String?
    private(set) var busy = false
    var connected: Bool { Keychain.get("dreo.email") != nil && Keychain.get("dreo.password") != nil }

    /// One fan as Dreo describes it, and how to talk to it.
    private struct Fan {
        var sn: String
        var name: String
        var model: String
        var room: String?
        var maxSpeed: Int
        var powerKey = "poweron"
        var swingKey: String?
        var on = false
        var level = 1
        var swing = false
        /// Dreo's cloud can reach it (state "connected"); off the Wi‑Fi or unplugged, it can't.
        var online = true
        /// The key its mode is under ("mode"; "windtype" on the tower fans without it) and the mode it's in:
        /// 1 is Normal; see `autoMode`.
        var modeKey: String?
        var mode: Int?
    }

    /// The number a model gives its Auto mode, where it has one known for sure. In Auto the fan picks its own speed
    /// from the room's temperature, and goes back to that speed moments after one is set by hand: a room sitting at
    /// the line between two speeds has it speeding up and slowing down again every few minutes.
    /// (Ceiling fans' 4 is reverse and purifiers' modes are words; two pedestal models are listed either way round
    /// by those who've worked Dreo's numbers out, so they're left alone.)
    private static func autoMode(_ model: String) -> Int? {
        if model.hasPrefix("DR-HCF") || model.hasPrefix("DR-HAP") || model == "DR-HPF017S" || model == "DR-HPF025S" { return nil }
        return 4
    }

    private func inAuto(_ f: Fan) -> Bool {
        guard let mode = f.mode else { return false }
        return mode == Self.autoMode(f.model)
    }

    /// The keys that swing a fan, in the order they're preferred when a fan reports more than one: tower fans
    /// use "oscon" (older ones "shakehorizon"), air circulators "hoscon" or the "oscmode" bitmask.
    private static let swingKeys = ["oscon", "shakehorizon", "hoscon", "oscmode"]

    private var server = "us"
    private var token = ""
    private var fans: [String: Fan] = [:]
    private var socket: URLSessionWebSocketTask?
    private var socketFailures = 0
    private var loop: Task<Void, Never>?
    private var keepalive: Task<Void, Never>?
    /// The socket of the moment is open: something has gone through on it or come in (until then it's still connecting).
    @ObservationIgnored private var socketOpen = false
    /// A socket has been open since the app started: the next one to open is a reconnect.
    @ObservationIgnored private var hadSocket = false
    /// When the socket last carried anything from Dreo (a fan's report, or the answer to a ping).
    @ObservationIgnored private var heardAt = Date.distantPast
    /// Dreo's server has answered a ping: only then does one going unanswered mean the socket is dead.
    @ObservationIgnored private var answersPings = false
    /// When the fans' states were last read.
    @ObservationIgnored private var readAt = Date.distantPast
    /// The fans have been read since the app opened (until then Home shows the ones kept from last time).
    @ObservationIgnored private var published = false

    // MARK: Record

    /// What each fan last showed as ("on 75% (speed 3 of 4)"), to note when it changes.
    @ObservationIgnored private var lastShown: [String: String] = [:]
    /// Each fan's last few lines of the record, and the burst being gathered for the family's diagnostics log.
    @ObservationIgnored private var lately: [String: [(at: Date, line: String)]] = [:]
    @ObservationIgnored private var burst: [String: [String]] = [:]
    @ObservationIgnored private var burstAt: [String: Date] = [:]
    @ObservationIgnored private var firstRead: Set<String> = []

    /// Writes a line of the record: what Dreo said of a fan, what went to it, what was shown for it, and how the
    /// connection is doing (`DreoLog`: on a Mac, ~/Library/Logs/Woodruff Family/dreo.log). So a fan that changes
    /// without being asked can be looked into afterwards: whether the fan reported it, how, and whether anything
    /// was sent from here. [asked]: a change went from this device; those few seconds also go as one line to the
    /// family's diagnostics log, which every Mac keeps, so which device sent a change (an iPhone too) can be read
    /// there. No sign-in, key, serial number or address is written.
    private func record(_ sn: String?, _ text: String, asked: Bool = false) {
        let now = Date()
        // Two fans of one name (the family's two are both "Air Circulator") are told apart by their models.
        let who = sn.flatMap { fans[$0] }.map { f in fans.values.filter { $0.name == f.name }.count > 1 ? "\(f.name) \(f.model)" : f.name }
        DreoLog.write("\(DreoLog.stamp.string(from: now)) \(who ?? "Dreo"): \(text)")
        guard let sn else { return }
        let line = "\(DreoLog.time.string(from: now)) \(text)"
        lately[sn] = Array(((lately[sn] ?? []) + [(now, line)]).suffix(8))
        if burst[sn] != nil {
            burst[sn]?.append(line)
        } else if asked, (burstAt[sn] ?? .distantPast) < now.addingTimeInterval(-20) {
            // With what led up to it (the report that changed it comes just before).
            burstAt[sn] = now
            burst[sn] = (lately[sn] ?? []).filter { $0.at > now.addingTimeInterval(-3) }.map(\.line)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                guard let self, let lines = self.burst[sn] else { return }
                self.burst[sn] = nil
                let name = self.fans[sn]?.name ?? "A fan"
                Diagnostics.shared.noteTiming(String("Dreo, \(name): \(lines.joined(separator: "; "))".prefix(560)))
            }
        }
    }

    /// A state as a line: "poweron=1 windlevel=3" (without what names the fan's hardware or its network).
    private func pairs(_ d: [String: Any], upTo: Int = 400) -> String {
        let keys = d.keys.sorted().filter { k in !["mac", "ssid", "token", "hardware", "firmware", "ota"].contains { k.lowercased().contains($0) } }
        // Each line of the record is one line: a value that is itself a list (a timer) is written without its line
        // breaks.
        return String(keys.map { "\($0)=\(d[$0] ?? "")" }.joined(separator: " ")
            .split(whereSeparator: { $0 == " " || $0.isNewline }).joined(separator: " ").prefix(upTo))
    }

    func start() {
        guard connected, loop == nil, !Demo.isOn else { return }
        loop = Task { [weak self] in
            // Every minute each fan's state; every ten, the list too (fans added, renamed or moved in the Dreo app).
            var n = 0
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(full: n % 10 == 0)
                n += 1
                // Every three minutes while the app isn't in use.
                await Fleet.pause(inUse: 60, idle: 180)
            }
        }
    }

    func signIn(email: String, password: String) async {
        let e = email.trimmingCharacters(in: .whitespacesAndNewlines), p = password
        guard !e.isEmpty, !p.isEmpty else { error = "Enter your Dreo email and password."; return }
        busy = true; error = nil
        defer { busy = false }
        Keychain.set(e, for: "dreo.email")
        Keychain.set(p, for: "dreo.password")
        token = ""
        server = "us"   // a new account starts on the US servers; the login moves it to the EU's if it lives there
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        await refresh(full: true)
        if error != nil {
            Keychain.set(nil, for: "dreo.email"); Keychain.set(nil, for: "dreo.password")
        } else {
            start()
        }
    }

    func signOut() {
        loop?.cancel(); loop = nil
        keepalive?.cancel(); keepalive = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        Keychain.set(nil, for: "dreo.email"); Keychain.set(nil, for: "dreo.password")
        token = ""
        server = "us"
        socketFailures = 0
        error = nil
        published = false
        pending = []
        fans = [:]
        for t in confirms.values { t.cancel() }
        confirms = [:]
        sentAt = [:]
        wanted = [:]
        socketOpen = false
        hadSocket = false
        lastShown = [:]
        lately = [:]
        burst = [:]
        burstAt = [:]
        firstRead = []
        AccessoryStore.shared.fromDreo = []
    }

    // MARK: Account

    /// A sign-in on its way: everyone else waits for it (two at once would each get a key, and the socket opened
    /// with the first one would be dropped).
    @ObservationIgnored private var loggingIn: Task<Void, Error>?

    private func login() async throws {
        if let running = loggingIn { return try await running.value }
        let t = Task { try await self.loginNow() }
        loggingIn = t
        defer { loggingIn = nil }
        try await t.value
    }

    private func loginNow() async throws {
        guard let email = Keychain.get("dreo.email"), let password = Keychain.get("dreo.password") else { throw OAuthRelay.Failure.refused("Sign in to Dreo.") }
        let hash = Insecure.MD5.hash(data: Data(password.utf8)).map { String(format: "%02x", $0) }.joined()
        func attempt() async throws -> [String: Any] {
            try await request("POST", "/api/oauth/login", body: [
                "client_id": Self.clientID, "client_secret": Self.clientSecret, "email": email, "encrypt": "ciphertext",
                "grant_type": "email-password", "himei": Self.himei, "password": hash, "scope": "all",
            ], auth: false)
        }
        var data = try await attempt()
        // European accounts live on Dreo's EU servers.
        if (data["region"] as? String)?.uppercased() == "EU", server != "eu" {
            server = "eu"
            data = try await attempt()
        }
        guard let t = data["access_token"] as? String else { throw OAuthRelay.Failure.refused("Dreo didn’t accept that email and password.") }
        token = t
    }

    private func request(_ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil, auth: Bool = true, retried: Bool = false) async throws -> [String: Any] {
        guard var c = URLComponents(string: "https://app-api-\(server).dreo-tech.com\(path)") else { throw OAuthRelay.Failure.refused("Dreo answered oddly.") }
        c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } + [URLQueryItem(name: "timestamp", value: String(Int(Date().timeIntervalSince1970 * 1000)))]
        guard let url = c.url else { throw OAuthRelay.Failure.refused("Dreo answered oddly.") }
        var r = URLRequest(url: url, timeoutInterval: 15)
        r.httpMethod = method
        r.setValue(Self.ua, forHTTPHeaderField: "ua")
        r.setValue("en", forHTTPHeaderField: "lang")
        r.setValue("okhttp/4.9.1", forHTTPHeaderField: "user-agent")
        if auth { r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        if let body {
            r.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "content-type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (d, resp) = try await URLSession.shared.data(for: r)
        let json = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            token = ""
            // The sign-in ran out: sign in again with the saved email and password and ask once more, rather than
            // showing "expired" until the next minute's look.
            if auth, !retried {
                try await login()
                return try await request(method, path, query: query, body: body, auth: auth, retried: true)
            }
            throw OAuthRelay.Failure.refused(auth ? "Dreo signed Woodruff out. Sign in again in \(devicesSettingsPath)."
                                                  : "Dreo didn’t accept that email and password.")
        }
        guard code == 200 else { throw OAuthRelay.Failure.refused((json["msg"] as? String).map { "Dreo: \($0)" } ?? "Dreo answered \(code).") }
        if let c = json["code"] as? Int, c != 0 {
            throw OAuthRelay.Failure.refused((json["msg"] as? String).map { "Dreo: \($0)" } ?? "Dreo refused (\(c)).")
        }
        return json["data"] as? [String: Any] ?? [:]
    }

    // MARK: Fans

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshingFull = false

    /// Reads the fans again. Only one runs at a time; anyone else waits for it (and a full one asked for while a
    /// quick one runs goes after it).
    func refresh(full: Bool) async {
        guard connected else { return }
        if let running = refreshing {
            let wasFull = refreshingFull
            await running.value
            if !full || wasFull { return }
            // Another caller may have started the full one meanwhile.
            if let again = refreshing, again != running { await again.value; return }
        }
        refreshingFull = full
        let t = Task { await self.load(full: full) }
        refreshing = t
        await t.value
        if refreshing == t { refreshing = nil }
    }

    private func load(full: Bool) async {
        guard connected else { return }
        do {
            if token.isEmpty { try await login() }
            if socket == nil { openSocket() }
            if full || fans.isEmpty {
                let list = (try await request("GET", "/api/app/index/family/room/devices"))["list"] as? [[String: Any]] ?? []
                var next: [String: Fan] = [:]
                for d in list {
                    guard let sn = d["sn"] as? String, let model = d["model"] as? String,
                          Self.fanPrefixes.contains(where: { model.hasPrefix($0) }) else { continue }
                    let speedConf = ((d["controlsConf"] as? [String: Any])?["control"] as? [[String: Any]])?.first { ($0["type"] as? String) == "Speed" }
                    let maxText = ((speedConf?["items"] as? [[String: Any]])?.dropFirst().first?["text"]).map { "\($0)" }
                    let max = maxText.flatMap(Int.init) ?? Self.fallbackMaxSpeed[model] ?? 4
                    if fans[sn] == nil {
                        let from = maxText.flatMap(Int.init) != nil ? "as Dreo lists it" : Self.fallbackMaxSpeed[model] != nil ? "not in Dreo's list: this model's" : "not in Dreo's list: assumed"
                        DreoLog.write("\(DreoLog.stamp.string(from: Date())) \(d["deviceName"] as? String ?? "A fan"): model \(model), \(max) speeds (\(from))")
                    }
                    var f = fans[sn] ?? Fan(sn: sn, name: d["deviceName"] as? String ?? "Dreo Fan", model: model, maxSpeed: max)
                    f.name = d["deviceName"] as? String ?? f.name
                    f.room = (d["roomName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    f.maxSpeed = max
                    // Some lists say outright whether the fan is reachable; the state read below has the final word.
                    if let v = d["online"] ?? d["connected"], !(v is NSNull) { f.online = bool(v) }
                    next[sn] = f
                }
                fans = next
            }
            var failures = 0
            var lastFailure: Error?
            for sn in Array(fans.keys) {
                let asked = Date()
                let state: [String: Any]
                do {
                    state = try await request("GET", "/api/user-device/device/state", query: ["deviceSn": sn])
                } catch {
                    failures += 1
                    lastFailure = error
                    continue
                }
                guard let mixed = state["mixed"] as? [String: Any] else { continue }
                // A change sent while this was being read (or just before, Dreo's cloud still catching up) mustn't
                // be undone by it: the fan's own report, and the check a few seconds after the change, say how it is.
                if let sent = sentAt[sn], sent > asked.addingTimeInterval(-5) { continue }
                let read = mixed.mapValues { ($0 as? [String: Any])?["state"] ?? $0 }
                let was = fans[sn].map { "\($0.on) \($0.level) \($0.online)" }
                apply(sn, read, initial: true, held: true)
                if firstRead.insert(sn).inserted {
                    record(sn, "first read: \(pairs(read, upTo: 1500))")
                } else if fans[sn].map({ "\($0.on) \($0.level) \($0.online)" }) != was {
                    record(sn, "read: \(pairs(read))")
                }
            }
            if token.isEmpty { try await login() }   // a 401 on a state read: sign in again for the socket and next time
            // Not one fan could be read (Dreo's cloud or the network down): said, as SmartThings does, rather than the
            // last states shown as current with the error cleared (the wake's tries again then passed Dreo by).
            if let lastFailure, failures == fans.count { throw lastFailure }
            if error != nil { error = nil }
            readAt = Date()
            publish()
        } catch {
            self.error = error.localizedDescription
            if !connected { return }
            // Nothing from Dreo yet since the app opened: the fans kept from last time don't show as they were then
            // ("Speed 3"), but as not responding until Dreo answers.
            if !published {
                let kept = AccessoryStore.shared.fromDreo
                let dimmed = kept.map { d -> HomeDevice in
                    var d = d
                    d.reachable = false
                    return d
                }
                if dimmed != kept { AccessoryStore.shared.fromDreo = dimmed }
            }
        }
    }

    /// Takes a fan's state (from a full read, or a live report). [held]: it's Dreo's word, so what the fan was just
    /// asked for stands against it until that change's own check (`Wanted`).
    private func apply(_ sn: String, _ s: [String: Any], initial: Bool = false, held: Bool = false) {
        guard var f = fans[sn] else { return }
        if initial {
            // Ceiling fans with a light switch the fan with "fanon" ("poweron" is the whole unit there).
            f.powerKey = s["fanon"] != nil ? "fanon" : "poweron"
            f.swingKey = Self.swingKeys.first { s[$0] != nil } ?? f.swingKey
            f.modeKey = ["mode", "windtype"].first { s[$0] != nil } ?? f.modeKey
        }
        if f.swingKey == nil { f.swingKey = Self.swingKeys.first { s[$0] != nil } }
        var s = s
        if held, var w = wanted[sn] {
            if w.at.timeIntervalSinceNow < -Self.holdAtMost {
                wanted[sn] = nil
            } else {
                var kept: [String] = []
                for (k, want) in w.params {
                    guard let got = s[k] else { continue }
                    if same(got, want) {
                        w.said = true
                        w.changed = false
                    } else {
                        s[k] = nil
                        if w.said { w.changed = true }
                        kept.append("\(k)=\(got) (asked for \(want))")
                    }
                }
                wanted[sn] = w
                if !kept.isEmpty { record(sn, "not shown: \(kept.sorted().joined(separator: " "))") }
            }
        }
        if let v = s["connected"], !(v is NSNull) { f.online = bool(v) }
        if let v = s[f.powerKey] { f.on = bool(v) }
        if let v = s["windlevel"] as? NSNumber { f.level = max(1, min(f.maxSpeed, v.intValue)) }
        if let k = f.swingKey, let v = s[k] { f.swing = bool(v) }
        if let k = f.modeKey, let v = s[k] as? NSNumber { f.mode = v.intValue }
        fans[sn] = f
    }

    /// What Dreo says of something is what was asked for.
    private func same(_ got: Any, _ want: Any) -> Bool {
        if let w = want as? Bool { return bool(got) == w }
        if let w = want as? Int { return (got as? NSNumber)?.intValue == w }
        return false
    }

    private func bool(_ v: Any) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let t = v as? String { return ["true", "1", "on", "yes"].contains(t.lowercased()) }
        return false
    }

    private func publish() {
        let list = fans.values.map { f -> HomeDevice in
            var d = HomeDevice(id: "dreo:" + f.sn, name: f.name, source: "dreo", kind: .fan, zone: f.room, status: "")
            d.isOn = f.on
            d.product = f.model
            d.speed = Int((Double(f.level) * 100 / Double(max(1, f.maxSpeed))).rounded())
            d.swing = f.swingKey == nil ? nil : f.swing
            d.reachable = f.online
            d.status = !f.online ? "Offline" : !f.on ? "Off"
                : "Speed \(f.level) of \(f.maxSpeed)" + (inAuto(f) ? " · Auto" : "") + (f.swing ? " · Oscillating" : "")
            return d
        }
        // By name (two of the same name in a steady order, so the list doesn't seem to change when it hasn't).
        .sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
        // Only a real change reaches Home: most of the fans' live reports and each minute's read change nothing.
        if AccessoryStore.shared.fromDreo != list { AccessoryStore.shared.fromDreo = list }
        published = true
        for f in fans.values {
            let shown = !f.online ? "offline" : f.on ? "on, speed \(f.level) of \(f.maxSpeed)" + (inAuto(f) ? ", in Auto" : "") : "off"
            if let was = lastShown[f.sn], was != shown { record(f.sn, "shows \(shown) (was \(was))") }
            lastShown[f.sn] = shown
        }
    }

    // MARK: Live connection

    private func openSocket() {
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        socketOpen = false
        guard !token.isEmpty, let url = URL(string: "wss://wsb-\(server).dreo-tech.com/websocket?accessToken=\(token)&timestamp=\(Int(Date().timeIntervalSince1970 * 1000))") else { return }
        let ws = URLSession.shared.webSocketTask(with: url)
        socket = ws
        ws.resume()
        listen(ws)
        record(nil, "socket opening")
        // The server's answer to a ping is the first sign that it's open (anything else that gets through counts too).
        ws.sendPing { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor in
                guard let self else { return }
                self.answersPings = true
                if self.socket === ws {
                    self.heardAt = Date()
                    self.opened()
                }
            }
        }
        // Dreo's server drops a quiet socket: say "2" every 15 s (as the Dreo app does). If that can't be
        // sent, the socket is dead; ending it makes the listener reconnect.
        keepalive?.cancel()
        keepalive = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.socket === ws, !Task.isCancelled else { return }
                do { try await self.put("2", on: ws) } catch {
                    if self.socket === ws { ws.cancel(with: .abnormalClosure, reason: nil) }
                    return
                }
                guard self.socket === ws else { return }
                // It has held for a quarter of a minute: the next drop reconnects at once again.
                if self.socketFailures != 0 { self.socketFailures = 0 }
                self.ping(ws)
            }
        }
        // Anything waiting for the socket goes now (sends wait for the handshake).
        flush()
    }

    /// Sends on the socket, giving it ten seconds. One that hasn't gone through by then (the connection never
    /// finished opening, or died with its buffer full) fails here and ends the socket, so the listener reconnects:
    /// it would otherwise wait for the system to give up, over a minute later, with every change behind it.
    private func put(_ text: String, on ws: URLSessionWebSocketTask) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            ws.send(.string(text)) { error in
                guard once.take() else { return }
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard once.take() else { return }
                self.record(nil, "socket ended: a send didn't go through in ten seconds")
                ws.cancel(with: .abnormalClosure, reason: nil)
                done.resume(throwing: URLError(.timedOut))
            }
        }
        if socket === ws { opened() }
    }

    /// The socket of the moment is open. After a reconnect the fans are read again, unless they've only just been:
    /// what they reported while it was down never arrived.
    private func opened() {
        guard !socketOpen else { return }
        socketOpen = true
        let again = hadSocket
        hadSocket = true
        record(nil, again ? "socket open again" : "socket open")
        if again, refreshing == nil, readAt.timeIntervalSinceNow < -20 { Task { await self.refresh(full: false) } }
    }

    /// Asks Dreo's server to answer. A socket that died without saying so (the Wi‑Fi changed, the phone slept) still
    /// takes what's sent and drops it, so only an answer shows it's alive: with none in ten seconds it's ended, and
    /// the listener reconnects. (Only once the server has answered a ping at all.)
    private func ping(_ ws: URLSessionWebSocketTask) {
        let asked = Date()
        ws.sendPing { [weak self] error in
            guard error == nil else { return }
            Task { @MainActor in
                guard let self else { return }
                self.answersPings = true
                if self.socket === ws { self.heardAt = Date() }
            }
        }
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self, self.socket === ws, self.answersPings, self.heardAt < asked else { return }
            self.record(nil, "socket ended: no answer to a ping in ten seconds")
            ws.cancel(with: .abnormalClosure, reason: nil)
        }
    }

    private func listen(_ ws: URLSessionWebSocketTask) {
        ws.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.socket === ws else { return }
                switch result {
                case .success(let m):
                    self.heardAt = Date()
                    self.opened()
                    var text: String?
                    switch m {
                    case .string(let t): text = t
                    case .data(let d): text = String(data: d, encoding: .utf8)
                    @unknown default: text = nil
                    }
                    if let text, let d = text.data(using: .utf8),
                       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                       let sn = o["devicesn"] as? String {
                        // A fan's own message: the socket works, so the next drop reconnects at once again.
                        if self.socketFailures != 0 { self.socketFailures = 0 }
                        let method = o["method"] as? String
                        self.record(sn, "heard \(method ?? "?"): \(self.pairs(o["reported"] as? [String: Any] ?? [:]))")
                        if method == "device-offline" {
                            // The fan dropped off its Wi‑Fi (Dreo says so with nothing else in the message).
                            if self.fans[sn]?.online == true {
                                self.fans[sn]?.online = false
                                self.publish()
                            }
                        } else if let reported = o["reported"] as? [String: Any] {
                            // Back on it: Dreo sends the fan's whole state with that.
                            if method == "device-online" { self.fans[sn]?.online = true }
                            self.apply(sn, reported, held: true)
                            self.publish()
                        }
                    }
                    self.listen(ws)
                case .failure:
                    // Dropped: open again, waiting longer each time it keeps failing (a second up to a minute; Dreo
                    // drops sockets as a matter of course, and one that had held reconnects at once). The saved
                    // sign-in is reused; it's only renewed every few failures in case it ran out.
                    // A command waiting to go doesn't wait for the back-off: it reopens straight away.
                    self.socket = nil
                    self.socketOpen = false
                    self.keepalive?.cancel(); self.keepalive = nil
                    self.socketFailures += 1
                    let wait = self.pending.isEmpty ? min(60, pow(2, Double(min(self.socketFailures - 1, 6)))) : 1
                    self.record(nil, "socket dropped (\(self.socketFailures) in a row), opening again in \(Int(wait)) s")
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard self.connected, self.socket == nil else { return }
                    if self.socketFailures % 3 == 0 || self.token.isEmpty { _ = try? await self.login() }
                    if !self.token.isEmpty, self.socket == nil { self.openSocket() }
                }
            }
        }
    }

    // MARK: Commands

    /// A change waiting to go to a fan (kept until the socket takes it; newer changes to the same fan merge in).
    private struct Command {
        var sn: String
        var params: [String: Any]
        var at: Date
        /// What goes first, as its own message: leaving Auto, before the speed that's then to hold.
        var first: [String: Any]?
    }
    private var pending: [Command] = []
    private var flushing = false

    func send(_ d: HomeDevice, _ cmd: DeviceCommand) {
        let sn = String(d.id.dropFirst(5))
        guard let f = fans[sn] else {
            // Shown from last time, but Dreo hasn't answered since the app opened: ask now, then carry it out
            // (a tap used to do nothing at all here).
            guard connected else { error = "Sign in to Dreo in \(devicesSettingsPath)."; return }
            Task {
                await refresh(full: true)
                if fans[sn] != nil { send(d, cmd) } else if error == nil { error = "Dreo doesn’t list \(d.name) any more." }
            }
            return
        }
        guard f.online else { error = "\(f.name) is offline. Check it’s plugged in and on the Wi‑Fi."; return }
        var params: [String: Any] = [:]
        var first: [String: Any]?
        switch cmd {
        case .power(let on): params[f.powerKey] = on
        case .speed(let pct):
            if pct <= 0 { params[f.powerKey] = false }
            else {
                params[f.powerKey] = true
                params["windlevel"] = max(1, min(f.maxSpeed, Int((Double(pct) * Double(f.maxSpeed) / 100).rounded())))
                // In Auto the fan would go back to its own speed moments later: a speed set by hand takes it out of
                // Auto (to Normal), so it holds. On, that goes first as its own message and the speed after it. Off,
                // it goes in one with the power: a fan coming on returns to the mode it remembers, and only what
                // comes with the power-on stands against that.
                if inAuto(f), let k = f.modeKey {
                    if f.on { first = [k: 1] } else { params[k] = 1 }
                }
            }
        case .swing(let on):
            guard let k = f.swingKey else { return }
            params[k] = k == "oscmode" ? (on ? 1 : 0) : on
        default: return
        }
        // Show it straight away; Dreo's report confirms it.
        let all = params.merging(first ?? [:]) { speed, _ in speed }
        record(sn, "asked from here\(Fleet.shared.isActive ? "" : " (app not in use)"): \(pairs(all))", asked: true)
        apply(sn, all)
        publish()
        error = nil
        sentAt[sn] = Date()
        var w = wanted[sn] ?? Wanted(params: [:], at: Date())
        w.params.merge(all) { _, new in new }
        if let first { w.first = first }
        w.at = Date()
        w.said = false
        w.changed = false
        w.again = false
        w.rechecked = false
        wanted[sn] = w
        confirmSoon(sn)
        if let i = pending.firstIndex(where: { $0.sn == sn }) {
            pending[i].params.merge(params) { _, new in new }
            pending[i].at = Date()
            if let first { pending[i].first = first }
        } else {
            pending.append(Command(sn: sn, params: params, at: Date(), first: first))
        }
        flush()
    }

    /// When a change last went to each fan: state reads begun before then don't undo it.
    @ObservationIgnored private var sentAt: [String: Date] = [:]
    @ObservationIgnored private var confirms: [String: Task<Void, Never>] = [:]

    /// What a fan was last asked for. Until the check a few seconds after it went, nothing else Dreo says of that
    /// fan's speed or power shows in its place: a report that was already on its way, one for an earlier change, the
    /// fan coming on at the speed it remembers. (Each used to show as it came, so a fan set to 75% could show 50,
    /// then 100, then 75.)
    private struct Wanted {
        var params: [String: Any]
        /// When it went (or was asked for, while it waits for the socket).
        var at: Date
        /// Dreo has since said the same of the fan: the change arrived.
        var said = false
        /// And after that, something else: the fan has been changed again (at the fan itself, or by the Dreo app).
        var changed = false
        /// It has been sent a second time.
        var again = false
        /// Its check has been put off once (see `confirmSoon`).
        var rechecked = false
        /// The part of it that went first, as its own message (`Command.first`).
        var first: [String: Any]?
    }
    @ObservationIgnored private var wanted: [String: Wanted] = [:]
    /// The longest a change stands against Dreo's word (its own check ends that about six seconds after it went).
    private static let holdAtMost: Double = 15

    /// Reads the fan's state a few seconds after the last change to it, so one Dreo didn't carry out (the fan
    /// dropped off its Wi‑Fi, the command was lost) shows as it really is in moments, not at the next minute's
    /// refresh. Until then the fan shows as it was asked to be.
    private func confirmSoon(_ sn: String) {
        confirms[sn]?.cancel()
        confirms[sn] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled else { return }
            // Still waiting for the socket: its check comes once it has gone.
            guard !self.pending.contains(where: { $0.sn == sn }) else { self.confirms[sn] = nil; return }
            let read = try? await self.request("GET", "/api/user-device/device/state", query: ["deviceSn": sn])
            // Changed again meanwhile: that change's own check looks later.
            guard !Task.isCancelled, (self.sentAt[sn] ?? .distantPast) < Date().addingTimeInterval(-5) else { return }
            self.confirms[sn] = nil
            guard let mixed = read?["mixed"] as? [String: Any] else {
                // Dreo couldn't be asked: the fan's own reports show again.
                self.wanted[sn] = nil
                self.record(sn, "check: Dreo couldn't be asked")
                return
            }
            let state = mixed.mapValues { ($0 as? [String: Any])?["state"] ?? $0 }
            self.record(sn, "check: \(self.pairs(state.filter { ["poweron", "fanon", "windlevel", "connected", "mode", "windtype"].contains($0.key) }))")
            if let w = self.wanted[sn], state["connected"].map({ $0 is NSNull || self.bool($0) }) ?? true,
               w.params.contains(where: { k, want in state[k].map { !self.same($0, want) } ?? false }) {
                // Dreo's cloud doesn't have the fan as it was asked to be.
                if !w.said {
                    if !w.again, w.at.timeIntervalSinceNow > -12 {
                        // And nothing since has said it changed: the change was lost on the way (a socket that had
                        // died without saying so takes what's sent and drops it). Once more, on a new socket; that
                        // one's check then shows the fan as it is. (Not when this check ran late, the app having
                        // been away: the fan may have been changed by hand since.)
                        self.wanted[sn]?.again = true
                        self.record(sn, "not carried out and nothing said of it: sending once more", asked: true)
                        var params = w.params
                        for k in (w.first ?? [:]).keys { params[k] = nil }
                        self.pending.append(Command(sn: sn, params: params, at: Date(), first: w.first))
                        self.openSocket()
                        self.flush()
                        return
                    }
                } else if !w.changed, !w.rechecked {
                    // But the fan itself said it changed, and nothing else since: the cloud is behind the fan.
                    // It's asked once more in a few seconds, rather than the old speed shown in between.
                    self.wanted[sn]?.rechecked = true
                    self.wanted[sn]?.at = Date()
                    self.record(sn, "Dreo's cloud is behind the fan: checking once more")
                    self.confirmSoon(sn)
                    return
                }
            }
            self.wanted[sn] = nil
            self.apply(sn, state)
            self.publish()
        }
    }

    /// Sends what's waiting, opening the socket (and signing in) first if it's down. A send that fails ends the
    /// socket; the listener reopens it and the command goes then, so nothing is dropped. Changes more than two
    /// minutes old are let go (a fan shouldn't come on long after it was asked).
    /// A change as Dreo's socket takes it.
    private func message(_ sn: String, _ params: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: ["devicesn": sn, "method": "control", "params": params, "timestamp": Int(Date().timeIntervalSince1970 * 1000)]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func flush() {
        guard !flushing, !pending.isEmpty, connected else { return }
        flushing = true
        Task {
            defer { flushing = false }
            pending.removeAll { $0.at.timeIntervalSinceNow < -120 }
            if socket == nil {
                if token.isEmpty { do { try await login() } catch { self.error = "Couldn’t reach Dreo."; return } }
                // openSocket flushes too; it's skipped while this one runs, so carry on here.
                if socket == nil { openSocket() }
            }
            guard socket != nil else { error = "Couldn’t reach Dreo."; return }
            while let c = pending.first {
                // The socket of the moment (refresh may have replaced it meanwhile).
                guard let ws = socket else { return }
                // Grown old while this waited (the app was put to sleep in the middle of it): let go here too.
                guard c.at.timeIntervalSinceNow > -120 else { pending.removeFirst(); continue }
                guard let text = message(c.sn, c.params) else { pending.removeFirst(); continue }
                do {
                    if let first = c.first, let lead = message(c.sn, first) {
                        try await put(lead, on: ws)
                        record(c.sn, "sent \(pairs(first)) (out of Auto first)")
                        if let i = pending.firstIndex(where: { $0.sn == c.sn }) { pending[i].first = nil }
                        // The fan takes one thing at a time: the speed a moment after it.
                        try? await Task.sleep(nanoseconds: 300_000_000)
                    }
                    try await put(text, on: ws)
                    record(c.sn, "sent \(pairs(c.params))")
                    // A change that waited for the socket counts from now: the fan only just got it.
                    sentAt[c.sn] = Date()
                    var w = wanted[c.sn] ?? Wanted(params: c.params, at: Date())
                    w.at = Date()
                    wanted[c.sn] = w
                    confirmSoon(c.sn)
                    // Changed again while it was going: it stays, and the loop sends the newer one.
                    if let i = pending.firstIndex(where: { $0.sn == c.sn }), pending[i].at == c.at { pending.remove(at: i) }
                } catch {
                    // The socket is dead: end it so the listener reconnects (quickly, since something waits).
                    // (If it was already replaced, try the new one.)
                    guard socket === ws else { continue }
                    ws.cancel(with: .abnormalClosure, reason: nil)
                    return
                }
            }
        }
    }
}

/// The file the Dreo record is kept in: on a Mac next to the updater's logs (~/Library/Logs/Woodruff Family/dreo.log),
/// elsewhere in the app's caches. Started again once it's past a megabyte.
private enum DreoLog {
    static let stamp: DateFormatter = formatter("yyyy-MM-dd HH:mm:ss.SSS")
    static let time: DateFormatter = formatter("HH:mm:ss.S")
    private static let queue = DispatchQueue(label: "com.woodruff.family.dreo-log", qos: .utility)

    private static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    private static let file: URL? = {
        #if os(macOS)
        guard let lib = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return nil }
        let dir = lib.appendingPathComponent("Logs/Woodruff Family", isDirectory: true)
        #else
        guard let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("dreo.log")
    }()

    static func write(_ line: String) {
        queue.async {
            guard let file else { return }
            let data = Data((line + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: file) {
                defer { try? h.close() }
                if let size = try? h.seekToEnd(), size > 1 << 20 { try? h.truncate(atOffset: 0) }
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: file)
            }
        }
    }
}

/// Done once, by whichever of two gets there first (a send going through, or its time running out).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false
    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

/// The Dreo part of Settings → Smart Home → Devices.
struct DreoSection: View {
    private let dreo = Dreo.shared
    @State private var email = Keychain.get("dreo.email") ?? ""
    @State private var password = ""

    var body: some View {
        Section {
            // A sign-in saves the email and password before Dreo answers: the form stays until it has.
            if dreo.connected && !dreo.busy {
                LabeledContent("Fans", value: "\(AccessoryStore.shared.fromDreo.count)")
                Button("Refresh") { Task { await dreo.refresh(full: true) } }
                Button("Disconnect", role: .destructive) { dreo.signOut() }
            } else {
                TextField("Dreo Email", text: $email)
                    .autocorrectionDisabled()
                    #if os(iOS) || os(tvOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                    #endif
                SecureField("Dreo Password", text: $password)
                Button {
                    Task { await dreo.signIn(email: email, password: password); if dreo.connected { password = "" } }
                } label: {
                    HStack { Text("Sign In to Dreo"); if dreo.busy { Spacer(); ProgressView() } }
                }
                .disabled(dreo.busy || email.isEmpty || password.isEmpty)
            }
            if let e = dreo.error { Text(e).foregroundStyle(Palette.attention) }
        } header: { Text("Dreo") } footer: {
            Text("Tower fans, air circulators, ceiling fans and purifiers: on and off, speed and oscillation, on iPhone and Mac. Dreo has no official way in for other apps, so this signs in the way the Dreo app does; if Dreo changes it, it may stop until Woodruff is updated.")
        }
    }
}
