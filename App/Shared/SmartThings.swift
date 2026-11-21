import SwiftUI
import UserNotifications
import WoodruffKit

/// Samsung SmartThings: the washer, dryer, fridge, oven, dishwasher (and any other SmartThings device), over
/// Samsung's official API. Signed in once with the family's own SmartThings app keys; works on iPhone and Mac.
@Observable @MainActor
final class SmartThings {
    static let shared = SmartThings()
    static let api = "https://api.smartthings.com/v1"
    static let tokenURL = "https://auth-global.api.smartthings.com/oauth/token"
    /// Asked for in turn: the app's keys may have been made with fewer of these, and SmartThings refuses
    /// a sign-in that asks for any it doesn't have.
    static let scopeSets = ["r:devices:* x:devices:* r:locations:*", "r:devices:* x:devices:*", "r:devices:$ x:devices:$", "r:devices:*"]

    private(set) var error: String?
    private(set) var busy = false
    var connected: Bool { Keychain.get("st.refresh") != nil || Keychain.get("st.token") != nil }

    private var devices: [[String: Any]] = []
    /// Each appliance's last full status and its capabilities, for its controls.
    private(set) var raw: [String: [String: Any]] = [:]
    private(set) var capabilities: [String: Set<String>] = [:]
    private var roomNames: [String: String] = [:]
    private var loop: Task<Void, Never>?
    private var lastMachine: [String: String] = [:]

    // MARK: How often SmartThings is asked
    //
    // SmartThings counts every call: 100,000 a month for the whole family on its developer plan (keys with no plan stop
    // working after 15 December 2026), and 12 a minute for any one device. Every Mac, iPhone, iPad and Apple TV used
    // to ask about every device's status and health every 30 seconds: about two million calls a month. So:
    //
    // - A round is one call where SmartThings allows it: the device list with every device's status and health in
    //   it (`wholeList`). Where its answer leaves the statuses out, each device is asked on its own, and then only
    //   the ones worth asking (`plan(for:)`): not a thermostat or room sensor Apple Home already supplies, not one
    //   SmartThings has had offline for days, and, with nobody looking, only the machines that can finish a cycle.
    //   Those are still read once an hour, and health is asked once an hour rather than at every round.
    // - The Mac that sends the family's alerts does a round every ten minutes around the clock. Every other device
    //   does one as the app comes into use (two minutes apart at the least) and, while it stays in use, every two
    //   minutes where a round is one call and every ten where each device is asked on its own; none while it isn't.
    // - A washer, dryer, dishwasher or oven in a cycle is read on its own until it stops: every minute on the Mac
    //   that sends the alerts, so "done" comes on time. Elsewhere, while the app is in use, every five minutes and
    //   every minute as its end nears; its time left counts down in between from what it last said (`countDown`).
    // - A device's open page reads it at most every 30 seconds (every five minutes once it has been open for ten).
    // - When SmartThings says to wait (429) or that this app's access has stopped (402), nothing is asked until the
    //   wait is over, and what's shown stays as it was.
    // - Every call is counted, and the count is written to the device log each hour (`noteCalls`).

    /// Between rounds, on the Mac that sends the alerts and wherever the app is in use.
    static let roundEvery: TimeInterval = 600
    /// Between a round and the next one made because the app came into use.
    static let wakeGap: TimeInterval = 120
    /// Between looks at what is asked slowly: the device list, each device's health, and the devices left out of the
    /// ordinary rounds.
    static let slowEvery: TimeInterval = 3600
    /// Between reads of a machine in a cycle.
    static let cycleEvery: TimeInterval = 60
    /// Between reads of a device whose page is open.
    static let pageEvery: TimeInterval = 30
    /// Offline for this long with nothing reported since, a device is taken to be really gone rather than switched off.
    static let longGone: TimeInterval = 3 * 86_400
    /// The clock the polling goes by (the test rig puts its own in, to run an hour in a moment).
    static var now: () -> Date = { Date() }

    @ObservationIgnored private var listedAt: Date?
    @ObservationIgnored private var roomsAt: Date?
    /// When the last round ended (whether or not it could read anything).
    @ObservationIgnored private var roundAt: Date?
    /// When each device's status was last read, and its health last asked, by the app's id for it.
    @ObservationIgnored private var statusAt: [String: Date] = [:]
    @ObservationIgnored private var healthAt: [String: Date] = [:]
    /// When each device was last asked for on its own, whether or not it answered (one that can't be read isn't
    /// asked any more often for that).
    @ObservationIgnored private var triedAt: [String: Date] = [:]
    /// What SmartThings last said of each device's health (its state, and since when): it stands between askings.
    @ObservationIgnored private var healthKept: [String: [String: Any]] = [:]
    /// The device list is asked with every device's status and health in it, one call for the whole house. When an
    /// answer left the statuses out, each device is asked on its own until this time (then the whole list is tried
    /// again).
    @ObservationIgnored private var oneByOneUntil: Date?
    /// A lock SmartThings lists twice shows once: the device ids of the copies left out (not read, not listed).
    @ObservationIgnored private var twins: Set<String> = []
    @ObservationIgnored private var wasInUse = false
    /// Calls made to SmartThings since the app opened.
    @ObservationIgnored private(set) var calls = 0
    @ObservationIgnored private var callsNoted: (hour: Int, count: Int)?

    func start() {
        guard loop == nil, !Demo.isOn else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// Whether someone may be looking at what SmartThings says: the app is in use (on the Mac, a window can be seen).
    private var inUse: Bool {
        guard Fleet.shared.isActive else { return false }
        #if os(iOS) || os(tvOS)
        // The system also starts the app by itself, behind everything else: nobody is looking then.
        return UIApplication.shared.applicationState != .background
        #else
        return true
        #endif
    }

    /// Whether the device list can be asked with every status and health in it right now.
    private func wholeList(_ now: Date) -> Bool {
        guard let until = oneByOneUntil else { return true }
        if now >= until { oneByOneUntil = nil; return true }
        return false
    }

    /// One look at the clock, every couple of seconds: whatever is due is read (see "How often SmartThings is asked").
    func tick() async {
        guard connected else { return }
        let now = Self.now()
        noteCalls(now)
        let inUse = self.inUse, sender = PushRelay.shared.isSender
        let cameIntoUse = inUse && !wasInUse
        wasInUse = inUse
        if inUse, now.timeIntervalSince(countedAt ?? .distantPast) >= 30 {
            countedAt = now
            countDown()
        }
        guard resting(now) == nil, inUse || sender else { return }
        let since = roundAt.map { now.timeIntervalSince($0) } ?? .infinity
        // A round that couldn't read anything is tried again sooner: after two minutes, then four, eight… up to an
        // hour (something wrong for days isn't asked about every two minutes of them).
        let retry = min(Self.slowEvery, Self.wakeGap * pow(2, Double(min(max(roundsFailed, 1), 6) - 1)))
        // While someone may be looking and a round is a single call (`wholeList`), every two minutes rather than ten:
        // a door locked by hand, or a washer started at the machine, shows within two minutes. (About 40,000 calls
        // a month for the family at that rate. Each device asked on its own, a round is a dozen calls: every ten.)
        let every = inUse && wholeList(now) ? Self.wakeGap : Self.roundEvery
        if since >= (error == nil ? every : retry) || (cameIntoUse && since >= Self.wakeGap) {
            await refresh(full: false)
            return
        }
        for id in cyclesDue(now, everyMinute: sender) { _ = await look(id) }
    }

    @ObservationIgnored private var countedAt: Date?
    /// How many rounds running couldn't read anything.
    @ObservationIgnored private var roundsFailed = 0

    /// The time left on a machine in a cycle counts down between reads, from what it last said: no call is made.
    private func countDown() {
        var list = AccessoryStore.shared.fromSmartThings
        var changed = false
        for (i, d) in list.enumerated() where d.machineState == "run" && d.reachable && d.endsAt != nil {
            let id = String(d.id.dropFirst(3))
            // (Not while a command owns its tile.)
            guard !pending.contains(d.id), holdUntil[d.id].map({ $0 <= Date() }) ?? true, let status = raw[d.id],
                  let dev = devices.first(where: { ($0["deviceId"] as? String) == id }),
                  let again = make(dev, status, health: healthKept[d.id]), again.machineState == "run", again.status != d.status else { continue }
            list[i].status = again.status
            changed = true
        }
        if changed { AccessoryStore.shared.fromSmartThings = list }
    }

    /// When each machine's cycle (or its pause) was first seen.
    @ObservationIgnored private var cycle: [String: (state: String, since: Date)] = [:]

    /// The machines in a cycle that are due a read of their own: [everyMinute] (the Mac that sends the alerts), or
    /// every five minutes and every minute from five before the cycle is due to end. Not for ever: a machine that
    /// says it's running long after it was due to end (it dropped off the Wi‑Fi mid-cycle, and its last word
    /// stands), or one left paused, goes back to being read with the rounds.
    private func cyclesDue(_ now: Date, everyMinute: Bool) -> [String] {
        AccessoryStore.shared.fromSmartThings.compactMap { d -> String? in
            guard let c = cycle[d.id], d.machineState == c.state, d.reachable, !twins.contains(String(d.id.dropFirst(3))) else { return nil }
            let lasted = now.timeIntervalSince(c.since)
            var gap = Self.cycleEvery
            if c.state == "pause" {
                guard lasted < 600 else { return nil }
            } else {
                // Until half an hour past when it's due to end; with no end known, for four hours.
                let known = d.endsAt.flatMap { $0 > c.since ? $0 : nil }
                let end = known ?? c.since.addingTimeInterval(4 * 3600)
                guard now < end.addingTimeInterval(1800), lasted < 12 * 3600 else { return nil }
                if !everyMinute, known == nil || now < end.addingTimeInterval(-300) { gap = 300 }
            }
            if let at = lastAsked(d.id), now.timeIntervalSince(at) < gap { return nil }
            return String(d.id.dropFirst(3))
        }
    }

    /// When a device was last read, or last asked for on its own without an answer.
    private func lastAsked(_ key: String) -> Date? {
        guard let read = statusAt[key] else { return triedAt[key] }
        return triedAt[key].map { max($0, read) } ?? read
    }

    /// The count of calls, written to the device log once an hour (`DeviceLog`), so the real rate can be read later.
    private func noteCalls(_ now: Date) {
        let hour = Int(now.timeIntervalSince1970 / 3600)
        guard let noted = callsNoted else { callsNoted = (hour, calls); return }
        guard hour != noted.hour else { return }
        callsNoted = (hour, calls)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let from = f.string(from: Date(timeIntervalSince1970: Double(noted.hour) * 3600)), to = f.string(from: Date(timeIntervalSince1970: Double(hour) * 3600))
        let how = wholeList(now) ? "the whole house in one call" : "each device on its own"
        DeviceLog.note("SmartThings", "calls", steady: "calls | \(calls - noted.count) from \(from) to \(to) | \(calls) since the app opened | \(how)\(PushRelay.shared.isSender ? " | sends the alerts" : "")")
    }

    // MARK: Sign-in

    var clientID: String { Keychain.get("st.client") ?? "" }

    /// Signed in with Samsung (renews by itself for good). A pasted token, which Samsung makes last only 24 hours,
    /// is then never used, even if an old one comes back from another device.
    var usesAccount: Bool {
        Keychain.get("st.refresh") != nil && Keychain.get("st.client") != nil && Keychain.get("st.secret") != nil
    }

    /// Signs in through Samsung with the family's SmartThings app (its Client ID and Secret).
    func signIn(clientID: String, secret: String) async {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines), sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !sec.isEmpty else { error = "Enter the Client ID and Secret first."; return }
        busy = true; error = nil
        defer { busy = false }
        do {
            var code: String?
            var lastError: Error?
            for scopes in Self.scopeSets {
                do {
                    code = try await OAuthRelay().signIn { state in
                        var c = URLComponents(string: "https://api.smartthings.com/oauth/authorize")!
                        c.queryItems = [
                            URLQueryItem(name: "client_id", value: id), URLQueryItem(name: "response_type", value: "code"),
                            URLQueryItem(name: "redirect_uri", value: OAuthRelay.redirect), URLQueryItem(name: "scope", value: scopes),
                            URLQueryItem(name: "state", value: state),
                        ]
                        return c.url!
                    }
                    break
                } catch {
                    lastError = error
                    // Only a scope the app wasn't made with is worth another try with fewer.
                    guard error.localizedDescription.contains("scope") else { throw error }
                    try? await Task.sleep(nanoseconds: 800_000_000)  // let the last sign-in sheet close first
                }
            }
            guard let code else {
                throw OAuthRelay.Failure.refused("SmartThings refused the permissions (\(lastError?.localizedDescription ?? "invalid scope")). Make sure the SmartThings app was created with r:devices:* and x:devices:*.")
            }
            let t = try await formPost(Self.tokenURL, ["grant_type": "authorization_code", "code": code, "client_id": id, "redirect_uri": OAuthRelay.redirect], basic: (id, sec))
            Keychain.set(id, for: "st.client")
            Keychain.set(sec, for: "st.secret")
            store(t)
            await refresh(full: true)
        } catch { self.error = error.localizedDescription }
    }

    func signOut() {
        for k in ["st.access", "st.refresh", "st.expires", "st.token"] { Keychain.set(nil, for: k) }
        devices = []
        raw = [:]
        capabilities = [:]
        lastMachine = [:]
        lastRun = [:]
        cycle = [:]
        commandError = [:]
        unmet = [:]
        pending = []
        holdUntil = [:]
        changedAt = [:]
        listedAt = nil
        roomsAt = nil
        roundAt = nil
        statusAt = [:]
        healthAt = [:]
        triedAt = [:]
        roundsFailed = 0
        healthKept = [:]
        sitting = [:]
        twins = []
        oneByOneUntil = nil
        restUntil = nil
        restWords = nil
        refusals = 0
        error = nil
        AccessoryStore.shared.fromSmartThings = []
    }

    private func store(_ t: [String: Any]) {
        if let a = t["access_token"] as? String { Keychain.set(a, for: "st.access") }
        if let r = t["refresh_token"] as? String { Keychain.set(r, for: "st.refresh") }
        let exp = (t["expires_in"] as? Double) ?? Double((t["expires_in"] as? Int) ?? 3600)
        Keychain.set(String(Date().addingTimeInterval(exp - 120).timeIntervalSince1970), for: "st.expires")
        Keychain.set(nil, for: "st.token")
    }

    @ObservationIgnored private var renewing: Task<String, Error>?
    /// A renewal key SmartThings turned down: it isn't sent again (asking with a dead key over and over helps no one).
    /// A newer one, from another of the family's devices or a new sign-in, is tried as soon as it's here.
    @ObservationIgnored private var rejectedRefresh: String?
    static let waitingForMac = "SmartThings is waiting for a Mac at home to renew its sign-in."
    static let signInAgain = "SmartThings signed this device out. It comes back when your devices at home pass on their sign-in, or sign in again in Settings."

    /// The sign-in to use. A renewal runs one at a time (the renewal key works once, so two at once would
    /// sign the loser out); everyone else waits for it.
    private func token(force: Bool = false) async throws -> String {
        if !usesAccount, let pat = Keychain.get("st.token") { return pat }
        // An old pasted token alongside the Samsung sign-in: drop it everywhere (the removal syncs).
        if Keychain.get("st.token") != nil { Keychain.set(nil, for: "st.token") }
        if !force, let a = Keychain.get("st.access"), let e = Keychain.get("st.expires").flatMap(Double.init), e > Date().timeIntervalSince1970 { return a }
        #if os(iOS) || os(tvOS)
        // The Macs (always at home) renew the family's sign-in and pass it on; an iPhone renewing too would leave
        // them holding a key SmartThings no longer takes. So for an hour after it runs out, the iPhone waits for
        // theirs, and renews by itself only after that (no Mac about).
        if let e = Keychain.get("st.expires").flatMap(Double.init), Date().timeIntervalSince1970 >= e,
           Date().timeIntervalSince1970 < e + 3600 {
            return try await fromMac(newer: true)
        }
        #endif
        #if os(tvOS)
        // The Apple TV never renews the family's sign-in itself (the Macs do, and pass it on): it reads the
        // family's copy and uses the new key once it's there.
        return try await fromMac(newer: false)
        #else
        if let running = renewing { return try await running.value }
        let t = Task { try await self.renew() }
        renewing = t
        defer { renewing = nil }
        return try await t.value
        #endif
    }

    /// A look for the sign-in a Mac renewed and passed on, shared by every request waiting for it: each ran a look of
    /// its own, which reads the family's copy on the TVs and sends all of this device's settings to every device
    /// (`syncNow`), twice for each appliance in a round. One that found nothing makes the requests after it fail at
    /// once for a minute, rather than look again.
    @ObservationIgnored private var macLook: Task<String, Error>?
    @ObservationIgnored private var macLookFailedAt: Date?

    /// The access key a Mac passed on: with [newer], only one other than the one here when the look began (that one
    /// has run out); without, any that hasn't run out.
    private func fromMac(newer: Bool) async throws -> String {
        if let running = macLook { return try await running.value }
        if let at = macLookFailedAt, Date().timeIntervalSince(at) < 60 { throw OAuthRelay.Failure.refused(Self.waitingForMac) }
        let t = Task { () async throws -> String in
            let before = Keychain.get("st.access")
            func fresh() -> String? {
                guard let a = Keychain.get("st.access"), !newer || a != before,
                      let e = Keychain.get("st.expires").flatMap(Double.init), e > Date().timeIntervalSince1970 else { return nil }
                return a
            }
            // The family's copy on the TVs, read now (at home, or away through Tailscale) rather than at the next round.
            await SettingsSync.shared.syncNow()
            if let a = fresh() { return a }
            if newer {
                // A moment more for one coming straight across the Wi‑Fi.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if let a = fresh() { return a }
            }
            throw OAuthRelay.Failure.refused(Self.waitingForMac)
        }
        macLook = t
        defer { macLook = nil }
        do {
            let a = try await t.value
            macLookFailedAt = nil
            return a
        } catch {
            macLookFailedAt = Date()
            throw error
        }
    }

    private func renew() async throws -> String {
        guard let r = Keychain.get("st.refresh"), let id = Keychain.get("st.client"), let sec = Keychain.get("st.secret") else {
            throw OAuthRelay.Failure.refused("Sign in to SmartThings again.")
        }
        if r == rejectedRefresh { throw OAuthRelay.Failure.refused(Self.signInAgain) }
        do {
            let t = try await formPost(Self.tokenURL, ["grant_type": "refresh_token", "refresh_token": r, "client_id": id], basic: (id, sec))
            store(t)
        } catch {
            // Another of the family's devices renewed first (the renewal key works once) and its new key has
            // arrived by sync in the meantime: use that one rather than giving up.
            var newer = Keychain.get("st.refresh")
            if newer == r {
                // Its new key may still be on its way here: the TVs' copy read now (at home, or away through
                // Tailscale), then a moment more for one coming straight across the Wi‑Fi.
                await SettingsSync.shared.syncNow()
                newer = Keychain.get("st.refresh")
                if newer == r {
                    try? await Task.sleep(nanoseconds: 4_000_000_000)
                    newer = Keychain.get("st.refresh")
                }
            }
            guard let newer, newer != r else {
                // Turned down (not a network hiccup): keep it from being sent again, and say so plainly.
                if case OAuthRelay.Failure.refused(let m) = error, m.localizedCaseInsensitiveContains("invalid") {
                    rejectedRefresh = r
                    throw OAuthRelay.Failure.refused(Self.signInAgain)
                }
                throw error
            }
            if let a = Keychain.get("st.access"), let e = Keychain.get("st.expires").flatMap(Double.init), e > Date().timeIntervalSince1970 {
                return a
            }
            let t = try await formPost(Self.tokenURL, ["grant_type": "refresh_token", "refresh_token": newer, "client_id": id], basic: (id, sec))
            store(t)
        }
        return Keychain.get("st.access") ?? ""
    }

    /// SmartThings said no: the HTTP code and its words (with any details it gave).
    struct APIError: LocalizedError {
        var code: Int
        var message: String
        var errorDescription: String? { message }
    }

    static let busy = "SmartThings is busy and asked Woodruff to wait. It will ask again shortly."
    static let needsPlan = "SmartThings has stopped this app’s access because it needs a SmartThings API plan."

    /// SmartThings said to wait (too many questions) or has stopped this app's access (no plan): nothing is asked of
    /// it until then, and what's shown stays as it was.
    @ObservationIgnored private var restUntil: Date?
    @ObservationIgnored private var restWords: String?
    @ObservationIgnored private var restCode = 429
    /// How many times running SmartThings has said to wait (each wait is longer than the last).
    @ObservationIgnored private var refusals = 0

    /// Why nothing is being asked right now; nil when SmartThings can be asked.
    private func resting(_ at: Date? = nil) -> String? {
        guard let until = restUntil else { return nil }
        if (at ?? Self.now()) >= until {
            restUntil = nil
            return nil
        }
        return restWords
    }

    private func rest(_ seconds: TimeInterval, _ words: String, code: Int) {
        let until = Self.now().addingTimeInterval(seconds)
        restUntil = max(restUntil ?? until, until)
        restWords = words
        restCode = code
        if error != words { error = words }
    }

    /// Whether SmartThings' words for a refusal are about the app's plan (rather than this sign-in).
    nonisolated private static func saysNoPlan(_ words: String?) -> Bool {
        let about: Set<String> = ["plan", "plans", "subscription", "billing", "payment", "quota", "deactivated"]
        return (words ?? "").lowercased().split(whereSeparator: { !$0.isLetter }).contains { about.contains(String($0)) }
    }

    private func call(_ method: String, _ path: String, _ body: Any? = nil, retried: Bool = false) async throws -> [String: Any] {
        guard let url = URL(string: Self.api + path) else { throw OAuthRelay.Failure.refused("SmartThings answered oddly.") }
        // Told to wait: nothing is read until the wait is over (a change someone asks for still goes, and says so if
        // it's refused too).
        if method == "GET", let words = resting() { throw APIError(code: restCode, message: words) }
        var r = URLRequest(url: url, timeoutInterval: 20)
        r.httpMethod = method
        r.setValue("Bearer \(try await token(force: retried))", forHTTPHeaderField: "Authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        calls += 1
        // Sent, and its answer read, off the main actor (a round reads every appliance, several at once).
        let answer = try await Self.fetch(r)
        let code = answer.code, json = answer.json
        guard (200..<300).contains(code) else {
            let words = Self.errorWords(json)
            // No plan for the app's keys (SmartThings' API is paid for from 15 December 2026): asked again in an hour.
            if code == 402 || ((code == 401 || code == 403) && Self.saysNoPlan(words)) {
                rest(3600, Self.needsPlan, code: code)
                throw APIError(code: code, message: Self.needsPlan)
            }
            // Too many questions: not another until the time it gives (a minute when it gives none, and longer each
            // time it says so again).
            if code == 429 {
                // (Several asked at once and all turned away are the one refusal.)
                if resting() == nil { refusals += 1 }
                let wait = answer.retryAfter ?? min(3600, 60 * pow(2, Double(min(refusals, 7) - 1)))
                rest(min(86_400, max(1, wait)), Self.busy, code: 429)
                throw APIError(code: 429, message: Self.busy)
            }
            // Signed in with an account (not a pasted token) and the sign-in ran out early: renew once and retry.
            if code == 401, !retried, usesAccount {
                return try await call(method, path, body, retried: true)
            }
            if code == 401 {
                throw OAuthRelay.Failure.refused(usesAccount
                    ? "Samsung signed this out. Sign In with Samsung again."
                    : "The pasted token ran out (Samsung makes them last 24 hours). Sign In with Samsung instead: it stays signed in.")
            }
            throw APIError(code: code, message: words ?? "SmartThings answered \(code).")
        }
        refusals = 0
        return json
    }

    /// What SmartThings answered: its HTTP code and its JSON (read off the main actor, then only handed over).
    private struct Answer: @unchecked Sendable {
        var code: Int
        var json: [String: Any]
        /// How long it said to wait before asking again (`Retry-After`), in seconds.
        var retryAfter: TimeInterval?
    }

    /// Sends [request] and reads the JSON that comes back, off the main actor.
    nonisolated private static func fetch(_ request: URLRequest) async throws -> Answer {
        let (d, resp) = try await URLSession.shared.data(for: request)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        return Answer(code: code, json: json, retryAfter: http?.value(forHTTPHeaderField: "Retry-After").flatMap(wait))
    }

    /// `Retry-After`: a number of seconds, or the time to come back at.
    nonisolated private static func wait(_ header: String) -> TimeInterval? {
        let text = header.trimmingCharacters(in: .whitespaces)
        if let seconds = Double(text) { return seconds }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f.date(from: text).map { $0.timeIntervalSinceNow }
    }

    /// `{"error": {"message": "…", "details": [{"message": "…"}]}}` → "…: …".
    nonisolated private static func errorWords(_ json: [String: Any]) -> String? {
        guard let err = json["error"] as? [String: Any] else { return nil }
        var parts: [String] = []
        if let m = err["message"] as? String, !m.isEmpty { parts.append(m) }
        for detail in err["details"] as? [[String: Any]] ?? [] {
            if let m = detail["message"] as? String, !m.isEmpty, !parts.contains(m) { parts.append(m) }
        }
        return parts.isEmpty ? nil : parts.joined(separator: ": ")
    }

    // MARK: Devices

    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private var refreshingFull = false
    @ObservationIgnored private var refreshGen = 0
    /// After a command, the appliance's own re-read owns its tile for a few seconds (a poll that read it a moment
    /// before the command landed would otherwise put the old state back).
    @ObservationIgnored private var holdUntil: [String: Date] = [:]
    /// When each appliance's tile was last updated outside the poll (a re-read or a tap).
    @ObservationIgnored private var changedAt: [String: Date] = [:]
    /// Cycles the family stopped from here (so stopping one isn't announced as "done").
    @ObservationIgnored private var userStopped: [String: Date] = [:]

    /// Reads everything again. Only one runs at a time; anyone else waits for it (and a full one asked for
    /// while a quick one runs goes after it). [full]: someone asked for everything (a pull on the devices list,
    /// Refresh in Settings): the list, the rooms and every device, whatever the clock says is due.
    func refresh(full: Bool) async {
        guard connected else { return }
        let now = Self.now()
        // Told to wait: nothing is asked, and what's shown stays.
        guard resting(now) == nil else { return }
        // Read a moment ago (the app's own look as it comes to the front, then Home's, then the clock's): what's
        // shown is as new as SmartThings has. Longer where each device is a call of its own. One that couldn't read
        // anything is tried again as soon as it's asked for.
        if refreshing == nil, error == nil, let at = roundAt {
            let gap = full ? 10 : wholeList(now) ? Self.pageEvery : Self.wakeGap
            if now.timeIntervalSince(at) < gap { return }
        }
        if let running = refreshing {
            let wasFull = refreshingFull
            await running.value
            if !full || wasFull { return }
            // Another full one asked for meanwhile may have started already: that one is waited for (two asked for
            // during a quick one each ran their own, side by side).
            if let again = refreshing, again != running, refreshingFull { await again.value; return }
        }
        refreshGen += 1
        let gen = refreshGen
        refreshingFull = full
        let t = Task { await self.load(full: full) }
        refreshing = t
        await t.value
        if refreshGen == gen { refreshing = nil }
    }

    /// A read that failed for no reason SmartThings gave (the network blinked, its servers hiccuped) is tried once
    /// more a moment later, rather than shown as something being wrong.
    private func twice<T>(_ read: () async throws -> T) async throws -> T {
        do {
            return try await read()
        } catch {
            guard Self.worthAnotherTry(error) else { throw error }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            return try await read()
        }
    }

    /// Not a refusal (told to wait, no plan, not allowed, not found) and not a sign-in that needs renewing elsewhere.
    private static func worthAnotherTry(_ error: Error) -> Bool {
        if let api = error as? APIError { return api.code >= 500 || api.code == 0 }
        return !(error is OAuthRelay.Failure)
    }

    /// The device list: with every device's status and health in it ([whole]), or just the devices.
    private func list(whole: Bool) async throws -> [[String: Any]] {
        var path = whole ? "/devices?includeStatus=true&includeHealth=true" : "/devices"
        var items: [[String: Any]] = []
        for _ in 0..<5 {
            let page = try await call("GET", path)
            items += page["items"] as? [[String: Any]] ?? []
            // A long list comes in pages.
            guard let next = ((page["_links"] as? [String: Any])?["next"] as? [String: Any])?["href"] as? String,
                  next.hasPrefix(Self.api) else { break }
            path = String(next.dropFirst(Self.api.count))
        }
        return items
    }

    /// A device's status as the list carried it (each capability's `status`), in the shape its own status comes in
    /// (`components` → part → capability → attribute); nil when the list carried none for it.
    private static func carried(_ dev: [String: Any]) -> [String: Any]? {
        var comps: [String: Any] = [:]
        var any = false
        for comp in dev["components"] as? [[String: Any]] ?? [] {
            guard let cid = comp["id"] as? String else { continue }
            var caps: [String: Any] = [:]
            for c in comp["capabilities"] as? [[String: Any]] ?? [] {
                guard let id = c["id"] as? String, let status = c["status"] as? [String: Any] else { continue }
                caps[id] = status
                any = true
            }
            comps[cid] = caps
        }
        return any ? ["components": comps] : nil
    }

    /// A device as the list describes it, without the status and health that came along (kept elsewhere).
    private static func bare(_ dev: [String: Any]) -> [String: Any] {
        var dev = dev
        dev["healthState"] = nil
        if let comps = dev["components"] as? [[String: Any]] {
            dev["components"] = comps.map { comp -> [String: Any] in
                var comp = comp
                if let caps = comp["capabilities"] as? [[String: Any]] {
                    comp["capabilities"] = caps.map { c -> [String: Any] in
                        var c = c
                        c["status"] = nil
                        return c
                    }
                }
                return comp
            }
        }
        return dev
    }

    /// The locks SmartThings lists more than once (the same label and the same capabilities: one lock, linked
    /// twice), each group's device ids in SmartThings' order.
    private func doubles(_ known: [[String: Any]]) -> [[String]] {
        var groups: [String: [String]] = [:]
        var order: [String] = []
        for dev in known {
            guard let id = dev["deviceId"] as? String, caps(dev).contains("lock") else { continue }
            let label = ((dev["label"] as? String) ?? (dev["name"] as? String) ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            let same = label + "|" + allCaps(dev).sorted().joined(separator: ",")
            if groups[same] == nil { order.append(same) }
            groups[same, default: []].append(id)
        }
        return order.compactMap { groups[$0] }.filter { $0.count > 1 }
    }

    /// Of a lock listed more than once, the one to show: one SmartThings says it can reach before one it says it
    /// can't, then the one whose health SmartThings updated last (the first in its order when that doesn't settle it).
    private func shown(of group: [String]) -> String {
        func rank(_ id: String) -> (Int, Date) {
            let health = healthKept["st:" + id]
            return (Self.online(health) == true ? 1 : 0, (health?["lastUpdatedDate"] as? String).flatMap(Self.date) ?? .distantPast)
        }
        var best = group[0], bestRank = rank(group[0])
        for id in group.dropFirst() {
            let r = rank(id)
            if r > bestRank { best = id; bestRank = r }
        }
        return best
    }

    /// What a room sensor has and nothing more (an ecobee's: its temperature, whether anyone is there).
    private static let roomSensor: Set<String> = ["temperatureMeasurement", "relativeHumidityMeasurement", "motionSensor", "occupancySensor",
                                                  "presenceSensor", "battery", "healthCheck", "refresh"]

    /// SmartThings has had it offline for days and it has reported nothing since: really gone (unplugged, off the
    /// Wi‑Fi), not just switched off for the night.
    private func dormant(_ key: String, _ now: Date) -> Bool {
        guard let status = raw[key], let health = healthKept[key], Self.reaches(health, status) == false else { return false }
        let since = (health["lastUpdatedDate"] as? String).flatMap(Self.date) ?? .distantPast
        return now.timeIntervalSince(max(since, Self.newestDate(status) ?? .distantPast)) > Self.longGone
    }

    /// Whether a device's status, and its health with it, are asked for on this round where each device is a call of
    /// its own (see "How often SmartThings is asked"). [was]: the device as it was last shown.
    private func plan(for dev: [String: Any], key: String, full: Bool, inUse: Bool, was: HomeDevice?, homeThermostat: Bool, homeSensors: Bool,
                      now: Date) -> (status: Bool, health: Bool) {
        if full { return (true, true) }
        let c = caps(dev)
        // Nobody is looking (the Mac that sends the alerts, its windows shut): only what can finish a cycle.
        guard inUse || Self.machines.contains(where: { c.contains($0.legacy) || c.contains($0.modern) }) else { return (false, false) }
        let statusAge = statusAt[key].map { now.timeIntervalSince($0) } ?? .infinity
        let healthAge = healthAt[key].map { now.timeIntervalSince($0) } ?? .infinity
        // Apple Home already supplies it (the ecobee and its room sensors come through both): read once an hour, so
        // what SmartThings says of it isn't old for ever. Its status says whether it's connected; health isn't asked.
        if let was, (was.kind == .thermostat && homeThermostat) || (was.kind == .sensor && homeSensors && c.isSubset(of: Self.roomSensor)) {
            return (statusAge >= Self.slowEvery, false)
        }
        // Gone for days: looked at once an hour (anything it reports shows it's back), its health four times a day.
        if dormant(key, now) { return (statusAge >= Self.slowEvery, healthAge >= 6 * 3600) }
        // Health once an hour while someone may be looking. With nobody looking it's only asked of a machine that has
        // reported nothing for days, to learn whether it's gone.
        guard healthAge >= Self.slowEvery else { return (true, false) }
        let quiet = inUse ? false : raw[key].flatMap { Self.newestDate($0) }.map { now.timeIntervalSince($0) > Self.longGone } ?? false
        return (true, inUse || quiet)
    }

    private func load(full: Bool) async {
        let now = Self.now()
        defer { roundAt = Self.now() }
        let inUse = self.inUse
        /// What the list itself said of each device (its status and health came with it), by device id.
        var carried: [String: Reading] = [:]
        let listDue = full || devices.isEmpty || (listedAt.map { now.timeIntervalSince($0) >= Self.slowEvery } ?? true)
        let whole = wholeList(now)
        if listDue || whole {
            let at = Date()
            do {
                let items = try await twice { try await self.list(whole: whole) }
                // Signed out while it was read: nothing comes back.
                guard connected else { return }
                devices = items.map(Self.bare)
                if listDue { listedAt = now }
                for dev in items {
                    guard let id = dev["deviceId"] as? String else { continue }
                    let health = dev["healthState"] as? [String: Any]
                    if let health {
                        healthKept["st:" + id] = health
                        healthAt["st:" + id] = now
                    }
                    if let status = Self.carried(dev) { carried[id] = Reading(at: at, health: health, status: status, failure: nil) }
                }
                // The answer left the statuses out: each device is asked on its own from here (the whole list is tried
                // again in six hours).
                if whole, carried.isEmpty, items.contains(where: { !Self.isPhone($0) }) { oneByOneUntil = now.addingTimeInterval(6 * 3600) }
                // Rooms need r:locations:*; without it devices just have no room. They change rarely: asked once a
                // day, and when someone asks for everything.
                if full || (roomsAt.map { now.timeIntervalSince($0) >= 86_400 } ?? true) {
                    roomsAt = now
                    if let locations = (try? await call("GET", "/locations"))?["items"] as? [[String: Any]] {
                        var rooms: [String: String] = [:]
                        for loc in locations {
                            guard let lid = loc["locationId"] as? String else { continue }
                            for room in (try? await call("GET", "/locations/\(lid)/rooms"))?["items"] as? [[String: Any]] ?? [] {
                                if let rid = room["roomId"] as? String, let n = room["name"] as? String { rooms[rid] = n }
                            }
                        }
                        roomNames = rooms
                    }
                }
            } catch {
                // Told to wait, or access stopped: it's said (`rest`), and what's shown stays exactly as it was.
                guard resting() == nil else { return }
                let failure = error.localizedDescription
                if self.error != failure { self.error = failure }
                roundsFailed += 1
                // Nothing read yet since the app opened: the appliances kept from last time don't show as they
                // were then (a washer still "Running", a door still "Locked"), but as not responding until SmartThings
                // answers (their pages say why). Otherwise they stay as they last read, and it's tried again soon.
                if devices.isEmpty {
                    let kept = AccessoryStore.shared.fromSmartThings
                    let dimmed = kept.map { $0.reachable ? Self.offline($0) : $0 }
                    if dimmed != kept { AccessoryStore.shared.fromSmartThings = dimmed }
                }
                return
            }
        }
        // A phone SmartThings follows for presence isn't one of the house's devices: not read, not listed.
        let known = devices.filter { !Self.isPhone($0) }
        if listDue { for phone in devices where Self.isPhone(phone) { record(phone, nil, left: "a phone SmartThings follows") } }

        // Health that didn't come with the list and has to be known before the reads: of a lock listed twice (to
        // choose the one to show), and of anything whose status the list carried without its health.
        let groups = doubles(known)
        let grouped = Set(groups.joined())
        for dev in known {
            guard let id = dev["deviceId"] as? String, carried[id]?.health == nil, grouped.contains(id) || carried[id] != nil else { continue }
            let age = healthAt["st:" + id].map { now.timeIntervalSince($0) }
            if let age, !(age >= Self.slowEvery && (full || inUse)) { continue }
            healthAt["st:" + id] = now
            if let health = await healthAnswer(id) {
                healthKept["st:" + id] = health
                if carried[id] != nil { carried[id]?.health = health }
            }
        }
        guard connected else { return }
        // The same lock listed twice shows once.
        var hidden = Set<String>()
        for group in groups {
            let keep = shown(of: group)
            hidden.formUnion(group.filter { $0 != keep })
        }
        twins = hidden

        // The devices the list didn't carry, each asked on its own: the ones due (`plan`), four at a time.
        let was = Dictionary(AccessoryStore.shared.fromSmartThings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let home = AccessoryStore.shared.fromHome
        let homeThermostat = home.contains { $0.kind == .thermostat && $0.reachable }
        let homeSensors = home.contains { $0.kind == .sensor && $0.reachable }
        var asks: [(id: String, health: Bool)] = []
        for dev in known {
            guard let id = dev["deviceId"] as? String, !hidden.contains(id), carried[id] == nil else { continue }
            let p = plan(for: dev, key: "st:" + id, full: full, inUse: inUse, was: was["st:" + id], homeThermostat: homeThermostat,
                         homeSensors: homeSensors, now: now)
            if p.status { asks.append((id, p.health)) }
        }
        let answers = await readings(asks)
        // Signed out while they were read: nothing comes back.
        guard connected else { return }

        var out: [HomeDevice] = []
        var read = 0, failures = 0
        var lastFailure: String?
        // What's shown now, looked up after the reads: anything a command changed while they were out is in it.
        let before = Dictionary(AccessoryStore.shared.fromSmartThings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let waiting = resting() != nil
        for dev in known {
            guard let id = dev["deviceId"] as? String else { continue }
            let key = "st:" + id
            if hidden.contains(id) {
                if listDue { record(dev, nil, health: healthKept[key], left: "the same lock listed twice (the other one is shown)") }
                continue
            }
            let caps = allCaps(dev)
            if capabilities[key] != caps { capabilities[key] = caps }
            let old = before[key]
            guard let r = carried[id] ?? answers[id] else {
                // Not asked this time: it stays as it last read.
                if let old { out.append(old) }
                continue
            }
            read += 1
            if let health = r.health {
                healthKept[key] = health
                healthAt[key] = now
            } else if r.askedHealth {
                healthAt[key] = now
            }
            let health = healthKept[key]
            if listDue { record(dev, r, health: health) }
            guard let status = r.status else {
                // Couldn't read it this time: keep what it last said (never a false "done" or "Idle"), unless
                // SmartThings says it has gone offline, or it hasn't said anything since the app opened (what's kept
                // is from last time). Told to wait: it stays as it was, whatever that is.
                failures += 1
                lastFailure = r.failure
                if let old {
                    let gone = raw[key].map { Self.reaches(health, $0) == false } ?? true
                    out.append(gone && !waiting ? Self.offline(old) : old)
                }
                continue
            }
            statusAt[key] = now
            // A command's re-read owns it right now, or has read it since this round did (a round that read it a
            // moment before the command landed would put the old state back): its word stands, in the tile and in
            // what its page reads, and nothing is made of the older one.
            if let old, (holdUntil[key].map { $0 > Date() } ?? false) || (changedAt[key] ?? .distantPast) > r.at {
                out.append(old)
                continue
            }
            // Kept only when it says something new: open pages read it, and most rounds change nothing.
            let same = raw[key].map { NSDictionary(dictionary: $0).isEqual(to: status) } ?? false
            if !same { raw[key] = status }
            if let d = make(dev, status, health: health) {
                settle(d, status)
                notifyIfFinished(d, status)
                out.append(d)
            }
        }
        // Told to wait partway through: that's what is said.
        if !waiting {
            let problem = failures > 0 && failures == read ? lastFailure : nil
            if error != problem { error = problem }
            roundsFailed = problem == nil ? 0 : roundsFailed + 1
        }
        // Only a real change reaches Home (most rounds change nothing).
        if AccessoryStore.shared.fromSmartThings != out { AccessoryStore.shared.fromSmartThings = out }
    }

    /// One appliance's status, and its health when that was asked for too.
    private struct Reading: @unchecked Sendable {
        /// When the reads began (a command's re-read after this keeps its newer word).
        var at: Date
        /// SmartThings' whole answer about its health (its state, and since when); nil when it wasn't asked this
        /// time (what it last said stands) or didn't answer.
        var health: [String: Any]?
        var askedHealth = false
        var status: [String: Any]?
        /// Why the status couldn't be read.
        var failure: String?
    }

    /// Reads one appliance's status, and with [health] its health at the same time.
    private func reading(_ id: String, health wanted: Bool) async -> Reading {
        let at = Date()
        async let asked = healthIf(wanted, id)
        do {
            let status = try await twice { try await self.call("GET", "/devices/\(id)/status") }
            return Reading(at: at, health: await asked, askedHealth: wanted, status: status, failure: nil)
        } catch {
            var health = await asked
            var askedHealth = wanted
            // Its status can't be read: whether SmartThings can reach it at all is asked now.
            if !wanted, resting() == nil {
                health = await healthAnswer(id)
                askedHealth = true
            }
            return Reading(at: at, health: health, askedHealth: askedHealth, status: nil, failure: error.localizedDescription)
        }
    }

    private func healthIf(_ wanted: Bool, _ id: String) async -> [String: Any]? {
        wanted ? await healthAnswer(id) : nil
    }

    /// The status (and health, where asked) of each of [asks], four appliances at a time (one after another, a house
    /// full of them took several seconds a round), by device id.
    private func readings(_ asks: [(id: String, health: Bool)]) async -> [String: Reading] {
        await withTaskGroup(of: (String, Reading).self, returning: [String: Reading].self) { group in
            var out: [String: Reading] = [:]
            var waiting = asks[...]
            for _ in 0..<4 {
                guard let ask = waiting.popFirst() else { break }
                group.addTask {
                    let got = await self.reading(ask.id, health: ask.health)
                    return (ask.id, got)
                }
            }
            while let (id, r) = await group.next() {
                out[id] = r
                if let next = waiting.popFirst() {
                    group.addTask {
                        let got = await self.reading(next.id, health: next.health)
                        return (next.id, got)
                    }
                }
            }
            return out
        }
    }

    /// SmartThings' answer about a device's health: its state and when that last changed.
    private func healthAnswer(_ id: String) async -> [String: Any]? {
        try? await call("GET", "/devices/\(id)/health")
    }

    /// What SmartThings says of a device's health, as it stands (nil when it doesn't say).
    private static func online(_ health: [String: Any]?) -> Bool? {
        switch (health?["state"] as? String)?.uppercased() {
        case "ONLINE": return true
        case "OFFLINE": return false
        default: return nil
        }
    }

    /// Whether SmartThings can reach a device, by its health and its status together (nil when its health doesn't
    /// say). Its "offline" isn't believed when the device has reported something since the time SmartThings says it
    /// dropped off: the family's Yale lock is "offline since Tuesday" there and was still reporting on Friday.
    private static func reaches(_ health: [String: Any]?, _ status: [String: Any]) -> Bool? {
        guard let online = online(health) else { return nil }
        if online { return true }
        if let since = (health?["lastUpdatedDate"] as? String).flatMap(date), let last = newestDate(status), last > since { return true }
        return false
    }

    /// A phone or watch SmartThings follows to know who's home ("iPhone"): not one of the house's devices.
    private static func isPhone(_ dev: [String: Any]) -> Bool {
        let type = (dev["type"] as? String ?? "").uppercased()
        if type == "MOBILE" || type == "WATCH" { return true }
        let comps = dev["components"] as? [[String: Any]] ?? []
        let caps = Set(comps.flatMap { ($0["capabilities"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } })
        return caps.contains("presenceSensor") && caps.isSubset(of: ["presenceSensor", "occupancySensor", "healthCheck", "refresh"])
    }

    /// A device as SmartThings itself describes it, for the device log (`DeviceLog`): what kind of thing it says it
    /// is, every capability of every part, whether SmartThings can reach it and since when, when it last reported
    /// anything, and what Woodruff shows for it. [left]: why it isn't listed at all.
    private func record(_ dev: [String: Any], _ r: Reading?, health: [String: Any]? = nil, left: String? = nil) {
        guard let id = dev["deviceId"] as? String else { return }
        let name = (dev["label"] as? String) ?? (dev["name"] as? String) ?? "?"
        var says: [String] = []
        for k in ["type", "deviceTypeName", "name", "manufacturerName"] {
            if let v = dev[k] as? String, !v.isEmpty { says.append("\(k)=\(v)") }
        }
        let ocf = dev["ocf"] as? [String: Any]
        if let t = ocf?["ocfDeviceType"] as? String { says.append("ocf=\(t)") }
        if let m = ocf?["modelNumber"] as? String { says.append("model=\(m.prefix(40))") }
        let parts = (dev["components"] as? [[String: Any]] ?? []).map { comp -> String in
            let caps = (comp["capabilities"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
            return "\(comp["id"] as? String ?? "?")[\(caps.joined(separator: ","))]"
        }.joined(separator: " ")
        let head = "\(name) | \(says.joined(separator: " ")) | \(parts)"
        let state = health?["state"] as? String ?? "not answered"
        let since = health?["lastUpdatedDate"] as? String ?? "?"
        if let left {
            DeviceLog.note("SmartThings", id, steady: head + (health == nil ? "" : " | health \(state)") + " | not listed: \(left)",
                           now: health == nil ? "" : "health since \(since)")
            return
        }
        guard let r else { return }
        var shown = "status not read (\(r.failure ?? "?"))"
        var words = ""
        if let st = r.status, let d = make(dev, st, health: health) {
            shown = "shows as \(d.kind.rawValue)" + (d.reachable ? "" : ", not reachable")
            // Shown as there though SmartThings says it's offline: why.
            if d.reachable, Self.online(health) == false {
                shown += Self.reaches(health, st) == true ? " (it has reported since SmartThings said it went offline)" : " (switched off)"
            }
            words = " | says \"\(d.status)\""
        }
        let last = r.status.flatMap { Self.newestDate($0) }.map { ISO8601DateFormatter.plain.string(from: $0) } ?? "?"
        DeviceLog.note("SmartThings", id, steady: "\(head) | health \(state) | \(shown)", now: "health since \(since) | last value \(last)\(words)")
    }

    /// The latest time any value in a status was reported.
    private static func newestDate(_ status: [String: Any]) -> Date? {
        // Most of a status's values carry the same few times: each is read as a date once.
        var stamps = Set<String>()
        func walk(_ v: Any) {
            if let d = v as? [String: Any] {
                if let t = d["timestamp"] as? String { stamps.insert(t) }
                for x in d.values { walk(x) }
            } else if let a = v as? [Any] {
                for x in a { walk(x) }
            }
        }
        walk(status)
        return stamps.compactMap(date).max()
    }

    /// An appliance that has dropped off: a cycle it was in the middle of may be over or not, so nothing it last said
    /// about one still holds. One it had already stopped stays stopped (a cycle that ended as the machine switched
    /// itself off is still told).
    private static func offline(_ d: HomeDevice) -> HomeDevice {
        var d = d
        d.reachable = false
        d.machineState = d.machineState == "stop" ? "stop" : nil
        d.endsAt = nil
        d.alert = false
        d.status = "Offline"
        return d
    }

    /// What a command should lead to, so its re-read can wait for the appliance to catch up.
    enum Expect {
        case nothing
        case power(Bool)
        case machine(String)
        case attribute(cap: String, attr: String, component: String, value: String)
    }

    /// Each device whose page has been asking for it: since when (in one sitting), and when it last asked.
    @ObservationIgnored private var sitting: [String: (since: Date, last: Date)] = [:]

    /// Reads one device again (its page or the thermostat controls are open). Takes the app's id ("st:…"). A page
    /// may ask as often as it likes: the device is read at most every 30 seconds, and every five minutes once the page
    /// has been open for ten (one left open would otherwise ask round the clock). [asked]: someone pulled to refresh.
    func refresh(device key: String, asked: Bool = false) async {
        let id = key.hasPrefix("st:") ? String(key.dropFirst(3)) : key
        let key = "st:" + id
        // A command on its way owns the tile (its own re-reads follow it): a look now could read the appliance a
        // moment before it took the change and put the old value back for a few seconds.
        if let until = holdUntil[key], until > .now { return }
        let now = Self.now()
        let since = sitting[key].flatMap { now.timeIntervalSince($0.last) < 60 ? $0.since : nil } ?? now
        sitting[key] = (since, now)
        let gap = asked ? 5 : now.timeIntervalSince(since) > 600 ? 300 : Self.pageEvery
        if let at = lastAsked(key), now.timeIntervalSince(at) < gap { return }
        guard resting(now) == nil else { return }
        await reread(id)
    }

    /// Reads one appliance again (after a command), so its tile updates in a second. With an expectation it
    /// only takes the answer once the appliance agrees (or on the last try); says whether it agreed.
    @discardableResult
    func reread(_ id: String, expect: Expect = .nothing, last: Bool = true) async -> Bool {
        await look(id, expect: expect, last: last) == .agreed
    }

    /// What a look at one appliance found: it says what was expected, it says something else, or it couldn't be read.
    private enum Look { case agreed, differs, unread }

    private func look(_ id: String, expect: Expect = .nothing, last: Bool = true) async -> Look {
        let key = "st:" + id
        guard let dev = devices.first(where: { ($0["deviceId"] as? String) == id }), !Self.isPhone(dev), !twins.contains(id) else { return .unread }
        // Its health stands from the last time it was asked; when that's an hour ago (or never), it's asked alongside
        // its status (the tile waited for one, then the other).
        let now = Self.now()
        triedAt[key] = now
        let wantsHealth = healthAt[key].map { now.timeIntervalSince($0) >= Self.slowEvery } ?? true
        async let asked = healthIf(wantsHealth, id)
        let status = try? await call("GET", "/devices/\(id)/status")
        if wantsHealth {
            healthAt[key] = now
            if let health = await asked { healthKept[key] = health }
        }
        guard let status else { return .unread }
        statusAt[key] = now
        guard let d = make(dev, status, health: healthKept[key]) else { return .unread }
        let agrees = matches(expect, d, status)
        guard agrees || last else { return .differs }
        // Only a real change reaches the pages that read it.
        let same = raw[key].map { NSDictionary(dictionary: $0).isEqual(to: status) } ?? false
        if !same { raw[key] = status }
        changedAt[key] = Date()
        settle(d, status)
        notifyIfFinished(d, status)
        var list = AccessoryStore.shared.fromSmartThings
        if let i = list.firstIndex(where: { $0.id == key }) { list[i] = d } else { list.append(d) }
        if AccessoryStore.shared.fromSmartThings != list { AccessoryStore.shared.fromSmartThings = list }
        return agrees ? .agreed : .differs
    }

    /// A change SmartThings took that the appliance hadn't shown when its looks ran out (`perform`): once it does
    /// show it, the note saying it hadn't goes.
    @ObservationIgnored private var unmet: [String: Expect] = [:]

    private func settle(_ d: HomeDevice, _ status: [String: Any]) {
        guard let expect = unmet[d.id], matches(expect, d, status) else { return }
        unmet[d.id] = nil
        commandError[d.id] = nil
    }

    private func matches(_ expect: Expect, _ d: HomeDevice, _ status: [String: Any]) -> Bool {
        if !d.reachable { return true }
        switch expect {
        case .nothing: return true
        case .power(let on): return d.isOn == on
        case .machine(let m): return d.machineState == m
        case .attribute(let cap, let attr, let component, let v):
            return value(status, cap, attr, in: component).map { "\($0)" } == v
        }
    }

    private func allCaps(_ dev: [String: Any]) -> Set<String> {
        var out = Set<String>()
        for comp in dev["components"] as? [[String: Any]] ?? [] {
            let cid = comp["id"] as? String ?? "main"
            for c in comp["capabilities"] as? [[String: Any]] ?? [] {
                if let id = c["id"] as? String { out.insert(cid == "main" ? id : "\(cid)/\(id)") }
            }
        }
        return out
    }

    /// A value from an appliance's last status.
    func read(_ deviceID: String, _ cap: String, _ attr: String, in component: String = "main") -> Any? {
        guard let st = raw[deviceID] else { return nil }
        return value(st, cap, attr, in: component)
    }

    /// The unit that came with a value ("F", "C", "W").
    func unit(_ deviceID: String, _ cap: String, _ attr: String, in component: String = "main") -> String? {
        ((((raw[deviceID]?["components"] as? [String: Any])?[component] as? [String: Any])?[cap] as? [String: Any])?[attr] as? [String: Any])?["unit"] as? String
    }

    func has(_ deviceID: String, _ cap: String, in component: String = "main") -> Bool {
        capabilities[deviceID]?.contains(component == "main" ? cap : "\(component)/\(cap)") == true
    }

    /// The values a setting can take: plain words, or Samsung's objects. A washer's or dryer's cycles are listed by
    /// bare code ("1C") while the cycle it's on reads "Table_02_Course_1C": they're given as "Course_1C".
    func options(_ deviceID: String, _ cap: String, _ supported: String, in component: String = "main") -> [String] {
        guard let v = read(deviceID, cap, supported, in: component) else { return [] }
        if let list = v as? [String] { return list }
        guard let objects = v as? [[String: Any]] else { return [] }
        return objects.compactMap { o -> String? in
            if let code = o["cycle"] as? String { return code.contains("Course_") ? code : "Course_" + code }
            return (o["course"] ?? o["mode"] ?? o["value"]) as? String
        }
    }

    /// Whether [option] is the one the appliance is on ("Course_1C" is, when it reads "Table_02_Course_1C").
    nonisolated static func isCurrent(_ option: String, _ current: String?) -> Bool {
        guard let current else { return false }
        return option == current || (option.hasPrefix("Course_") && current.hasSuffix("_" + option))
    }

    /// What the appliance reads once it has taken [option]: a cycle reads with its table in front
    /// ("Course_1C" → "Table_02_Course_1C"), anything else as it is.
    func reads(_ option: String, _ deviceID: String, _ cap: String, _ attr: String, in component: String = "main") -> String {
        guard option.hasPrefix("Course_") else { return option }
        if let table = (read(deviceID, cap, "referenceTable", in: component) as? [String: Any])?["id"] as? String, !table.isEmpty {
            return table + "_" + option
        }
        if let current = read(deviceID, cap, attr, in: component) as? String, let r = current.range(of: "_Course_") {
            return String(current[..<r.lowerBound]) + "_" + option
        }
        return option
    }

    /// The limits the appliance itself gives for one of its temperatures ("coolingSetpointRange": 34 to 44, in steps
    /// of 1, °F), when its status has them.
    func limits(_ deviceID: String, _ cap: String, _ attr: String, in component: String = "main") -> (range: ClosedRange<Double>, step: Double?, unit: String?)? {
        guard let v = read(deviceID, cap, attr + "Range", in: component) as? [String: Any],
              let low = (v["minimum"] as? NSNumber)?.doubleValue, let high = (v["maximum"] as? NSNumber)?.doubleValue, low < high else { return nil }
        let step = (v["step"] as? NSNumber)?.doubleValue
        return (low...high, step.flatMap { $0 > 0 ? $0 : nil }, unit(deviceID, cap, attr + "Range", in: component))
    }

    /// The temperature a tap on − or + leads to: a step from [value], kept within [range] (an idle oven reads 0, and
    /// + goes to the lowest it can be set to rather than to 5).
    nonisolated static func stepped(_ value: Double, by step: Double, in range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, value + step))
    }

    /// Writes a value into the appliance's last status straight away (a tapped setting shows at once).
    private func patch(_ deviceID: String, _ component: String, _ cap: String, _ attr: String, _ newValue: Any) {
        guard var st = raw[deviceID] else { return }
        var comps = st["components"] as? [String: Any] ?? [:]
        var comp = comps[component] as? [String: Any] ?? [:]
        var capability = comp[cap] as? [String: Any] ?? [:]
        var attribute = capability[attr] as? [String: Any] ?? [:]
        attribute["value"] = newValue
        capability[attr] = attribute
        comp[cap] = capability
        comps[component] = comp
        st["components"] = comps
        raw[deviceID] = st
    }

    /// Changes the tile straight away, before the appliance answers.
    private func updateLocal(_ key: String, _ change: (inout HomeDevice) -> Void) {
        var list = AccessoryStore.shared.fromSmartThings
        guard let i = list.firstIndex(where: { $0.id == key }) else { return }
        change(&list[i])
        changedAt[key] = Date()
        if AccessoryStore.shared.fromSmartThings != list { AccessoryStore.shared.fromSmartThings = list }
    }

    private func caps(_ dev: [String: Any]) -> Set<String> {
        let comps = dev["components"] as? [[String: Any]] ?? []
        let main = comps.first { ($0["id"] as? String) == "main" } ?? comps.first ?? [:]
        return Set((main["capabilities"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String })
    }

    private func value(_ status: [String: Any], _ cap: String, _ attr: String, in component: String = "main") -> Any? {
        (((status["components"] as? [String: Any])?[component] as? [String: Any])?[cap] as? [String: Any])
            .flatMap { ($0[attr] as? [String: Any])?["value"] }
            .flatMap { $0 is NSNull ? nil : $0 }
    }

    private func celsius(_ status: [String: Any], _ component: String, _ cap: String = "temperatureMeasurement", _ attr: String = "temperature") -> Double? {
        guard let t = (((status["components"] as? [String: Any])?[component] as? [String: Any])?[cap] as? [String: Any])?[attr] as? [String: Any],
              let v = (t["value"] as? NSNumber)?.doubleValue else { return nil }
        return (t["unit"] as? String) == "F" ? (v - 32) * 5 / 9 : v
    }

    /// Time left from a `remainingTime` attribute ({"value": 42, "unit": "min"}).
    private func remaining(_ status: [String: Any], _ cap: String) -> TimeInterval? {
        guard let t = (((status["components"] as? [String: Any])?["main"] as? [String: Any])?[cap] as? [String: Any])?["remainingTime"] as? [String: Any],
              let v = (t["value"] as? NSNumber)?.doubleValue, v > 0 else { return nil }
        let unit = (t["unit"] as? String)?.lowercased() ?? "min"
        if unit.hasPrefix("s") { return v }
        if unit.hasPrefix("h") { return v * 3600 }
        return v * 60
    }

    /// A Samsung machine, in both of the ways SmartThings describes one: the original capability
    /// (machineState run / pause / stop, completionTime) and Samsung's own newer one
    /// (operatingState running / paused / ready, remainingTime).
    struct Machine {
        var legacy: String
        var modern: String
        var kind: HomeDevice.Kind
        var word: String
        var job: String
    }

    static let machines: [Machine] = [
        Machine(legacy: "washerOperatingState", modern: "samsungce.washerOperatingState", kind: .washer, word: "Washing", job: "washerJobState"),
        Machine(legacy: "dryerOperatingState", modern: "samsungce.dryerOperatingState", kind: .dryer, word: "Drying", job: "dryerJobState"),
        Machine(legacy: "dishwasherOperatingState", modern: "samsungce.dishwasherOperation", kind: .dishwasher, word: "Washing", job: "dishwasherJobState"),
        Machine(legacy: "ovenOperatingState", modern: "samsungce.ovenOperatingState", kind: .oven, word: "Cooking", job: "ovenJobState"),
    ]

    /// run / running → "run", pause / paused → "pause", stop / ready / anything else → "stop".
    nonisolated static func normalize(_ s: String) -> String {
        switch s.lowercased() {
        case "run", "running": return "run"
        case "pause", "paused": return "pause"
        default: return "stop"
        }
    }

    private static func date(_ iso: String) -> Date? {
        ISO8601DateFormatter.withFraction.date(from: iso) ?? ISO8601DateFormatter.plain.date(from: iso)
    }

    /// "weightSensing" → "Sensing Load", "rinse" → "Rinsing", "someNewState" → "Some New State".
    nonisolated private static func jobWords(_ job: String) -> String {
        let words = [
            "wash": "Washing", "rinse": "Rinsing", "spin": "Spinning", "drying": "Drying", "cooling": "Cooling",
            "weightSensing": "Sensing Load", "delayWash": "Delay Start", "preWash": "Pre-Wash", "airWash": "Air Wash",
            "wrinklePrevent": "Wrinkle Prevent", "preheat": "Preheating", "cooking": "Cooking", "refreshing": "Refreshing",
            "sanitizing": "Sanitizing", "freezeProtection": "Freeze Protection",
        ]
        if let w = words[job] { return w }
        var out = ""
        for ch in job.replacingOccurrences(of: "_", with: " ") {
            if ch.isUppercase, let last = out.last, last.isLowercase { out.append(" ") }
            out.append(ch)
        }
        return out.prefix(1).uppercased() + out.dropFirst()
    }

    private static func timeLeft(_ end: Date) -> String {
        let mins = max(1, Int(ceil(end.timeIntervalSince(now()) / 60)))
        return mins >= 60 ? "\(mins / 60) h \(mins % 60) min left" : "\(mins) min left"
    }

    /// The device as Woodruff shows it, from its status and what SmartThings last said of its health.
    private func make(_ dev: [String: Any], _ st: [String: Any], health: [String: Any]?) -> HomeDevice? {
        guard let id = dev["deviceId"] as? String else { return nil }
        let c = caps(dev)
        let name = (dev["label"] as? String) ?? (dev["name"] as? String) ?? "Samsung"
        let ocfType = (dev["ocf"] as? [String: Any])?["ocfDeviceType"] as? String ?? ""
        var d = HomeDevice(id: "st:" + id, name: name, source: "smartthings", kind: .appliance, zone: (dev["roomId"] as? String).flatMap { roomNames[$0] }, status: "")
        let online = Self.reaches(health, st)
        d.reachable = online ?? ((value(st, "healthCheck", "DeviceWatch-DeviceStatus") as? String).map { $0 != "offline" } ?? true)
        // Without the capability there's nothing to switch on at the appliance: let it try (SmartThings will say if not).
        if let rc = value(st, "remoteControlStatus", "remoteControlEnabled") {
            d.remoteControl = "\(rc)" == "true" || (rc as? Bool) == true
        } else {
            d.remoteControl = !c.contains("remoteControlStatus")
        }
        if let sw = value(st, "switch", "switch") as? String { d.isOn = sw == "on" }

        if let m = Self.machines.first(where: { c.contains($0.legacy) || c.contains($0.modern) }) {
            d.kind = m.kind
            let reported = (value(st, m.legacy, "machineState") ?? value(st, m.modern, "operatingState") ?? value(st, m.modern, "machineState")) as? String
            let state = reported.map { Self.normalize($0) }
            d.machineState = state
            let job = (value(st, m.legacy, m.job) ?? value(st, m.modern, m.job)) as? String
            if let iso = (value(st, m.legacy, "completionTime") ?? value(st, m.modern, "completionTime")) as? String { d.endsAt = Self.date(iso) }
            if state == "run", (d.endsAt.map { $0 <= Self.now() } ?? true), let left = remaining(st, m.modern) ?? remaining(st, m.legacy) {
                d.endsAt = Self.now().addingTimeInterval(left)
            }
            let finished = job.map { ["finish", "finished"].contains($0) } ?? false
            // A washer, dryer or dishwasher that is simply switched off: SmartThings calls that "offline" too, as it
            // does one that's unplugged. Switched off and not in a cycle when it last reported, and that within the
            // last few days, it's off, not a fault (nothing can be started on it from here until it's switched on).
            // Offline for longer, or a fridge or an oven (which don't switch off), it's gone.
            if online == false, [.washer, .dryer, .dishwasher].contains(m.kind), d.isOn == false, state != "run", state != "pause",
               let last = Self.newestDate(st), Self.now().timeIntervalSince(last) < Self.longGone {
                d.reachable = true
                d.remoteControl = false
            }
            // An oven's door (the machines that say).
            let doorOpen = (value(st, "samsungce.doorState", "doorState") as? String) == "open"
            switch state {
            case "run":
                var s = m.word
                if let job, !["none", "finish", "finished"].contains(job) { s = Self.jobWords(job) }
                if doorOpen { s += " · Door Open" }
                // How hot the oven is now (the temperature it's set to is in its settings); 0 is an oven that doesn't say.
                if m.kind == .oven, let t = celsius(st, "main"), ((value(st, "temperatureMeasurement", "temperature") as? NSNumber)?.doubleValue ?? 0) > 0 {
                    s += " · " + temperatureText(t)
                }
                if let end = d.endsAt, end > Self.now() { s += " · " + Self.timeLeft(end) }
                d.status = s
            case "pause": d.status = "Paused" + (doorOpen ? " · Door Open" : "")
            default: d.status = (finished ? "Finished" : (d.isOn == false ? "Off" : "Idle")) + (doorOpen ? " · Door Open" : "")
            }
        } else if c.contains("refrigeration") || c.contains("custom.fridgeMode") || ocfType.contains("refrigerator") {
            d.kind = .fridge
            var bits: [String] = []
            if let f = celsius(st, "cooler") ?? celsius(st, "main") { bits.append("Fridge \(temperatureText(f))") }
            if let z = celsius(st, "freezer") { bits.append("Freezer \(temperatureText(z))") }
            // A door open on any part of it (Samsung's report theirs part by part: the fridge, the freezer, the
            // drawer), leaving out the parts this model doesn't have.
            let absent = Set(value(st, "custom.disabledComponents", "disabledComponents") as? [String] ?? [])
            let parts = (st["components"] as? [String: Any] ?? [:]).keys.filter { !absent.contains($0) }
            if parts.contains(where: { (value(st, "contactSensor", "contact", in: $0) as? String) == "open" }) { bits.insert("Door Open", at: 0); d.alert = true }
            d.status = bits.isEmpty ? "On" : bits.joined(separator: " · ")
        } else if c.contains("robotCleanerMovement") {
            d.kind = .vacuum
            let move = value(st, "robotCleanerMovement", "robotCleanerMovement") as? String
            d.mode = move
            let battery = (value(st, "battery", "battery") as? NSNumber)?.intValue
            let words = ["cleaning": "Cleaning", "homing": "Going Home", "charging": "Charging", "idle": "Docked", "pause": "Paused", "alarm": "Needs Help", "after": "Done", "powerOff": "Off"]
            d.status = (move.flatMap { words[$0] } ?? "Ready") + (battery.map { " · \($0)%" } ?? "")
            d.alert = move == "alarm"
        } else if c.contains("airConditionerMode") {
            // Before thermostats: a Samsung air conditioner also has a cooling setpoint, but it isn't the ecobee.
            d.kind = .aircon
            let mode = value(st, "airConditionerMode", "airConditionerMode") as? String
            d.mode = mode
            var bits: [String] = [d.isOn == true ? (mode.map { Self.jobWords($0) } ?? "On") : "Off"]
            if let t = celsius(st, "main") { d.temperature = t; bits.append(temperatureText(t)) }
            d.status = bits.joined(separator: " · ")
        } else if c.contains("thermostatMode") || c.contains("thermostatHeatingSetpoint") || c.contains("thermostatCoolingSetpoint")
                    || c.contains("thermostat") || ocfType.contains("thermostat") {
            // A thermostat (an ecobee added to SmartThings).
            d.kind = .thermostat
            // Each value from its own capability, else from the older all-in-one "thermostat" capability.
            d.temperature = celsius(st, "main") ?? celsius(st, "main", "thermostat", "temperature")
            d.heatTo = celsius(st, "main", "thermostatHeatingSetpoint", "heatingSetpoint") ?? celsius(st, "main", "thermostat", "heatingSetpoint")
            d.coolTo = celsius(st, "main", "thermostatCoolingSetpoint", "coolingSetpoint") ?? celsius(st, "main", "thermostat", "coolingSetpoint")
            let reported = (value(st, "thermostatMode", "thermostatMode") ?? value(st, "thermostat", "thermostatMode")) as? String
            // "emergency heat", "auxheatonly" → heat (what the controls offer).
            func plain(_ m: String) -> String {
                let l = m.lowercased()
                return l.contains("heat") ? "heat" : l.hasPrefix("auto") ? "auto" : l
            }
            let mode = reported.map(plain)
            d.thermostatMode = mode
            // The modes it offers, in the same words (an ecobee lists "auxheatonly" and no "heat": without this its
            // controls had no Heat), each once, and the one it's in among them.
            let supported = (value(st, "thermostatMode", "supportedThermostatModes") ?? value(st, "thermostat", "supportedThermostatModes")) as? [String] ?? []
            var offered: [String] = []
            for m in supported.map(plain) + (supported.isEmpty ? [] : [mode].compactMap { $0 }) where !offered.contains(m) { offered.append(m) }
            d.modes = offered
            d.target = mode == "cool" ? d.coolTo : d.heatTo
            let operating = (value(st, "thermostatOperatingState", "thermostatOperatingState") ?? value(st, "thermostat", "thermostatOperatingState")) as? String
            d.action = operating?.lowercased()
            d.humidity = (value(st, "relativeHumidityMeasurement", "humidity") as? NSNumber)?.intValue
            d.status = thermostatStatus(d)
        } else if c.contains("lock") {
            // A door lock (a Yale or Schlage added to SmartThings), in Apple Home's words for one.
            d.kind = .lock
            switch (value(st, "lock", "lock") as? String)?.lowercased() {
            case "locked": d.locked = true; d.status = "Locked"
            case "unlocked", "unlocked with timeout": d.locked = false; d.status = "Unlocked"
            case "not fully locked": d.status = "Jammed"; d.alert = true
            default: d.status = "Unknown"
            }
            if (value(st, "contactSensor", "contact") as? String) == "open" { d.status += " · Door Open" }
        } else if c.contains("airPurifierFanMode") {
            d.kind = .fan
            d.status = d.isOn == true ? ((value(st, "airPurifierFanMode", "airPurifierFanMode") as? String).map { Self.jobWords($0) } ?? "On") : "Off"
        } else if c.contains("switch") {
            d.kind = c.contains("powerMeter") || ocfType.contains("smartplug") ? .outlet : .toggle
            var s = d.isOn == true ? "On" : "Off"
            if d.isOn == true, let w = (value(st, "powerMeter", "power") as? NSNumber)?.doubleValue, w >= 1 { s += " · \(Int(w.rounded())) W" }
            d.status = s
        } else if ["contactSensor", "waterSensor", "motionSensor", "occupancySensor", "temperatureMeasurement", "relativeHumidityMeasurement", "smokeDetector"].contains(where: { c.contains($0) }) {
            d.kind = .sensor
            var bits: [String] = []
            if (value(st, "waterSensor", "water") as? String) == "wet" { bits.append("Leak"); d.alert = true }
            if (value(st, "smokeDetector", "smoke") as? String) == "detected" { bits.append("Smoke"); d.alert = true }
            if let contact = value(st, "contactSensor", "contact") as? String { bits.append(contact == "open" ? "Open" : "Closed") }
            // Said either way, as Apple Home does, so a motion sensor shows as one whether or not it sees anyone.
            if c.contains("motionSensor") { bits.append((value(st, "motionSensor", "motion") as? String) == "active" ? "Motion" : "No Motion") }
            if c.contains("occupancySensor") { bits.append((value(st, "occupancySensor", "occupancy") as? String) == "occupied" ? "Occupied" : "Empty") }
            if let t = celsius(st, "main") { d.temperature = t; bits.append(temperatureText(t)) }
            if let h = (value(st, "relativeHumidityMeasurement", "humidity") as? NSNumber)?.intValue { bits.append("\(h)%") }
            d.status = bits.isEmpty ? "Connected" : bits.joined(separator: " · ")
        } else {
            d.status = "Connected"
        }
        // Offline: what it last said (a cycle "running") no longer holds.
        return d.reachable ? d : Self.offline(d)
    }

    /// When each machine was last seen running, and when that cycle was due to end.
    @ObservationIgnored private var lastRun: [String: (seen: Date, due: Date?)] = [:]

    /// When a value of the appliance's main part last changed, by SmartThings' own stamp on it.
    private func stamped(_ status: [String: Any], _ cap: String, _ attr: String) -> Date? {
        let attribute = (((status["components"] as? [String: Any])?["main"] as? [String: Any])?[cap] as? [String: Any])?[attr] as? [String: Any]
        return (attribute?["timestamp"] as? String).flatMap(Self.date)
    }

    /// "The washer is done" when a cycle ends: on the Mac that sends the family's alerts, and wherever the app is
    /// open. Only for a cycle that ran its course, and only when it has just ended:
    /// - one that ended as the machine switched itself off is told (its status says stopped, though SmartThings
    ///   calls a machine that's switched off "offline");
    /// - one stopped at the machine or in Samsung's app with time still to go isn't "done";
    /// - one that ended while nothing was looking (the app shut, the Mac asleep) isn't told hours later, when the
    ///   machine is next switched on.
    private func notifyIfFinished(_ d: HomeDevice, _ status: [String: Any]) {
        guard let m = Self.machines.first(where: { $0.kind == d.kind }) else { return }
        guard let state = d.machineState else {
            // Not known this time (out of reach in the middle of a cycle): nothing has finished.
            #if os(iOS) || os(tvOS)
            ApplianceActivitySync.shared.update(d)
            #endif
            return
        }
        let now = Self.now()
        let was = lastMachine[d.id]
        lastMachine[d.id] = state
        if state == "stop" {
            cycle[d.id] = nil
        } else {
            if cycle[d.id]?.state != state { cycle[d.id] = (state, now) }
            if state == "run" { lastRun[d.id] = (now, d.endsAt) }
        }
        // Whether the cycle that has just stopped ran its course (nil: none was seen, so it isn't known), and whether
        // it stopped just now.
        var finished: Bool?
        var justNow = false
        if state == "stop", was == "run" || was == "pause" {
            let run = lastRun[d.id]
            lastRun[d.id] = nil
            let job = (value(status, m.legacy, m.job) ?? value(status, m.modern, m.job)) as? String ?? ""
            // When it stopped: SmartThings' stamp on its state, unless that's from before it was last seen running.
            let stamp = stamped(status, m.legacy, "machineState") ?? stamped(status, m.modern, "operatingState") ?? stamped(status, m.modern, "machineState")
            let stopped = stamp.flatMap { at in (run.map { at > $0.seen } ?? false) ? at : nil } ?? now
            // It says it has finished, or it stopped when it was due to (not minutes early: that's someone stopping it).
            let onTime = run?.due.map { stopped >= $0.addingTimeInterval(-180) && stopped <= $0.addingTimeInterval(600) } ?? false
            finished = ["finish", "finished"].contains(job) || onTime
            justNow = run.map { now.timeIntervalSince($0.seen) <= 600 || ($0.due.map { abs(now.timeIntervalSince($0)) <= 600 } ?? false) } ?? false
        }
        // (The Lock Screen's activity is the iPhone's; the Apple TV has a stand-in that does nothing.)
        #if os(iOS)
        ApplianceActivitySync.shared.update(d, finished: finished)
        #elseif os(tvOS)
        ApplianceActivitySync.shared.update(d)
        #endif
        guard was == "run", state == "stop" else { return }
        // Stopped from here: not "done".
        if let s = userStopped[d.id], s.timeIntervalSinceNow > -600 { userStopped[d.id] = nil; return }
        guard finished == true, justNow else { return }
        #if !os(tvOS)
        let c = UNMutableNotificationContent()
        c.title = "\(d.name) is done"
        c.body = d.kind == .dryer ? "The dryer has finished." : d.kind == .washer ? "The wash has finished. Time to move it to the dryer." : "It has finished."
        c.sound = .default
        Notifier.deliver(c, id: "st-\(d.id)-done")
        #endif
    }

    // MARK: Commands

    /// Why the last command to each appliance failed, for its page (cleared by the next one).
    private(set) var commandError: [String: String] = [:]
    /// Appliances with a command on its way.
    private(set) var pending: Set<String> = []
    /// Commands sent to each appliance, counted: an older command's re-reads and clean-up leave a newer one alone
    /// (its hold on the tile, its spinner, and the value it just showed).
    @ObservationIgnored private var commandSeq: [String: Int] = [:]

    /// Sends one command, then reads the appliance again. With `sets`/`to`, the new value shows at once and
    /// the re-read waits for the appliance to agree.
    func command(_ d: HomeDevice, _ cap: String, _ command: String, _ args: [Any] = [], component: String = "main", sets attr: String? = nil, to newValue: Any? = nil) {
        var c: [String: Any] = ["component": component, "capability": cap, "command": command]
        if !args.isEmpty { c["arguments"] = args }
        var expect = Expect.nothing
        let before = raw[d.id]
        if let attr, let newValue, d.reachable {
            patch(d.id, component, cap, attr, newValue)
            expect = .attribute(cap: cap, attr: attr, component: component, value: "\(newValue)")
        }
        perform(d, c, expect: expect, rawBefore: before)
    }

    /// Sets a thermostat's heat or cool temperature, in the units the thermostat uses (whole degrees in °F).
    private func setpoint(_ d: HomeDevice, heating: Bool, _ celsiusValue: Double) {
        let own = heating ? "thermostatHeatingSetpoint" : "thermostatCoolingSetpoint"
        // A thermostat with only the older all-in-one capability takes the same command through that.
        let cap = !has(d.id, own) && has(d.id, "thermostat") ? "thermostat" : own
        let attr = heating ? "heatingSetpoint" : "coolingSetpoint"
        let fahrenheit = unit(d.id, cap, attr) != "C"   // the family uses °F; only a thermostat that says °C gets °C
        let v: Any = fahrenheit ? Int((celsiusValue * 9 / 5 + 32).rounded()) : (celsiusValue * 2).rounded() / 2
        // Shown at once (the re-read after the command then confirms what the thermostat took).
        if d.reachable {
            updateLocal(d.id) { x in
                if heating { x.heatTo = celsiusValue } else { x.coolTo = celsiusValue }
                if x.thermostatMode != "auto" { x.target = celsiusValue }
                x.status = thermostatStatus(x)
            }
        }
        command(d, cap, heating ? "setHeatingSetpoint" : "setCoolingSetpoint", [v], sets: attr, to: v)
    }

    /// Switches the appliance (or one part of it) on or off.
    func power(_ d: HomeDevice, _ on: Bool, component: String = "main") {
        guard component == "main" else {
            command(d, "switch", on ? "on" : "off", component: component, sets: "switch", to: on ? "on" : "off")
            return
        }
        let before = raw[d.id]
        if d.reachable {
            patch(d.id, "main", "switch", "switch", on ? "on" : "off")
            updateLocal(d.id) { x in
                x.isOn = on
                if !on { x.status = "Off" } else if x.status == "Off" { x.status = x.machineState == nil ? "On" : "Idle" }
            }
        }
        perform(d, ["component": "main", "capability": "switch", "command": on ? "on" : "off"], expect: .power(on), rawBefore: before)
    }

    /// Starts ("run"), pauses ("pause") or stops ("stop") a washer, dryer, dishwasher or oven, with whichever
    /// capability it has.
    func machine(_ d: HomeDevice, _ action: String) {
        guard let m = Self.machines.first(where: { $0.kind == d.kind }) else { return }
        let hasLegacy = has(d.id, m.legacy)
        var c: [String: Any] = ["component": "main"]
        if d.kind == .oven {
            // Ovens take start / stop (no pause), on either capability.
            c["capability"] = hasLegacy ? m.legacy : m.modern
            c["command"] = action == "stop" ? "stop" : "start"
        } else if hasLegacy {
            c["capability"] = m.legacy
            c["command"] = "setMachineState"
            c["arguments"] = [action]
        } else {
            c["capability"] = m.modern
            switch action {
            case "pause": c["command"] = "pause"
            case "stop": c["command"] = "cancel"
            default: c["command"] = d.kind == .dishwasher && d.machineState == "pause" ? "resume" : "start"
            }
        }
        let canAct = d.reachable && d.remoteControl
        if canAct {
            updateLocal(d.id) { x in
                x.status = action == "run" ? "Starting…" : action == "pause" ? "Pausing…" : "Stopping…"
            }
        }
        perform(d, c, expect: .machine(action), stops: action == "stop")
    }

    func send(_ d: HomeDevice, _ cmd: DeviceCommand) {
        switch cmd {
        case .power(let on): power(d, on)
        case .machine(let m): machine(d, m)
        case .thermostatMode(let m):
            let cap = !has(d.id, "thermostatMode") && has(d.id, "thermostat") ? "thermostat" : "thermostatMode"
            if d.reachable {
                updateLocal(d.id) { x in
                    x.thermostatMode = m
                    x.target = m == "cool" ? x.coolTo : x.heatTo
                    x.status = thermostatStatus(x)
                }
            }
            command(d, cap, "setThermostatMode", [m], sets: "thermostatMode", to: m)
        case .heatTo(let t): setpoint(d, heating: true, t)
        case .coolTo(let t): setpoint(d, heating: false, t)
        case .target(let t): setpoint(d, heating: d.thermostatMode != "cool", t)
        case .lock(let lock) where has(d.id, "lock"):
            // It shows as locked or unlocked only once the lock says so (a bolt takes a few seconds, and may jam).
            if d.reachable { updateLocal(d.id) { $0.status = lock ? "Locking…" : "Unlocking…" } }
            command(d, "lock", lock ? "lock" : "unlock", sets: "lock", to: lock ? "locked" : "unlocked")
        case .lock, .position, .door, .speed, .swing:
            // Nothing from SmartThings offers these here; say so rather than doing nothing.
            commandError[d.id] = "\(d.name) can’t be changed that way from Woodruff yet. Use the SmartThings app."
        }
    }

    /// [d]: the appliance as it was before the change (what shows again if the change fails and it can't be read).
    /// [rawBefore]: its last status before the change was written into it (`patch`).
    private func perform(_ d: HomeDevice, _ c: [String: Any], expect: Expect, stops: Bool = false, rawBefore: [String: Any]? = nil) {
        let key = d.id
        let id = String(key.dropFirst(3))
        guard d.reachable else {
            commandError[key] = "\(d.name) is offline. Check it has power and is on Wi‑Fi, then try again."
            return
        }
        commandError[key] = nil
        unmet[key] = nil
        pending.insert(key)
        holdUntil[key] = Date().addingTimeInterval(20)
        let seq = (commandSeq[key] ?? 0) + 1
        commandSeq[key] = seq
        Task {
            do {
                let r = try await self.call("POST", "/devices/\(id)/commands", ["commands": [c]])
                if let failed = (r["results"] as? [[String: Any]])?.first(where: { ($0["status"] as? String) == "FAILED" }) {
                    throw APIError(code: 422, message: (failed["error"] as? [String: Any]).flatMap { Self.errorWords(["error": $0]) } ?? "The appliance refused it.")
                }
                if stops { self.userStopped[key] = Date() }
                // Samsung takes a few seconds to show a change (a cloud thermostat like the ecobee longer): look
                // again until it does, and only then, or at the last look, take what it says. A newer command to
                // the same appliance takes over the looking.
                let delays: [Double] = [1.5, 2.5, 4, 6]
                var found = Look.unread
                for (n, delay) in delays.enumerated() {
                    try? await Task.sleep(for: .seconds(delay))
                    guard self.commandSeq[key] == seq else { break }
                    found = await self.look(id, expect: expect, last: n == delays.count - 1)
                    if found == .agreed { break }
                }
                // SmartThings took it, yet at the last look the appliance still says what it said before: that's said
                // (the tile went back to how it was without a word). It goes once the appliance does show the change.
                if found == .differs, self.commandSeq[key] == seq {
                    self.commandError[key] = "SmartThings took that, but \(d.name) hasn’t changed. Try again, or use its own controls."
                    self.unmet[key] = expect
                }
            } catch {
                if self.commandSeq[key] == seq {
                    self.commandError[key] = self.describe(error, d, c)
                    self.holdUntil[key] = nil
                    // Put back what it really says; if it can't be read either (SmartThings busy, the network down),
                    // how it was before the change, rather than the change that failed (it stayed, as if it had
                    // happened, for as long as the reads failed).
                    if !(await self.reread(id)), self.commandSeq[key] == seq {
                        if let rawBefore { self.raw[key] = rawBefore }
                        self.updateLocal(key) { x in
                            let name = x.name
                            x = d
                            x.name = name
                        }
                    }
                }
            }
            guard self.commandSeq[key] == seq else { return }
            self.holdUntil[key] = nil
            self.pending.remove(key)
        }
    }

    /// A command's failure, in words that say what to do.
    private func describe(_ error: Error, _ d: HomeDevice, _ c: [String: Any]) -> String {
        guard let api = error as? APIError else { return error.localizedDescription }
        let cap = c["capability"] as? String ?? ""
        let machineKinds: [HomeDevice.Kind] = [.washer, .dryer, .dishwasher, .oven]
        let kindName: String
        switch d.kind {
        case .washer: kindName = "washer"
        case .dryer: kindName = "dryer"
        case .dishwasher: kindName = "dishwasher"
        case .oven: kindName = "oven"
        default: kindName = "appliance"
        }
        let lowered = api.message.lowercased()
        let remoteRefused = lowered.contains("remote") || (machineKinds.contains(d.kind) && cap != "switch" && !d.remoteControl)
        if [400, 409, 422].contains(api.code) && remoteRefused {
            return "\(d.name) didn't accept that because Remote Control is off. Press Remote Control (Smart Control) on the \(kindName), then try again."
        }
        switch api.code {
        case 400, 409, 422:
            return "\(d.name) didn't accept that: \(api.message)"
        case 403:
            return "SmartThings won't let this sign-in control \(d.name). Sign in again and allow control of devices (x:devices:*)."
        case 404:
            return "SmartThings can't find \(d.name) any more. Pull to refresh."
        case 429:
            return "SmartThings is busy. Try again in a minute."
        default:
            return "Couldn't change \(d.name): \(api.message)"
        }
    }
}

extension ISO8601DateFormatter {
    /// Plain (no fraction of a second), made once.
    static let plain = ISO8601DateFormatter()
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// The Samsung part of Settings → Smart Home → Devices.
struct SmartThingsSection: View {
    private let st = SmartThings.shared
    @State private var clientID = SmartThings.shared.clientID
    // Kept from the last sign-in (and synced), so signing in again is one tap.
    @State private var secret = Keychain.get("st.secret") ?? ""
    @State private var showSetup = false

    var body: some View {
        Section {
            if st.connected && st.usesAccount {
                LabeledContent("Devices", value: "\(AccessoryStore.shared.fromSmartThings.count)")
                Button("Refresh") { Task { await st.refresh(full: true) } }
                Button("Disconnect", role: .destructive) { st.signOut() }
            } else {
                if st.connected {
                    // On a 24-hour token: the Samsung sign-in below replaces it for good.
                    LabeledContent("Signed In With", value: "24-hour token")
                }
                TextField("Client ID", text: $clientID).autocorrectionDisabled().font(.body.monospaced())
                SecureField("Client Secret", text: $secret)
                Button {
                    Task { await st.signIn(clientID: clientID, secret: secret) }
                } label: {
                    HStack { Text("Sign In with Samsung"); if st.busy { Spacer(); ProgressView() } }
                }
                .disabled(st.busy || clientID.isEmpty || secret.isEmpty)
                DisclosureGroup("How to Get These", isExpanded: $showSetup) {
                    Text("""
                    Once, on your Mac in Terminal:
                    1. brew install smartthingscommunity/smartthings/smartthings
                    2. smartthings apps:create
                    3. Choose “OAuth-In App”, any name, and the scopes r:devices:*, x:devices:* and r:locations:*.
                    4. For the redirect URI enter:
                    \(OAuthRelay.redirect)
                    5. Paste the Client ID and Client Secret it shows here, then Sign In with Samsung.
                    """)
                    .font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            if let e = st.error { Text(e).foregroundStyle(Palette.attention) }
        } header: { Text("Samsung SmartThings") } footer: {
            Text("Washer, dryer, fridge, oven and dishwasher: cycle status and time left, a notification when a cycle finishes, and start, pause or stop when Remote Control is on.")
        }
    }
}
