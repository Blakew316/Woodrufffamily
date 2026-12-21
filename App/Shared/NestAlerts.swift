import SwiftUI
import UserNotifications
import Network
import WoodruffKit
#if canImport(WidgetKit)
import WidgetKit
#endif
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// "Person seen · Front door doorbell", "Someone's at the front door": the cameras' events as notifications
/// on this iPhone or Mac, like the Google Home app. They come the way the TVs get them: Google posts every
/// camera event to the family's Pub/Sub topic; this device listens on its own subscription to it (made
/// beside the TVs', so it takes nothing from them) and turns each event into a notification.
@MainActor
final class NestAlerts {
    static let shared = NestAlerts()
    static let pubsub = "https://pubsub.googleapis.com/v1/"
    /// The longest an alert waits for its picture: it goes with the best there is by then, and a better one that comes
    /// later is put in its place quietly.
    private static let pictureWait: Double = 2
    /// iPhone: how long its own alert for an event waits for the Mac's push of it (which has the Mac's picture).
    private static let pushWait: Double = 8

    var person: Bool { get { flag("nest.alert.person", true) } set { UserDefaults.standard.set(newValue, forKey: "nest.alert.person") } }
    var motion: Bool { get { flag("nest.alert.motion", false) } set { UserDefaults.standard.set(newValue, forKey: "nest.alert.motion") } }
    var doorbell: Bool { get { flag("nest.alert.doorbell", true) } set { UserDefaults.standard.set(newValue, forKey: "nest.alert.doorbell") } }
    private(set) var status = "Off" {
        // Each change in the log, so a Mac that stopped listening says why (Console: com.woodruff.family, alerts).
        didSet { if status != oldValue { PushRelay.log.notice("camera listener: \(self.status, privacy: .public)") } }
    }
    /// For the log's line every ten minutes: listens and messages since the last one.
    private var listens = 0, messages = 0, lastBeat = Date()

    private var loop: Task<Void, Never>?
    /// The network coming back (and the Mac waking) is a listen at once (`listenNow`), and a camera stream waiting to try
    /// again tries then too (`CameraStreams.networkBack`).
    private var network: NWPathMonitor?
    /// Whether the network was there at its last report (nil before the first).
    private var networkUp: Bool?
    #if os(macOS)
    private var wakeWatch: NSObjectProtocol?
    #endif
    private var own: String?
    /// The family's subscription [own] was made from. One changed since (on the Nest Cameras page, or on another device
    /// through the settings that travel) has this device's own made again from it: it kept the old one for good, and
    /// heard nothing once that one's topic was gone.
    private var ownFor: String?
    /// How many messages the last listen brought (the next is made at once after one that brought any).
    private var lastPullBrought = 0
    /// When a listen last worked (the Mac's watchdog checks this).
    private(set) var lastHeard: Date?
    /// When Google last answered anything asked here about the alerts. A listen that times out counts as one that worked
    /// (a long listen without news ends that way), and so does one down a connection that died: only this tells the two
    /// apart (the Mac's watchdog checks it too).
    private(set) var lastAnswer: Date?
    /// Whether Google has answered in the last [seconds].
    func answered(within seconds: TimeInterval) -> Bool { lastAnswer.map { Date().timeIntervalSince($0) < seconds } ?? false }
    private var seen: [String: Date] = [:]
    /// When each doorbell's ring last said happened (by camera id; Google's time of the press, not when its message came),
    /// with that alert's key, and how far apart two presses are to be two alerts. (By when the messages came, two presses
    /// half a minute apart that came in one listen were taken for one pressed twice.)
    #if os(macOS)
    /// Alerts that reached no iPhone (`unsent`): the copy Google sends again goes out quietly here.
    private var resent: Set<String> = []
    #endif
    private var lastRing: [String: (at: Date, key: String)] = [:]
    /// Whether a press at [at] is the doorbell pressed again within a few seconds of the ring said at [last] (one
    /// alert). The rule, and the others `handle` goes by, are `AlertEventRules` (tested before a release ships).
    static func pressedAgain(_ at: Date, after last: Date?) -> Bool { AlertEventRules.pressedAgain(at, after: last) }
    /// When the last camera online or offline message applied for each camera happened (Google's time): an older one
    /// that comes after it (Google doesn't keep them in order) changes nothing.
    private var connectivityAt: [String: Date] = [:]
    /// Whether a camera's online or offline message from [at] is newer than the last one applied ([last]).
    static func newerConnectivity(_ at: Date, than last: Date?) -> Bool { AlertEventRules.newerConnectivity(at, than: last) }
    /// A visit's clip that came before any alert for it (its ClipPreview message ahead of the ring's or the person's),
    /// with when: the alert, when it comes, has it.
    private var clipFor: [String: (url: String, at: Date)] = [:]
    /// The alerts still on their way (their wait for the Mac's push, their picture), by number: iOS's background refresh
    /// waits for them before the app is suspended (`alertsOut`).
    private var inFlight: [Int: Task<Bool, Never>] = [:]
    private var flights = 0
    /// The alert that went out for each event session: the newer cameras send the event's clip a few seconds later,
    /// in a second message for the same session, and it's added to that alert then.
    private var posted: [String: Posted] = [:]
    private struct Posted {
        var title: String
        var body: String
        var camera: String
        var key: String
        var event: String?
        var hasClip: Bool
        var at: Date
    }
    #if os(macOS)
    /// Each event session's picture being got now (a clip that comes in a later message joins it), until nothing waits
    /// on it any more: its better picture, and its clip for the camera's page (`letGo`).
    private var racing: [String: EventPicture] = [:]
    /// The visits put on the camera's page without an alert (their kind of alert is off), with what they were: one each.
    private var historyOnly: [String: (title: String, at: Date)] = [:]
    #elseif os(iOS)
    /// A visit's clip that came in a later message (a doorbell's ring comes first and its clip a few seconds after):
    /// this iPhone's own alert for it, shown only when the Mac's push doesn't come, gets its picture from it.
    private var laterClips: [String: String] = [:]
    #endif
    private weak var fleet: Fleet?
    /// When the event being posted happened (Google's timestamp), for Settings' Last Camera Event.
    private var eventHappened: Date?
    /// The family listens on one of Google's own topics, which Google stopped sending camera events to on 30 November
    /// 2026 (said in Needs Attention).
    private(set) var onGooglesTopic = false

    private func flag(_ k: String, _ d: Bool) -> Bool { UserDefaults.standard.object(forKey: k) as? Bool ?? d }

    /// The listener's own connections to Google, not the app's shared ones: replaced whenever a listen may be going
    /// down one that died (a network change can leave one stalled: every listen then timed out, sixty-five seconds
    /// each, with "On" said and nothing heard, until the watchdog's look a quarter of an hour on).
    private var session = URLSession(configuration: .ephemeral)

    /// New connections for what's asked from now on; what's in flight on the old ones (an acknowledgement) finishes.
    private func freshConnections() {
        session.finishTasksAndInvalidate()
        session = URLSession(configuration: .ephemeral)
    }

    /// The Mac's watchdog: listening again from scratch (a new subscription look-up, a new loop).
    func restartListening() {
        loop?.cancel(); loop = nil
        own = nil
        freshConnections()
        if let fleet { start(fleet) }
    }

    func start(_ fleet: Fleet) {
        self.fleet = fleet
        #if os(macOS)
        AlertWatchdog.shared.start()
        #endif
        guard loop == nil, !Demo.isOn else { return }
        watchNetwork()
        loop = Task { [weak self] in
            var wait: Double = 1
            while !Task.isCancelled {
                guard let self else { return }
                let began = Date()
                let ok = await self.pullOnce(timeout: 55)
                // After an error, again within a few seconds: 2, 4, 8, then 15 at most, each a little shorter by chance so
                // the family's devices don't all ask at once. (It doubled to two minutes: a Mac could be that late with
                // an alert after the network dropped.)
                wait = ok ? 1 : min(15, max(2, wait * 2))
                // After a listen Google held open, or one that brought something: the next at once. (A second went by
                // after every listen with none open, and an event in that second waited it out. Only an empty answer
                // that came straight back still waits the second, so a Google that isn't holding isn't asked in a spin.)
                let held = Date().timeIntervalSince(began) > 2 || self.lastPullBrought > 0
                let pause = ok ? (held ? 0.05 : wait) : wait * Double.random(in: 0.7...1)
                try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            }
        }
    }

    /// The network came back, or the Mac woke: listened again at once (the subscription kept), not after the wait the
    /// last error left, nor down a connection that died meanwhile.
    func listenNow() {
        guard loop != nil, let fleet else { return }
        loop?.cancel(); loop = nil
        freshConnections()
        start(fleet)
    }

    private func watchNetwork() {
        guard network == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            Task { @MainActor in self?.networkChanged(up) }
        }
        m.start(queue: .main)
        network = m
        #if os(macOS)
        wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.listenNow()
                // The cameras waiting to try again, a few seconds on (once the network is likely back).
                CameraStreams.shared.networkBack(after: 4)
            }
        }
        #endif
    }

    private func networkChanged(_ up: Bool) {
        let was = networkUp
        networkUp = up
        guard up, was == false else { return }
        listenNow()
        // And a camera stream that dropped with it, waiting to try again (up to a minute), tries now.
        CameraStreams.shared.networkBack()
    }

    /// One listen (the background refresh on iPhone calls this too). True when it worked.
    @discardableResult
    func pullOnce(timeout: Double) async -> Bool {
        lastPullBrought = 0
        let nest = NestCameras.shared
        guard nest.connected else { status = "Connect the cameras first"; return false }
        guard nest.canAlert else { status = "Connect the cameras again to turn on alerts"; return false }
        do {
            let sub = try await subscription()
            let r = try await call("POST", "\(sub):pull", ["maxMessages": 10], timeout: timeout)
            lastPullBrought = (r["receivedMessages"] as? [Any])?.count ?? 0
            beat(received: lastPullBrought)
            var acks: [String] = []
            for m in r["receivedMessages"] as? [[String: Any]] ?? [] {
                var alerts: [Task<Bool, Never>] = []
                if let msg = m["message"] as? [String: Any], let b64 = msg["data"] as? String, let d = Data(base64Encoded: b64),
                   let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { alerts = handle(ev, messageID: msg["messageId"] as? String) }
                for alert in alerts { track(alert) }
                guard let a = m["ackId"] as? String else { continue }
                // A message with an alert to show is acknowledged once that alert has gone out: until then Google keeps
                // it, and sends it again if this device stops first (the app quit for an update, or ended by iOS).
                // Acknowledged as it came, an alert the app never got to show was lost.
                if alerts.isEmpty { acks.append(a) } else { acknowledge(a, on: sub, after: alerts) }
            }
            if !acks.isEmpty { _ = try? await call("POST", "\(sub):acknowledge", ["ackIds": acks]) }
            status = "On"
            lastHeard = Date()
            return true
        } catch let e as URLError where e.code == .timedOut || e.code == .networkConnectionLost {
            // A long listen that ended without news (or a phone's connection changing): normal, and listened again.
            beat(received: 0)
            #if os(macOS)
            // One down a connection that died ends the same way (a network change can leave one stalled, every listen
            // then timing out with "On" said and nothing heard). So while no listen brings an answer, Google is asked
            // for this device's subscription when nothing has answered for a minute and a half: a quick look, answered
            // at once when Google is there (`lastAnswer`, which the watchdog checks). No answer in six seconds: the
            // connection is taken for dead, and the next listen goes down a new one. (It was asked after four minutes,
            // waited thirty seconds for, and the dead connection was kept whatever came of it.)
            if !answered(within: 90), let own, (try? await call("GET", own, within: 6)) == nil, !Task.isCancelled {
                PushRelay.log.notice("camera listener: no answer from Google on this connection: listening down a new one")
                freshConnections()
            }
            if Task.isCancelled { return false }
            status = answered(within: 600) ? "On" : "No answer from Google"
            #else
            status = "On"
            #endif
            lastHeard = Date()
            return true
        } catch {
            // Called off to listen again at once (`listenNow`): nothing went wrong.
            if Task.isCancelled { return false }
            #if os(macOS)
            // (macOS giving this app no more connections is counted here too: the app then starts itself again.)
            NetworkExhaustion.failed(error)
            #endif
            status = error.localizedDescription
            // The subscription went away (unused a day): make it again next time.
            if error.localizedDescription.contains("NOT_FOUND") { own = nil }
            return false
        }
    }

    /// Acknowledges the message [ack] once each of [alerts] has gone out. Not when one of them reached no iPhone at all
    /// (this Mac's internet was down): Google then sends the message again once its time to be acknowledged is up, and
    /// that alert goes then.
    private func acknowledge(_ ack: String, on sub: String, after alerts: [Task<Bool, Never>]) {
        Task {
            var out = true
            for a in alerts {
                let went = await a.value
                if !went { out = false }
            }
            guard out else {
                PushRelay.log.notice("camera event's message not acknowledged: its alert reached no iPhone (Google sends it again)")
                return
            }
            _ = try? await call("POST", "\(sub):acknowledge", ["ackIds": [ack]])
        }
    }

    /// An alert started: kept among those on their way until it has gone out.
    private func track(_ alert: Task<Bool, Never>) {
        flights += 1
        let n = flights
        inFlight[n] = alert
        Task { [weak self] in
            _ = await alert.value
            self?.inFlight[n] = nil
        }
    }

    /// Waits until every alert started here has gone out, [seconds] at most: iOS's background refresh, before the app
    /// is suspended (it returned once the listen was done, and an alert still waiting for its picture never showed).
    func alertsOut(within seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !inFlight.isEmpty, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    /// Counts a listen; every ten minutes the log says how many there were and how many messages came.
    private func beat(received: Int) {
        listens += 1
        messages += received
        guard Date().timeIntervalSince(lastBeat) > 600 else { return }
        PushRelay.log.notice("camera listener: \(self.listens) listens, \(self.messages) messages in the last \(Int(Date().timeIntervalSince(self.lastBeat) / 60)) minutes")
        listens = 0; messages = 0; lastBeat = Date()
    }

    // MARK: The subscription

    /// This device's own subscription beside the family's (the TVs' one, set in Accounts → Nest Cameras).
    private func subscription() async throws -> String {
        var shared = Keychain.get("nest.subscription") ?? ""
        if let own {
            if shared.isEmpty || ownFor == nil || ownFor == shared { return own }
            PushRelay.log.notice("camera listener: the family's subscription changed: this device's own is made again from it")
            _ = try? await call("DELETE", own, within: 6)
            self.own = nil
        }
        if shared.isEmpty, let d = await familysOnTheTVs() {
            shared = d
            Keychain.set(d, for: "nest.subscription")
        }
        guard let m = shared.range(of: #"^projects/([^/]+)/subscriptions/([^/]+)$"#, options: .regularExpression), !m.isEmpty else {
            throw OAuthRelay.Failure.refused("Set up doorbell alerts on the TVs first (Settings → Accounts → Nest Cameras).")
        }
        let parts = shared.split(separator: "/")
        let project = String(parts[1]), id = String(parts[3])
        let device = DeviceID.value.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(12)
        #if os(macOS)
        let suffix = "-mac-\(device)"
        #else
        let suffix = "-iphone-\(device)"
        #endif
        let name = "projects/\(project)/subscriptions/\(id.prefix(255 - suffix.count))\(suffix)"
        let topic: String
        do {
            topic = (try await call("GET", shared))["topic"] as? String ?? ""
        } catch {
            // Google can't find the family's: the TVs may have another by now (changed on a TV, or on a device whose
            // settings never reached this one). Asked once: the same name again is the old error.
            guard error.localizedDescription.contains("NOT_FOUND"), !Task.isCancelled,
                  let d = await familysOnTheTVs(), d != shared else { throw error }
            PushRelay.log.notice("camera listener: the family's subscription is gone; the TVs have another, taken")
            Keychain.set(d, for: "nest.subscription")
            return try await subscription()
        }
        onGooglesTopic = topic.hasPrefix("projects/sdm-prod/topics/")
        guard !topic.isEmpty else { throw OAuthRelay.Failure.refused("The family’s doorbell subscription has no topic.") }
        let made: [String: Any] = [
            "topic": topic, "ackDeadlineSeconds": Self.ackDeadline, "messageRetentionDuration": Self.retention,
            "expirationPolicy": ["ttl": "86400s"], "labels": ["made-by": "woodruff-family-app"],
        ]
        do {
            _ = try await call("PUT", name, made)
        } catch let e as OAuthRelay.Failure where e.localizedDescription.contains("ALREADY_EXISTS") || e.localizedDescription.contains("409") {
            // Made before: still on the family's topic? One left on a topic since made again (Google then names it
            // "_deleted-topic_") hears nothing ever again, though every listen works: it's made again, on this one.
            let kept = try? await call("GET", name)
            if let was = kept?["topic"] as? String, was != topic {
                PushRelay.log.notice("camera listener: this device's subscription was on another topic, made again")
                _ = try? await call("DELETE", name)
                _ = try await call("PUT", name, made)
            } else if let kept {
                // Made keeping its messages ten minutes: a device off any longer (an update, a restart, the network)
                // lost the alerts that came meanwhile. Changed to an hour. And made with half a minute to acknowledge
                // each: an alert still being sent then (its push retried while the Mac's internet was out) had its
                // message sent again meanwhile, taken for one already alerted, and acknowledged. Changed to two minutes.
                var change: [String: Any] = [:]
                if let held = Self.seconds(kept["messageRetentionDuration"]), held < 3600 { change["messageRetentionDuration"] = Self.retention }
                if let ack = kept["ackDeadlineSeconds"] as? Int, ack < Self.ackDeadline { change["ackDeadlineSeconds"] = Self.ackDeadline }
                if !change.isEmpty {
                    let fields = change.keys.sorted().joined(separator: ",")
                    do {
                        _ = try await call("PATCH", name, ["subscription": change, "updateMask": fields])
                        PushRelay.log.notice("camera listener: this device's subscription changed: \(fields, privacy: .public)")
                    } catch {
                        PushRelay.log.notice("camera listener: this device's subscription not changed (\(fields, privacy: .public)): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
        own = name
        ownFor = shared
        return name
    }

    /// The family's subscription as the TVs have it now; nil when no TV answers or none is set there.
    private func familysOnTheTVs() async -> String? {
        guard let s = try? await fleet?.hubClient()?.settings(), let d = s.nest?.doorbell, !d.isEmpty else { return nil }
        return d
    }

    /// The family's subscription was saved on the Nest Cameras page: kept here too, and listened on from now (this
    /// device's own is made again from it at the next listen).
    func familySubscriptionSaved(_ name: String) {
        guard !name.isEmpty, Keychain.get("nest.subscription") != name else { return }
        Keychain.set(name, for: "nest.subscription")
        listenNow()
    }

    /// How long this device's subscription keeps a message it hasn't taken: an hour, so a device that was off a while
    /// (an update, a restart, the network) still gets what came meanwhile. (An alert more than a quarter of an hour old
    /// still isn't shown: `handle`.)
    private static let retention = "3600s"
    /// How long Google waits for a message to be acknowledged before it sends it again: longer than an alert can take to
    /// go out (its push is retried for up to about a minute and a half when the Mac's internet is out).
    private static let ackDeadline = 120

    /// A length of time as Google writes it ("600s"), in seconds.
    private static func seconds(_ value: Any?) -> Double? {
        guard let s = value as? String, s.hasSuffix("s") else { return nil }
        return Double(String(s.dropLast()))
    }

    /// [within]: the request's whole time-out, when it isn't [timeout] and ten seconds more.
    private func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: Double = 20, within: Double? = nil,
                      retried: Bool = false) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: Self.pubsub + path)!, timeoutInterval: within ?? timeout + 10)
        r.httpMethod = method
        r.setValue("Bearer \(try await NestCameras.shared.accessToken())", forHTTPHeaderField: "Authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (d, resp) = try await session.data(for: r)
        // Google answered (whatever it said: the way to it works).
        lastAnswer = Date()
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let said = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"), let at = Self.httpDate.date(from: said) {
            googleClock = (at, Date())
        }
        let json = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        guard (200..<300).contains(code) else {
            // The sign-in ran out early (Google ended it, or another device's renewal replaced it): renew it once and
            // ask again, rather than failing every listen until the kept one's time is up.
            if code == 401, !retried {
                Keychain.set(nil, for: "nest.access")
                return try await call(method, path, body, timeout: timeout, within: within, retried: true)
            }
            let e = json["error"] as? [String: Any]
            let status = e?["status"] as? String ?? "\(code)"
            if code == 409 { throw OAuthRelay.Failure.refused("ALREADY_EXISTS") }
            if code == 403 { throw OAuthRelay.Failure.refused("Google refused the alerts (\(status)). Connect the cameras again and allow everything.") }
            throw OAuthRelay.Failure.refused((e?["message"] as? String).map { "\($0) (\(status))" } ?? "Google answered \(code).")
        }
        return json
    }

    /// An alert that has gone stale while it was made (the Mac or iPhone slept partway through: one Mac showed alerts
    /// up to half an hour late, with a sound): more than two minutes after its event by Google's clock, it goes into
    /// the list quietly, no sound and no banner.
    private func quietIfStale(_ c: UNMutableNotificationContent, happened: Date?) {
        // (The Apple TV has no banners or sounds of the system's to quiet: its own pill shows alerts.)
        #if !os(tvOS)
        guard let happened, googleNow.timeIntervalSince(happened) > 120 else { return }
        c.sound = nil
        c.interruptionLevel = .passive
        // Nor a doorbell's Live Activity on the iPhones for a ring that long ago (its push starts one whenever "ring" is set).
        c.userInfo["ring"] = nil
        #endif
    }

    /// Google's clock as its last answer here gave it (the Date it was sent), with this device's clock at that moment.
    private var googleClock: (google: Date, here: Date)?

    /// Now by Google's clock, as near as its last answer tells (this device's own clock until one has come). An event's
    /// age is judged by it: by this device's clock, one set a quarter of an hour fast dropped every alert as old news.
    private var googleNow: Date {
        guard let c = googleClock else { return Date() }
        return c.google.addingTimeInterval(Date().timeIntervalSince(c.here))
    }

    /// An answer's Date ("Sat, 14 Nov 2026 18:05:09 GMT").
    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    // MARK: Events → notifications

    /// The alerts it started, each done once it has gone out (or was found already shown).
    private func handle(_ ev: [String: Any], messageID: String?) -> [Task<Bool, Never>] {
        guard let upd = ev["resourceUpdate"] as? [String: Any], let device = upd["name"] as? String else { return [] }
        // When it happened, by Google's clock: how late it reached this device is logged and shown in Settings.
        let happened = (ev["timestamp"] as? String).flatMap { ISO8601DateFormatter.withFraction.date(from: $0) ?? ISO8601DateFormatter.plain.date(from: $0) }
        // A trait change, not an event: a camera going offline or coming back shows on its tile. Only the newest of them
        // counts: a late "offline" that comes after the newer "online" (they aren't sent in order) left a camera that was
        // back shown as offline.
        if let status = ((upd["traits"] as? [String: Any])?["sdm.devices.traits.Connectivity"] as? [String: Any])?["status"] as? String {
            let at = happened ?? Date()
            if Self.newerConnectivity(at, than: connectivityAt[device]) {
                connectivityAt[device] = at
                NestCameras.shared.setOnline(device, status.uppercased() != "OFFLINE")
            } else {
                PushRelay.log.notice("camera \(status, privacy: .public) message older than the last one, not applied")
            }
        }
        guard let events = upd["events"] as? [String: Any] else { return [] }
        var alerts: [Task<Bool, Never>] = []
        // How long ago that was, by Google's clock too (`googleNow`), so a clock set wrong here neither drops every
        // alert nor lets old ones through.
        let age = happened.map { googleNow.timeIntervalSince($0) }
        if let age {
            let late = Int(age)
            PushRelay.log.notice("camera event reached this device \(late, privacy: .public) s after it happened")
            // Older than a quarter of an hour (the phone was asleep a long time): old news, not shown.
            if AlertEventRules.isOld(late: late) {
                PushRelay.log.notice("camera event dropped: \(late, privacy: .public) s old")
                return []
            }
        }
        eventHappened = happened
        #if os(iOS) || os(tvOS)
        // Caught up later (the iPhone was closed or asleep when the Mac's push should have come): shown, quietly.
        let catchingUp = AlertEventRules.caughtUpLater(age: age)
        #else
        let catchingUp = false
        #endif
        let camera = NestCameras.shared.cameras.first { $0.id == device }
        let name = camera?.name ?? "Camera"
        // The event's short clip, when the camera sends one (newer Nest cameras and doorbells).
        let clip = (events["sdm.devices.events.CameraClipPreview.ClipPreview"] as? [String: Any])?["previewUrl"] as? String
        let kinds = events.keys.map { $0.components(separatedBy: ".").last ?? $0 }.sorted().joined(separator: ", ")
        PushRelay.log.notice("camera event from \(name, privacy: .public): \(kinds, privacy: .public)\(clip != nil ? " (with clip)" : "", privacy: .public)")
        // The ring first, then a person, then motion: one visit is one alert, and the most telling one.
        for (type, value) in events.sorted(by: { AlertEventRules.rank($0.key) < AlertEventRules.rank($1.key) }) {
            // The same event, however often Google sends it, is one key (and one notification, by its id).
            let session = AlertEventRules.session(eventSession: (value as? [String: Any])?["eventSessionId"] as? String,
                                                  messageEvent: ev["eventId"] as? String, messageID: messageID) ?? UUID().uuidString
            // Its snapshot, for the cameras without clips (Google makes it only within 30 seconds of the event).
            let eventID = (value as? [String: Any])?["eventId"] as? String
            // A press of the doorbell is its own event: a second press in the same visit has its own id, and is its
            // own alert. (One visit was one key, so a second ring a minute after the first went unsaid everywhere.)
            // Google's later messages about the same press carry the same id, and stay one alert.
            let ring = AlertEventRules.isRing(type)
            let key = AlertEventRules.key(type: type, session: session, eventID: eventID)
            guard seen[key] == nil else { continue }
            seen[key] = Date()
            // Alerted for already, before this app started again: not a second alert. (Google sends a second
            // message for each visit about a minute after it, and an update restarts the app: the visit was alerted
            // again, with the live picture of an empty drive by then and a sound, in the first one's place.)
            if Self.alerted(Self.shortID(key)) {
                PushRelay.log.notice("camera event not alerted: \(type.components(separatedBy: ".").last ?? type, privacy: .public) was alerted for already")
                continue
            }
            var title: String?
            switch type {
            case "sdm.devices.events.DoorbellChime.Chime" where doorbell: title = "Someone’s at the door"
            case "sdm.devices.events.CameraPerson.Person" where person: title = "Person seen"
            case "sdm.devices.events.CameraMotion.Motion" where motion: title = "Motion seen"
            case "sdm.devices.events.CameraClipPreview.ClipPreview":
                // The clip of an alert already shown: not a second alert (one per event, its picture in it).
                if let url = (value as? [String: Any])?["previewUrl"] as? String, !url.isEmpty,
                   let p = posted[session], !p.hasClip {
                    posted[session]?.hasClip = true
                    #if os(macOS)
                    // Its picture is still being got: the clip's first frames can be it.
                    if let race = racing[session] {
                        race.offerClip(url)
                        PushRelay.log.notice("clip for \(p.body, privacy: .public) came while its picture was being got (used for it)")
                        break
                    }
                    #elseif os(iOS)
                    laterClips[session] = url
                    #endif
                    PushRelay.log.notice("clip for \(p.body, privacy: .public) came after its alert (no second alert)")
                } else if let url = (value as? [String: Any])?["previewUrl"] as? String, !url.isEmpty, posted[session] == nil {
                    // Before any alert for the visit (its ring or person comes in a later message): kept for that alert.
                    clipFor[session] = (url: url, at: Date())
                }
            default: break
            }
            if title == nil, ["Chime", "Person", "Motion"].contains(where: { type.hasSuffix(".\($0)") }) {
                PushRelay.log.notice("camera event not alerted: \(type.components(separatedBy: ".").last ?? type, privacy: .public) is off on this device")
                #if os(macOS)
                if let would = Self.alertTitle(type) {
                    keepWithoutAlert(type: type, title: would, camera: device, name: name, key: key, session: session, happened: happened)
                }
                #endif
            }
            // Another event of a visit already alerted for (a person after the ring, motion after a person): not a
            // second alert. A ring after a person or motion alert still goes (it means someone's at the door), and so
            // does a person after a motion alert (with Motion on, the visit's person was never said).
            // When this press happened (Google's time), for how far it is from the ring said before it.
            let pressed = happened ?? Date()
            if title != nil, let was = posted[session]?.title ?? Self.alertedVisit(session) {
                // A ring always tells (someone's at the door now), unless the doorbell was pressed again within a few
                // seconds of the ring just said (pressed twice at once: one alert).
                let pressedAgain = ring && Self.pressedAgain(pressed, after: lastRing[device]?.at)
                let tells = AlertEventRules.tells(type: type, was: was, pressedAgain: pressedAgain)
                if !tells {
                    PushRelay.log.notice("camera event not alerted: \(type.components(separatedBy: ".").last ?? type, privacy: .public) is part of a visit already alerted for")
                    continue
                }
            }
            if let title {
                if ring { lastRing[device] = (at: pressed, key: key) }
                // The visit's clip, from this message or one that came before it.
                let visitClip = clip ?? clipFor[session]?.url
                posted[session] = Posted(title: title, body: name, camera: device, key: key, event: eventID, hasClip: visitClip != nil, at: Date())
                // Google's copy of a message whose alert reached no iPhone the first time: quiet on this Mac (it was
                // counted, shown here and given to the TVs then); only its push goes again, quiet if it's late by now.
                #if os(macOS)
                let again = resent.remove(key) != nil
                #else
                let again = false
                #endif
                if let alert = post(title: title, body: name, camera: device, key: key, event: eventID, clip: visitClip, quiet: catchingUp || again,
                                    session: session, eventSession: (value as? [String: Any])?["eventSessionId"] as? String) {
                    alerts.append(alert)
                }
            }
        }
        seen = seen.filter { $0.value.timeIntervalSinceNow > -3600 }
        posted = posted.filter { $0.value.at.timeIntervalSinceNow > -3600 }
        clipFor = clipFor.filter { $0.value.at.timeIntervalSinceNow > -3600 }
        #if os(iOS)
        laterClips = laterClips.filter { posted[$0.key] != nil }
        #elseif os(macOS)
        historyOnly = historyOnly.filter { $0.value.at.timeIntervalSinceNow > -3600 }
        #endif
        return alerts
    }

    /// The title [type]'s alert has (a ring, a person, motion); nil for an event that's never an alert of its own.
    static func alertTitle(_ type: String) -> String? {
        switch type {
        case "sdm.devices.events.DoorbellChime.Chime": return "Someone’s at the door"
        case "sdm.devices.events.CameraPerson.Person": return "Person seen"
        case "sdm.devices.events.CameraMotion.Motion": return "Motion seen"
        default: return nil
        }
    }

    /// Nothing of the alert [key] reached any iPhone (this Mac's internet was down): it isn't counted as made, so the
    /// message Google sends again (it isn't acknowledged) is alerted for then, as a ring and not a second press.
    private func unsent(_ key: String, session: String?, camera: String) {
        #if os(macOS)
        resent.insert(key)
        #endif
        seen[key] = nil
        if let session, posted[session]?.key == key { posted[session] = nil }
        if lastRing[camera]?.key == key { lastRing[camera] = nil }
    }

    /// [quiet]: an update of an alert already shown (its clip came later), so no second sound.
    #if os(macOS)
    /// A vehicle the Mac saw itself on a camera's stream (Google sends no vehicle events): the same alert as Google's
    /// events, with that frame as its picture, close on the vehicle where the detector found it ([box], in shares of
    /// the frame from its top left). (Its close-up was framed on whatever stood out or changed in the picture, which
    /// could be a person walking past, or the house.)
    func postVehicle(camera: NestCameras.Camera, jpeg: Data, box: CGRect? = nil) {
        let now = Date()
        eventHappened = now
        // The frame the vehicle was found in is smaller than the camera sends (looking through full-size frames all
        // day would cost too much), and the alert's picture, its close-up and the event's photo on the camera's page
        // were all cut from it: half the detail of every other alert's. The stream's own full-size picture of the
        // same moment is the alert's picture instead, when this Mac keeps the last few seconds.
        var picture = jpeg
        let given = CameraEventMedia.pixelSize(jpeg)?.width ?? 0
        if let full = CameraStreams.shared.moments(camera.id, since: now.addingTimeInterval(-1.5)).max(by: { $0.at < $1.at }),
           full.width > given {
            picture = full.jpeg
        }
        post(title: "Vehicle seen", body: camera.name, camera: camera.id,
             key: "vehicle|\(camera.id)|\(Int(now.timeIntervalSince1970))", event: nil, clip: nil, picture: picture, subject: box)
    }
    #endif

    /// [picture]: the Mac's own frame of the moment (a vehicle it saw), used instead of fetching one; [subject]: where
    /// what it saw is in that frame (shares of it, from its top left).
    /// [session]: the event session (a clip that comes later for it joins the picture still being got); [eventSession]:
    /// Google's own session id, when it gave one (the Google TVs and the LG are told it with the alert's picture).
    /// Returns the alert's work, done once it has gone out (its message is acknowledged then).
    @discardableResult
    private func post(title: String, body: String, camera: String, key: String, event: String?, clip: String?, quiet: Bool = false,
                      picture: Data? = nil, subject: CGRect? = nil, session: String? = nil, eventSession: String? = nil) -> Task<Bool, Never>? {
        let short = Self.shortID(key)
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = quiet ? nil : .default
        c.threadIdentifier = "nest-\(camera)"
        #if !os(tvOS)
        // Its Live button (the category `Notifier` registers; the Apple TV shows its own card and has no such alert).
        c.categoryIdentifier = Notifier.cameraCategory
        #endif
        // What the iPhones need to fetch the moment (the Mac's push carries these to them).
        c.userInfo = ["camera": camera, "key": short, "event": event ?? "", "clip": clip ?? ""]
        // The doorbell itself rang: the iPhones show it as a Live Activity too (started by the Mac's push).
        if title.localizedCaseInsensitiveContains("at the door") { c.userInfo["ring"] = "1" }
        // When it happened: for each iPhone's line in the family's log (how long after it the alert was shown there), the
        // ring's Live Activity, and the replay when the alert is opened.
        if let happened = eventHappened { c.userInfo["h"] = String(format: "%.1f", happened.timeIntervalSince1970) }
        let id = "nest-" + short
        if !quiet { CameraStreams.shared.noteAlert(camera) }
        #if os(macOS)
        if !quiet { WeeklyNote.countAlert(camera: body) }
        #endif
        #if os(iOS)
        // The TVs & Cameras widget: the camera's red tag at once, its picture of the moment when it comes.
        let doorbell = NestCameras.shared.cameras.first { $0.id == camera }?.doorbell ?? false
        let tag = title.localizedCaseInsensitiveContains("person") ? "Person"
            : title.localizedCaseInsensitiveContains("motion") ? "Motion" : title.localizedCaseInsensitiveContains("ring") || title.localizedCaseInsensitiveContains("door") ? "Ring" : "Event"
        if PhoneWidgetShare.saveCamera(id: camera, name: body, doorbell: doorbell, event: tag, eventAt: eventHappened) {
            PhoneWidgetShare.reloadWidgets(showing: camera)
        }
        // Where the extension (and this) can ask the Mac Studio for its picture of the event.
        CameraEventMedia.keepShare(token: CameraShareKey.token(), hosts: UserDefaults.standard.string(forKey: CameraShareKey.hostsKey))
        // Google's picture of the event, asked for at once: it makes a snapshot only within 30 seconds of the event.
        // Kept for the replay, and for this device's own alert below.
        let google = Task { await CameraEventMedia.fetch(camera: camera, eventID: event, clipURL: clip, key: short, until: Date().addingTimeInterval(25)) }
        let happened = eventHappened
        // One alert per event, with its picture. The Mac's push normally brings it (picture included), so the iPhone
        // shows its own only when that hasn't come: after a short wait for it (the Mac's alert goes within a few
        // seconds of the event, and this waited fifteen), or at once when catching up.
        // (With time asked of iOS to finish it: Woodruff closed meanwhile, the alert still goes.)
        let hold = AlertHold()
        return Task {
            defer { hold.end() }
            // (Not on an iPhone Apple has given no push address: no push can come for it, and every alert waited
            // the eight seconds for one. A push that comes after all takes this alert's place quietly.)
            if !quiet, PushRelay.shared.registered { try? await Task.sleep(nanoseconds: UInt64(Self.pushWait * 1_000_000_000)) }
            let shown = await Self.alreadyShown(id: id, key: short)
            // The visit's clip, when it came in a later message meanwhile (a ring's comes a few seconds after it, and
            // without it a doorbell that makes no snapshots had no picture): fetched now, and replayed when it's opened.
            let later = (clip ?? "").isEmpty ? session.flatMap { self.laterClips[$0] } : nil
            if let later { c.userInfo["clip"] = later }
            // Google's clip or snapshot, or the Mac Studio's picture of the event, whichever comes first: for this
            // iPhone's own alert, two seconds at most (one that comes after is put in quietly, below). Not for an alert
            // the Mac's push has shown already: its notification step has its picture, and the widgets have it too
            // (it was fetched again, for up to ten seconds, only for them); what that step kept is used, if it's here.
            let fetching: Task<(file: URL, fromMac: Bool, takenAt: Date?)?, Never>?
            if shown {
                // The Mac is sending (its push for this one came).
                if CameraEventMedia.pushArrived(short) { PushMissing.came() }
                fetching = nil
            } else {
                fetching = Task {
                    await CameraEventMedia.firstPicture(camera: camera, eventID: event, clipURL: later ?? clip, key: short,
                                                        deadline: Date().addingTimeInterval(8), google: later == nil ? google : nil)
                }
            }
            // (A picture that step kept is taken for the Mac's, which it asks for first: dated as the Mac's push says.)
            let got: (file: URL, fromMac: Bool, takenAt: Date?)?
            if let fetching { got = await Self.value(of: fetching, within: Self.pictureWait) }
            else { got = CameraEventMedia.cached(short).map { (file: $0, fromMac: $0.pathExtension == "jpg", takenAt: nil as Date?) } }
            var file = got?.file
            var how = got == nil ? "none" : got!.fromMac ? "the Mac’s picture" : file?.pathExtension == "mp4" ? "Google’s clip" : "Google’s snapshot"
            // Neither: the camera's latest picture, kept from its stream here or shown on the widgets, but only a recent
            // one. An older one isn't the camera now: alerts at a quarter to ten at night went with the drive in
            // daylight, kept from the afternoon, and the widgets were given it as the camera's picture of that moment.
            var keptAt: Date?
            // The Mac's picture can be the camera's kept one too (nothing of the moment came there): dated then as well.
            if let got { keptAt = await Self.macPictureTaken(got, id: id, key: short) }
            if file == nil, !shown, let kept = Self.recentPicture(camera) {
                file = CameraEventMedia.jpegFile(kept.jpeg, name: "kept-\(short)")
                if file != nil { how = "the camera’s latest picture"; keptAt = kept.at }
            }
            // The widget's still, and (for an alert shown here) where who or what was seen is, from one decode.
            var look: (still: Data?, focus: CGRect?) = (nil, nil)
            if let file {
                if shown { look.still = await CameraEventMedia.still(file) }
                else { look = await CameraEventMedia.stillAndFocus(file, title: title) }
            }
            if let jpeg = look.still {
                // A kept picture goes in as what it is: dated when it was taken, and never over a newer one.
                PhoneWidgetShare.saveCamera(id: camera, name: body, doorbell: doorbell, jpeg: jpeg, takenAt: keptAt)
                PhoneWidgetShare.reloadWidgets(showing: camera)
            }
            if shown {
                PushRelay.log.notice("alert for \(body, privacy: .public) already shown from the Mac (not shown twice)")
                Self.noteAlerted(short, session: session, title: title)
                return true
            }
            // Its picture close on who or what was seen, cut from the full picture (as Google Home's is); with
            // nothing to close in on, the picture or the clip as it is. Whether it's that close-up.
            @MainActor func attach(_ file: URL, _ look: (still: Data?, focus: CGRect?)) async -> Bool {
                var all: [UNNotificationAttachment] = []
                var pictured = file
                if let focus = look.focus, let close = await CameraEventMedia.closeUp(file, focus: focus) { pictured = close }
                if let a = CameraEventMedia.attachment(pictured) { all.append(a) }
                // A clip also carries a still of it, as the alerts from the Mac do: Apple Watch shows a picture,
                // never a video.
                if pictured.pathExtension == "mp4", let jpeg = look.still, let f = CameraEventMedia.jpegFile(jpeg, name: "still-\(short)"),
                   let s = CameraEventMedia.attachment(f, identifier: "still") {
                    all.append(s)
                }
                c.attachments = all
                return pictured != file
            }
            var cut = false
            if let file { cut = await attach(file, look) }
            // The Mac's push may have come during the fetch: not shown twice.
            if await Self.alreadyShown(id: id, key: short) {
                PushRelay.log.notice("alert for \(body, privacy: .public) came from the Mac meanwhile (not shown twice)")
                if CameraEventMedia.pushArrived(short) { PushMissing.came() }
                return true
            }
            PushRelay.log.notice("alert for \(body, privacy: .public) shown here, picture: \(c.attachments.isEmpty ? "none" : how, privacy: .public)")
            // The Mac's push for it, if it comes after all, takes its place quietly.
            CameraEventMedia.noteShownHere(short)
            // Counted when the Mac's push for it never comes: three in a row, and Settings says so.
            if !quiet, PushRelay.shared.registered { PushMissing.shownHere(short) }
            // Through Sleep and the other Focuses, as the Mac's pushes and Google Home's camera alerts are: Time
            // Sensitive. Not a quiet one (caught up later), and quietIfStale, next, still makes a stale one passive.
            if !quiet { c.interruptionLevel = .timeSensitive }
            self.quietIfStale(c, happened: happened)
            Notifier.deliver(c, id: id)
            Self.noteAlerted(short, session: session, title: title)
            // Its one line in the family's log, once its picture is settled.
            let shownAt = Date()
            var line = CameraEventMedia.alertLine(camera: body, title: title, happened: happened, shown: shownAt,
                                                  picture: c.attachments.isEmpty ? "none" : how, cut: cut)
            defer { Diagnostics.shared.noteAlert(line, at: shownAt) }
            // Its picture came only after it went: put in its place, quietly. (Not when the Mac's push has come
            // meanwhile: that alert has the Mac's own picture.)
            guard got == nil, let late = await fetching?.value else { return true }
            let lateLook = await CameraEventMedia.stillAndFocus(late.file, title: title)
            if let jpeg = lateLook.still {
                let lateTaken = await Self.macPictureTaken(late, id: id, key: short)
                PhoneWidgetShare.saveCamera(id: camera, name: body, doorbell: doorbell, jpeg: jpeg, takenAt: lateTaken)
                PhoneWidgetShare.reloadWidgets(showing: camera)
            }
            guard !CameraEventMedia.pushArrived(short) else { return true }
            let lateCut = await attach(late.file, lateLook)
            c.sound = nil
            c.interruptionLevel = .passive
            let lateHow = late.fromMac ? "the Mac’s picture" : late.file.pathExtension == "mp4" ? "Google’s clip" : "Google’s snapshot"
            PushRelay.log.notice("alert for \(body, privacy: .public) given its picture after it was shown: \(lateHow, privacy: .public)")
            Notifier.deliver(c, id: id)
            let after = happened.map { String(format: " %.1f s after it happened", Date().timeIntervalSince($0)) } ?? ""
            line += "; its picture\(after): \(lateHow), \(lateCut ? "close on its subject" : "whole")"
            return true
        }
        #elseif os(macOS)
        // One alert per event, with its picture: the best there is within two seconds (Google's picture of the event
        // on a camera Google has given one for, `EventPicture.googleGives`; else the moment it happened, from the
        // camera's live stream; else a frame of the stream now; else its latest picture). Then it goes, here and to
        // every iPhone, the picture inside the push and kept full size here for the iPhones to fetch. A better picture
        // that comes after it (the moment, once it's picked; Google's; the stream started for it) takes its place
        // quietly, under the same id: here, on the iPhones and on the Apple TVs. (The alert waited for the best picture
        // before it went: up to seven seconds, and twenty when there was none at all.)
        let received = Date(), happened = eventHappened
        // The Mac's TVs & Cameras widget: the camera's red tag at once, its picture of the moment when there is one.
        let macCam = NestCameras.shared.cameras.first { $0.id == camera }
        let macTag = title.localizedCaseInsensitiveContains("person") ? "Person"
            : title.localizedCaseInsensitiveContains("motion") ? "Motion" : title.localizedCaseInsensitiveContains("ring") || title.localizedCaseInsensitiveContains("door") ? "Ring" : "Event"
        if !quiet, MacCameraShare.save(id: camera, name: macCam?.name ?? body, doorbell: macCam?.doorbell ?? false, event: macTag, eventAt: happened) {
            WidgetCenter.shared.reloadTimelines(ofKind: MacCameraShare.kind); WidgetCenter.shared.reloadTimelines(ofKind: "com.woodruff.family.widget.tvs")
        }
        // Apple's object detector, where this Mac has it, ready before the picture is picked: it finds the person
        // in the stream's frames when Vision's own finder doesn't.
        if VehicleWatch.watchesHere { VehicleDetector.shared.prepare() }
        let race = EventPicture(camera: camera, event: event, clip: clip, key: short, happened: happened, title: title)
        if let session { racing[session] = race }
        // Google sent this event's message a second time (this Mac couldn't get its alert out the first): the picture
        // kept for it then, which is the moment, not a frame of the stream a minute or two on (an empty drive).
        var given = picture
        if given == nil, let happened, Date().timeIntervalSince(happened) > 12, let kept = CameraEventMedia.eventImage(short) { given = kept }
        race.start(given: given)
        // A ring is answered now: the first picture in hand goes with it (somebody is standing at the door in any of
        // them), and a better one takes its place after. It waited up to two seconds for Google's or the moment's.
        let ring = macTag == "Ring"
        let googleWait: Double = !ring && EventPicture.googleGives(camera) ? Self.pictureWait : 0
        return Task { [weak self] in
            /// The alert with [got] as its picture, shown here and sent on: what its picture is, whether it's cut close
            /// on who or what was seen, and its push to the iPhones, still going (nil when none went). [again]: the same
            /// alert with a better picture than it went out with, quietly (no sound, no second banner, no second Live
            /// Activity); nil when that picture couldn't be read, and nothing changed. [toTVs]: its picture goes to the
            /// Google TVs and the LG too (once per alert: the first time it has one). On the main actor, as all it
            /// touches is (a function made inside the task isn't, by itself).
            /// [small]: its picture is under 1280 pixels across (the stream was at a low size just then).
            /// [larger]: it's the same alert again with a full-size picture in a small one's place.
            @MainActor func show(_ got: (file: URL, source: EventPicture.Source)?, again: Bool, toTVs: Bool, larger: Bool = false) async -> (picture: String, cut: Bool, push: Task<Bool, Never>?, small: Bool)? {
                if again {
                    c.sound = nil
                    c.interruptionLevel = .passive
                    c.userInfo["ring"] = nil
                }
                var thumb: String?
                var still: Data?
                // Where who or what was seen is in the picture (Vision): the small picture in the push is cropped to it,
                // and the alerts' small picture shows it (motion: the whole picture).
                var focus: CGRect?
                var shown: URL?
                var made: (file: URL, focus: CGRect?, image: CGImage, still: Data?, clipTime: Double?, figure: CGRect?)?
                // The camera's kept picture (nothing of the moment came, and it can be ten minutes old): when it was
                // taken. The push carries it ("pt"), so the widgets here and on the iPhones say that time, not now.
                var keptAt = got?.source == .kept ? CameraStreams.shared.stillAt[camera] : nil
                // Where who or what was seen is, so the small picture zooms in there as Google Home's does. A frame
                // picked from the stream says itself: where the person is in it, or where it differs from the scene.
                // Any other picture: where the camera's picture changed around the event (the stream's last few seconds,
                // on the Mac that keeps them), and Apple's object detector where this Mac has it.
                let picked = got?.source == .moment ? race.momentPick : nil
                let moved = picked?.moved ?? StreamMoment.moved(camera: camera, happened: happened ?? received)
                if let got {
                    // Said with the picture to an iPhone that asks for it (`CameraShare`) from the moment it's kept.
                    if let keptAt { CameraShare.shared.notePictureTaken(short, at: keptAt) }
                    made = await CameraEventMedia.keepEventPicture(got.file, key: short, title: title, moved: moved,
                                                                   subject: picked?.subject ?? (got.source == .given ? subject : nil))
                }
                // What came couldn't be read (a clip cut short): the camera's latest picture instead. (An update keeps
                // the picture it has.)
                if again, made == nil { return nil }
                // What the picture is, for the alert's line in the family's log.
                var what = got.map { race.text($0.source) } ?? "none"
                if made == nil, let jpeg = CameraStreams.shared.recentStill(camera, within: EventPicture.keptStillMost),
                   let u = CameraEventMedia.jpegFile(jpeg, name: "frame-kept-\(short)") {
                    let at = CameraStreams.shared.stillAt[camera]
                    if let at { CameraShare.shared.notePictureTaken(short, at: at) }
                    made = await CameraEventMedia.keepEventPicture(u, key: short, title: title, moved: moved)
                    if made != nil {
                        keptAt = at
                        PushRelay.log.notice("picture for \(body, privacy: .public): \(got == nil ? "none came" : "it couldn’t be read", privacy: .public), the camera’s latest picture instead")
                    }
                    what = EventPicture.Source.kept.text
                }
                if made == nil { what = "none" }
                if let made {
                    focus = made.focus; still = made.still; shown = made.file
                    // The Apple TVs' own alert for it (the hub only), as soon as its picture is kept for them to fetch
                    // (GET /event). They were told only after the push's small picture had been sized (dozens of
                    // encodes) and the close-up cut, and showed it that much later than the phones' banner.
                    if !quiet {
                        race.toldTVs = true
                        CameraShare.shared.noteEvent(key: short, camera: camera, name: body, title: title, focus: focus,
                                                     event: event, clip: race.clip ?? clip, happened: happened)
                    }
                    // A clip that came meanwhile goes in the push too.
                    if let later = race.clip, !later.isEmpty { c.userInfo["clip"] = later }
                    if let focus { c.userInfo["f"] = CameraEventMedia.focusText(focus) } else { c.userInfo["f"] = nil }
                    // The picture is a frame of Google's clip: how far in, so an iPhone that attaches the clip itself
                    // (away from home, where this Mac's picture can't be fetched) shows that frame, framed the same.
                    if let t = made.clipTime { c.userInfo["t"] = String(format: "%.2f", t) } else { c.userInfo["t"] = nil }
                    if let keptAt { c.userInfo["pt"] = String(format: "%.0f", keptAt.timeIntervalSince1970) } else { c.userInfo["pt"] = nil }
                    // And to an iPhone that asks for the picture (a picture of the moment in a kept one's place: nothing).
                    CameraShare.shared.notePictureTaken(short, at: keptAt)
                    let info = c.userInfo.reduce(into: [String: String]()) { out, kv in if let k = kv.key as? String, let v = kv.value as? String { out[k] = v } }
                    let budget = PushRelay.thumbnailBudget(id: id, title: c.title, body: c.body, userInfo: info, sound: c.sound != nil, passive: again,
                                                           category: c.categoryIdentifier.isEmpty ? nil : c.categoryIdentifier)
                    // Many small encodes to find the biggest that fits: off the main thread.
                    let image = made.image, framing = focus
                    thumb = await Task.detached(priority: .userInitiated) { CameraEventMedia.pushThumbnail(image, focus: framing, budget: budget) }.value
                }
                if let still, MacCameraShare.save(id: camera, name: macCam?.name ?? body, doorbell: macCam?.doorbell ?? false, jpeg: still, takenAt: keptAt) {
                    WidgetCenter.shared.reloadTimelines(ofKind: MacCameraShare.kind); WidgetCenter.shared.reloadTimelines(ofKind: "com.woodruff.family.widget.tvs")
                }
                // The latest event, for Send Test Camera Alert.
                Saved.save(LastCameraEvent.savedKey, LastCameraEvent(title: title, body: body, camera: camera, key: short, happened: happened,
                                                                     event: event ?? "", clip: race.clip ?? clip ?? "", at: received, thumb: thumb))
                if let thumb { c.userInfo["thumb"] = thumb }
                // The picture close on who or what was seen, cut from the full one: this Mac's own alert shows it, and
                // the iPhones fetch it for theirs (the camera share's GET /close).
                var close: URL?
                if let shown {
                    // (For a person, where they are: the figure found in the frame picked from the stream, which
                    // says so itself, or the one found in any other picture as it was kept (Google's, a ring's
                    // first one, the stream's frame now, the camera's latest). With nobody found nothing is said,
                    // and nobody is brought out of shade. The middle of the framing was given then, which isn't a
                    // figure and has no head to look at: a dark hedge or door there counted as somebody in shade.)
                    let who: CGRect? = SubjectCrop.kind(title) == .person ? (picked?.subject ?? made?.figure) : nil
                    if let focus { close = await CameraEventMedia.closeUp(shown, focus: focus, image: made?.image, subject: who) }
                    if let a = CameraEventMedia.attachment(close ?? shown) { c.attachments = [a] }
                }
                // In the log: what the picture is, how large, and how large the close-up cut from it (a small one is a
                // fog on the alert, and the log is where that shows).
                let waited = String(format: "%.1f", Date().timeIntervalSince(received))
                let whole = made.map { ", \($0.image.width)x\($0.image.height)" } ?? ""
                let cut = close.flatMap { CameraEventMedia.pixelSize($0) }.map { ", its close-up \($0.width)x\($0.height)" }
                    ?? (focus != nil ? ", on its subject" : "")
                PushRelay.log.notice("picture for \(body, privacy: .public) \(again ? "updated " : "", privacy: .public)after \(waited, privacy: .public) s: \(got.map { race.text($0.source) } ?? "none (no picture from Google, the live stream or before)", privacy: .public)\(whole, privacy: .public)\(cut, privacy: .public)\(thumb.map { ", \($0.count) characters in the push" } ?? ", none in the push", privacy: .public)")
                // The Apple TVs' alert for one with no picture at all (one with a picture was said above), and the alert
                // itself, here and on the iPhones.
                if !quiet, made == nil {
                    race.toldTVs = true
                    CameraShare.shared.noteEvent(key: short, camera: camera, name: body, title: title, focus: focus,
                                                 event: event, clip: race.clip ?? clip, happened: happened)
                }
                self?.quietIfStale(c, happened: happened)
                // (Its push, retries and all, goes on after this returns: the alert counts as sent once it has gone.)
                let pushing = Notifier.deliver(c, id: id)
                // The Google TVs' and the LG's card for it: its close-up, else the whole picture (the hub only). With how
                // good a picture it is (`rank`: a better one that follows takes its place on their cards, and the same
                // one passed on by a linked TV doesn't) and when it was taken (a kept still is said to be one).
                if toTVs, !quiet, let forTVs = close ?? shown {
                    let kind = CameraEventMedia.alertKind(title)
                    TVCameraPicture.send(camera: camera, name: body, kind: kind == "event" ? "motion" : kind, event: event,
                                         session: eventSession, at: happened ?? received, cropped: close != nil, file: forTVs,
                                         rank: TVCameraPicture.rank(source: got?.source.rawValue, cropped: close != nil) + (larger ? TVCameraPicture.overSmall : 0),
                                         taken: keptAt ?? happened ?? received)
                }
                let result = (picture: what, cut: close != nil, push: pushing,
                              small: made.map { max($0.image.width, $0.image.height) < CameraEventMedia.leastSide } ?? false)
                guard !quiet else { return result }
                // The camera's page lists its last events: this one's picture is kept for it, and its clip (now, if
                // Google's has come; else when it does, a few seconds after the event or in a later message).
                let when = happened ?? received
                let here = CameraEventMedia.cached(short).flatMap { $0.pathExtension == "mp4" ? $0 : nil }
                await CameraHistory.keep(key: short, camera: camera, title: title, at: when, picture: shown, clip: here, real: here != nil)
                guard !again, here == nil else { return result }
                NestAlerts.keepClip(camera: camera, key: short, title: title, at: when, name: body)
                // Google's clip, when it comes (in a later message, up to half a minute on): the picture being got is
                // kept for that long (`racing`), so a clip that comes meanwhile joins it.
                race.waiters += 1
                Task {
                    var url = race.clip ?? clip
                    var waited = 0
                    while (url ?? "").isEmpty, waited < 30 {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        waited += 2
                        url = race.clip
                    }
                    self?.letGo(race, session: session)
                    guard let url, !url.isEmpty, let token = try? await NestCameras.shared.accessToken() else { return }
                    let file = await CameraEventMedia.fetch(camera: camera, eventID: nil, clipURL: url, key: short,
                                                            until: Date().addingTimeInterval(60), using: token)
                    if let file, file.pathExtension == "mp4" {
                        await CameraHistory.keep(key: short, camera: camera, title: title, at: when, picture: nil, clip: file, real: true)
                    }
                }
                return result
            }
            // A picture slow to come (the camera's stream had stopped: two seconds and more) doesn't hold the Apple
            // TVs' alert up: said to them now without one, and again with its picture when that's kept (they put it in
            // its place).
            let early: Task<Void, Never>? = quiet ? nil : Task {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled, !race.toldTVs else { return }
                race.toldTVs = true
                CameraShare.shared.noteEvent(key: short, camera: camera, name: body, title: title, focus: nil,
                                             event: event, clip: race.clip ?? clip, happened: happened)
            }
            let got = await race.result(googleWait: googleWait, cap: Self.pictureWait, staleCap: Self.pictureWait, last: Self.pictureWait, atOnce: ring)
            let first = await show(got, again: false, toTVs: true)
            early?.cancel()
            let shownAt = Date()
            // A better picture than the one it went out with, when one comes in the event's first twenty seconds: the
            // alert is updated with it. (Not waited for here: its message is acknowledged once the alert is out.) Then
            // the alert's one line in the family's log, with both.
            Task {
                var line = CameraEventMedia.alertLine(camera: body, title: title, happened: happened, shown: shownAt,
                                                      picture: first?.picture ?? "none", cut: first?.cut ?? false)
                // (One that went out small, the stream at a low size just then, also gets the same moment at the
                // stream's full size when that comes in the next ten seconds.)
                let small = first?.small ?? false
                if let better = await race.better(than: got?.source, small: small, until: received.addingTimeInterval(20)),
                   let then = await show(better, again: true, toTVs: true, larger: small && better.source.rawValue >= (got?.source.rawValue ?? 0)) {
                    let after = happened.map { String(format: " %.1f s after it happened", Date().timeIntervalSince($0)) } ?? ""
                    line += "; a better one\(after): \(then.picture), \(then.cut ? "close on its subject" : "whole")"
                }
                Diagnostics.shared.noteAlert(line, at: shownAt)
                self?.letGo(race, session: session)
            }
            // Counted as alerted for (and its message acknowledged, as that waits for this) only once its push to the
            // iPhones has gone, retries and all. Counted as it was handed over, a push still going when the app quit (an
            // update) or the Mac's internet dropped never went, and the message Google sent again was taken for one
            // already alerted: the iPhones with Woodruff closed got nothing, nor the doorbell's Live Activity.
            // And not when it reached no iPhone at all (every post failed: this Mac's internet was out): its message
            // isn't acknowledged, and the copy Google sends again goes out then (quietly, if it's old by then).
            let sent = await first?.push?.value ?? true
            guard sent else {
                PushRelay.log.notice("alert for \(body, privacy: .public) reached no iPhone: sent again when Google sends its event again")
                self?.unsent(key, session: session, camera: camera)
                return false
            }
            NestAlerts.noteAlerted(short, session: session, title: title)
            return true
        }
        #else
        return nil
        #endif
    }

    #if os(macOS)
    /// [race] for the visit [session] is let go once nothing waits on it any more (its better picture, and Google's
    /// clip for the camera's page): a clip that comes in a later message until then joins it.
    private func letGo(_ race: EventPicture, session: String?) {
        race.waiters -= 1
        guard race.waiters <= 0, let session, racing[session] === race else { return }
        racing[session] = nil
    }

    /// The event's own clip, made here from the stream this Mac keeps (Google sends no clip for most of the family's
    /// cameras), kept on the camera's page with it ([key] the event's short id, [name] the camera's, for the log):
    /// something to play when the event is opened. The camera's own video (`CameraRecorder`: its last twenty-four
    /// seconds kept as video, at up to 30 frames a second), sixteen seconds of it; with none, the event keeps its
    /// picture. Google's clip, if one comes first, stays.
    private static func keepClip(camera: String, key short: String, title: String, at when: Date, name body: String) {
        let start = when.addingTimeInterval(-EventClip.before), end = when.addingTimeInterval(EventClip.after)
        Task {
            let video = FileManager.default.temporaryDirectory.appendingPathComponent("eventvideo-\(short).mp4")
            if let made = await CameraRecorder.clip(camera: camera, name: body, from: start, to: end, file: video) {
                if !CameraHistory.hasClip(short) {
                    await CameraHistory.keep(key: short, camera: camera, title: title, at: when, picture: nil, clip: made.url, real: true)
                    let size = ((try? made.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) / 1024
                    let length = String(format: "%.1f", made.seconds)
                    PushRelay.log.notice("clip for \(body, privacy: .public): video made here, \(length, privacy: .public) s, \(size, privacy: .public) KB")
                }
                try? FileManager.default.removeItem(at: made.url)
                return
            }
            // No video of it here (the stream had just started, or its frames came from the software decoder): the
            // event keeps its picture. (A slideshow of the pictures kept for alerts was made then: two and a half
            // a second, which played as anything but video.)
            PushRelay.log.notice("clip for \(body, privacy: .public): no video of it here, its picture only")
        }
    }

    /// An event whose kind of alert is off (Motion, unless it's turned on), on the Mac that sends: on the camera's page
    /// all the same, as Google Home lists it, with its picture (the moment it happened, from the stream this Mac keeps,
    /// else the stream's frame now) and its clip as an alert's are, but no alert, no push, no picture for the TVs and
    /// nothing asked of Google. One per visit, by the alerts' rules (a visit alerted for has its alert's already).
    private func keepWithoutAlert(type: String, title: String, camera: String, name: String, key: String, session: String, happened: Date?) {
        guard PushRelay.shared.isSender, posted[session] == nil, Self.alertedVisit(session) == nil else { return }
        if let was = historyOnly[session]?.title {
            // A ring after a person or motion tells more, and so does a person after motion; anything else doesn't.
            let tells = type.hasSuffix(".Chime") ? !was.localizedCaseInsensitiveContains("door")
                : type.hasSuffix(".Person") && was.localizedCaseInsensitiveContains("motion")
            guard tells else { return }
        }
        historyOnly[session] = (title: title, at: Date())
        let short = Self.shortID(key), when = happened ?? Date()
        Task { [weak self] in
            var picture = await StreamMoment.pick(camera: camera, key: short, happened: when, title: title)?.file
            if picture == nil, let jpeg = await CameraStreams.shared.liveFrame(camera, maxSide: CameraEventMedia.fullSide) {
                picture = CameraEventMedia.jpegFile(jpeg, name: "frame-page-\(short)")
            }
            // An alert went out for the visit meanwhile (its person came just after the motion): that one is on the page.
            guard let self, self.posted[session] == nil, Self.alertedVisit(session) == nil else { return }
            if let picture { await CameraHistory.keep(key: short, camera: camera, title: title, at: when, picture: picture, clip: nil) }
            PushRelay.log.notice("camera event kept for \(name, privacy: .public)'s page without an alert: \(title, privacy: .public), picture \(picture == nil ? "none" : "kept", privacy: .public)")
            Self.keepClip(camera: camera, key: short, title: title, at: when, name: name)
        }
    }
    #endif

    #if os(iOS)
    /// Whether this event's alert is already on the iPhone (the Mac's push), by its id or its event key.
    static func alreadyShown(id: String, key: String) async -> Bool {
        if NotificationHandler.presentedKeys.contains(key) { return true }
        // The Mac's push for it arrived (its extension noted it): while that's still getting its picture it isn't
        // delivered yet, and once opened or cleared it isn't delivered any more.
        if CameraEventMedia.pushArrived(key) { return true }
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        return delivered.contains { $0.request.identifier == id || ($0.request.content.userInfo["key"] as? String) == key }
    }

    /// When the Mac's picture of an alert ([got]) was taken, when it's the camera's kept picture rather than the moment:
    /// as the Mac said with it, else as its push for the alert says ("pt": a Mac from before said it only there). nil
    /// for Google's picture, the moment itself.
    static func macPictureTaken(_ got: (file: URL, fromMac: Bool, takenAt: Date?), id: String, key: String) async -> Date? {
        guard got.fromMac else { return nil }
        if let at = got.takenAt { return at }
        let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
        let push = delivered.first { $0.request.identifier == id || ($0.request.content.userInfo["key"] as? String) == key }
        return (push?.request.content.userInfo["pt"] as? String).flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
    }

    /// [task]'s value if it comes within [seconds], else nil (the task goes on, for whatever waits on it later).
    private static func value<T>(of task: Task<T?, Never>, within seconds: Double) async -> T? {
        await FirstOf<T>(1).run([{ await task.value }], deadline: Date().addingTimeInterval(seconds))
    }

    /// The oldest kept picture an alert here goes with (older, it goes without one, and gets one quietly if it comes).
    static let keptPictureMost: TimeInterval = 600

    /// The camera's latest picture with when it was taken, kept from its stream here, else the one the widgets show
    /// (an earlier alert's: a camera never opened on this iPhone has no other), only when it's at most
    /// `keptPictureMost` old.
    private static func recentPicture(_ camera: String) -> (jpeg: Data, at: Date)? {
        let now = Date()
        if let at = CameraStreams.shared.stillAt[camera], now.timeIntervalSince(at) < keptPictureMost,
           let jpeg = CameraStreams.shared.latestStill(camera) {
            return (jpeg, at)
        }
        guard let line = PhoneWidgetShare.loadCameras().first(where: { $0.id == camera }), let at = line.at,
              now.timeIntervalSince(at) < keptPictureMost, let name = line.file, let url = PhoneWidgetShare.artURL(name),
              let jpeg = try? Data(contentsOf: url) else { return nil }
        return (jpeg, at)
    }
    #endif

    /// The latest camera event this device alerted for (Send Test Camera Alert sends it again).
    static var lastEvent: LastCameraEvent? { Saved.load(LastCameraEvent.savedKey, as: LastCameraEvent.self) }

    // MARK: What's been alerted for (kept across launches)

    /// Each alert this device sent or showed (its event's short id, with when) and each visit's alert (its event
    /// session, with when and its title), kept an hour in its settings: a message about one of them that comes after
    /// the app has started again (an update, or the app ended) isn't a second alert. In memory only, they were: the
    /// Mac Studio alerted a visit again when Google's second message for it came just after an update restarted it.
    private static let alertedKeys = "nest.alerted.keys", alertedVisits = "nest.alerted.visits"
    private static let alertedFor: TimeInterval = 3600

    /// Whether the alert with the short id [short] went out in the last hour.
    static func alerted(_ short: String) -> Bool {
        guard let t = (UserDefaults.standard.dictionary(forKey: alertedKeys) as? [String: Double])?[short] else { return false }
        return Date().timeIntervalSince1970 - t < alertedFor
    }

    /// The title of the alert that went out for the visit [session] in the last hour, if one did.
    static func alertedVisit(_ session: String) -> String? {
        guard let v = (UserDefaults.standard.dictionary(forKey: alertedVisits) as? [String: String])?[session] else { return nil }
        guard let kept = visit(v), Date().timeIntervalSince1970 - kept.at < alertedFor else { return nil }
        return kept.title
    }

    /// The alert [short] (for the visit [session], titled [title]) went out.
    static func noteAlerted(_ short: String, session: String?, title: String) {
        let d = UserDefaults.standard, now = Date().timeIntervalSince1970
        var keys = (d.dictionary(forKey: alertedKeys) as? [String: Double] ?? [:]).filter { now - $0.value < alertedFor }
        keys[short] = now
        d.set(keys, forKey: alertedKeys)
        guard let session, !session.isEmpty else { return }
        var visits = (d.dictionary(forKey: alertedVisits) as? [String: String] ?? [:]).filter { entry in
            guard let kept = visit(entry.value) else { return false }
            return now - kept.at < alertedFor
        }
        // The door's alert stays the visit's: what a later one in it is checked against (a ring after a person alert
        // still goes; a person after the ring doesn't).
        let was = visits[session].flatMap { visit($0)?.title }
        if !(was?.localizedCaseInsensitiveContains("door") ?? false) { visits[session] = "\(now)|\(title)" }
        d.set(visits, forKey: alertedVisits)
    }

    /// A visit as it's kept ("when|title").
    private static func visit(_ v: String) -> (at: Double, title: String)? {
        guard let bar = v.firstIndex(of: "|"), let t = Double(v[..<bar]) else { return nil }
        return (t, String(v[v.index(after: bar)...]))
    }

    /// A short name for an event, the same on every device. Google's event ids are long, and the Mac's push to the
    /// iPhones carries at most 64 characters of it (Apple's limit), so the iPhone's own alert for the same event had
    /// a different id and showed a second time; with the same short id the two are one notification.
    static func shortID(_ key: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return String(h, radix: 16)
    }
}

#if os(macOS)
/// The Mac: the picture for one event's alert, got every way at once the moment the event comes. Google's own picture
/// of the event (its snapshot, asked for at once as it's made only within 30 seconds, or its clip's first frames) is
/// the one Google Home shows, so on a camera Google gives one for it's waited for a few seconds; meanwhile the moment
/// it happened is picked from the last few seconds of the camera's live stream (every camera is kept live on the Mac
/// that sends, `StreamMoment`), a frame of the stream now is ready in case that can't be had, and the camera's latest
/// picture is the last resort.
@MainActor
private final class EventPicture {
    enum Source: Int {
        case given = 0, google, moment, hub, live, grabbed, kept
        var text: String {
            switch self {
            case .given: return "the Mac’s own frame"
            case .google: return "Google’s picture of the event"
            case .moment: return "the moment it happened, from the stream"
            case .hub: return "the Mac Studio’s picture"
            case .live: return "the live stream, at once"
            case .grabbed: return "the live stream, started for it"
            case .kept: return "the camera’s latest picture"
            }
        }
    }

    let camera: String
    let event: String?
    let key: String
    /// When the event happened (Google's time) and its alert's title: which of the stream's last few seconds shows it.
    let happened: Date?
    let title: String
    private(set) var clip: String?
    private(set) var best: (file: URL, source: Source)?
    /// Google's fetches still going.
    private var googleBusy = 0
    private var askedImage = false
    /// The moment it happened is still being looked for in the stream's last few seconds.
    private var findingMoment = false
    /// Why that frame was picked ("person found"), for the log.
    private var momentWhy: String?
    /// The frame picked from the stream, with where its subject is in it.
    private(set) var momentPick: StreamMoment.Pick?
    /// What still waits on it (its alert's wait for a better picture, and its clip for the camera's page): it's let go
    /// once none does (`NestAlerts.letGo`).
    var waiters = 1
    /// The Apple TVs have been told of this alert (`CameraShare.noteEvent`).
    var toldTVs = false

    init(camera: String, event: String?, clip: String?, key: String, happened: Date? = nil, title: String = "") {
        self.camera = camera; self.event = event; self.clip = clip.flatMap { $0.isEmpty ? nil : $0 }; self.key = key
        self.happened = happened; self.title = title
    }

    func start(given: Data?) {
        if let given, let u = write(given, "given") { take(u, .given); return }
        google(clip: clip)
        moment()
        Task { [weak self] in
            guard let self else { return }
            if let jpeg = await CameraStreams.shared.liveFrame(self.camera, maxSide: CameraEventMedia.fullSide), let u = self.write(jpeg, "live") {
                self.take(u, .live)
                return
            }
            // Another of the family's Macs: the Mac that sends the alerts keeps every camera live and has its picture
            // of this moment a second or two after it (the close-up the iPhones show). Asked for that, rather than a
            // stream started for one picture: each start is one of the ten camera commands Google allows the whole
            // family a minute, and two Macs starting one for every alert spent them (in the minute after an alert
            // Google refused the Mac that sends, and the iPhones, theirs). Only when that Mac can't be reached at all
            // is a stream started here.
            if !PushRelay.shared.isSender {
                let got = await Self.hubPicture(self.key, within: 10)
                if let jpeg = got.jpeg, let u = self.write(jpeg, "hub") { self.take(u, .hub); return }
                if got.reached { return }
            }
            // Not live: its stream started for this one picture.
            guard let cam = NestCameras.shared.cameras.first(where: { $0.id == self.camera }), cam.webRTC, cam.online else { return }
            if let jpeg = await CameraStreams.shared.grabFrame(cam, timeout: 15, maxSide: CameraEventMedia.fullSide), let u = self.write(jpeg, "grab") {
                self.take(u, .grabbed)
            }
        }
    }

    /// The Mac that sends the alerts' picture of the event [key] (its camera share's GET /event), asked again every
    /// moment until it has made it or [within] seconds are up. [reached]: one of its addresses answered at all.
    nonisolated static func hubPicture(_ key: String, within: Double) async -> (jpeg: Data?, reached: Bool) {
        guard let token = CameraShareKey.token(), key.allSatisfy(\.isHexDigit) else { return (nil, false) }
        // Its home address only on the home network (elsewhere it's another machine, and the share key would go to it).
        let hosts = CameraShareHosts.usable()
        guard !hosts.isEmpty else { return (nil, false) }
        let deadline = Date().addingTimeInterval(within)
        var reached = false
        while Date() < deadline, !Task.isCancelled {
            for host in hosts {
                var c = URLComponents()
                c.scheme = "http"; c.host = host; c.port = Int(CameraShareKey.port); c.path = "/event"
                c.queryItems = [URLQueryItem(name: "id", value: key), URLQueryItem(name: "k", value: token)]
                guard let url = c.url else { continue }
                let r = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
                guard let (d, resp) = try? await URLSession.shared.data(for: r), let h = resp as? HTTPURLResponse else { continue }
                reached = true
                if h.statusCode == 200, d.count > 500 { return (d, true) }
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        return (nil, reached)
    }

    /// The moment it happened, from the last few seconds of the camera's stream this Mac keeps: better than a frame of
    /// the stream now, not as good as Google's own picture of the event.
    private func moment() {
        guard let happened else { return }
        findingMoment = true
        let camera = camera, key = key, title = title
        Task { [weak self] in
            let got = await StreamMoment.pick(camera: camera, key: key, happened: happened, title: title)
            guard let self else { return }
            self.findingMoment = false
            if let got {
                self.momentWhy = got.why
                self.momentPick = got
                self.take(got.file, .moment)
            }
        }
    }

    /// What [s] was, for the log ("the moment it happened, from the stream (person found)").
    func text(_ s: Source) -> String {
        guard s == .moment, let why = momentWhy else { return s.text }
        return "\(s.text) (\(why))"
    }

    /// The event's clip came in a later message.
    func offerClip(_ url: String) {
        guard clip == nil else { return }
        clip = url
        google(clip: url)
    }

    private func google(clip: String?) {
        let image = askedImage ? nil : event.flatMap { $0.isEmpty ? nil : $0 }
        guard image != nil || clip != nil else { return }
        if image != nil { askedImage = true }
        googleBusy += 1
        let camera = camera, key = key
        Task { [weak self] in
            let token = try? await NestCameras.shared.accessToken()
            var file: URL?
            if let token {
                file = await CameraEventMedia.fetch(camera: camera, eventID: image, clipURL: clip, key: key,
                                                    until: Date().addingTimeInterval(20), using: token)
            }
            // (Noted even when it comes after the alert has gone, and this is no longer here to take it.)
            if file != nil { EventPicture.noteGoogleGave(camera) }
            guard let self else { return }
            self.googleBusy -= 1
            if let file { self.take(file, .google) }
        }
    }

    // MARK: Whether Google gives this camera's pictures

    private static let gaveKey = "nest.googleGave"
    /// A camera Google hasn't given a picture for in this long isn't waited on for one.
    private static let gaveFor: TimeInterval = 30 * 86400

    /// Whether Google has given an event's picture for [camera] (its snapshot or its clip) in the last month: only
    /// then is an alert held back for Google's. The newer Nest cameras give other apps neither, and every alert of
    /// theirs was held up to four and a half seconds for a picture that never came, though the frame from the
    /// stream was picked within a second.
    static func googleGives(_ camera: String) -> Bool {
        guard let at = (UserDefaults.standard.dictionary(forKey: gaveKey) as? [String: Double])?[camera] else { return false }
        return Date().timeIntervalSince1970 - at < gaveFor
    }

    /// Google gave a picture of one of [camera]'s events: its alerts wait for Google's from now on.
    private static func noteGoogleGave(_ camera: String) {
        var all = UserDefaults.standard.dictionary(forKey: gaveKey) as? [String: Double] ?? [:]
        if !googleGives(camera) {
            let name = NestCameras.shared.cameras.first { $0.id == camera }?.name ?? "a camera"
            PushRelay.log.notice("Google gave a picture for \(name, privacy: .public): its alerts wait for Google’s from now on")
        }
        all[camera] = Date().timeIntervalSince1970
        UserDefaults.standard.set(all, forKey: gaveKey)
    }

    private func take(_ u: URL, _ s: Source) {
        if best == nil || s.rawValue < best!.source.rawValue { best = (u, s) }
    }

    private func write(_ d: Data, _ tag: String) -> URL? {
        CameraEventMedia.jpegFile(d, name: "frame-\(tag)-\(key)")
    }

    /// How recent the camera's latest picture must be to stand for the moment (its stream dropped only just now).
    static let freshStill: TimeInterval = 30
    /// The oldest it's ever used at all: an alert at night once showed the afternoon. Older, the alert goes without a
    /// picture (and gets one quietly once the stream, started again, brings it).
    static let keptStillMost: TimeInterval = 600

    /// The picture to alert with: Google's as soon as it's there; else, once [googleWait] seconds are up (or Google
    /// has nothing; none at all on a camera Google gives no pictures for), the moment it happened from the stream
    /// (waited for until [cap] at most), else the stream's frame;
    /// with nothing at all by [cap], the camera's latest picture if it's from the last half minute, and by [staleCap]
    /// whatever its age (an older one shows an earlier moment, while the stream started for this, or Google's clip a few
    /// seconds behind the event, can still bring this one); nil only when there's still nothing after [last] seconds.
    /// [atOnce] (a ring): the first picture there is, whatever it's of, without waiting for a better.
    func result(googleWait: Double, cap: Double, staleCap: Double, last: Double, atOnce: Bool = false) async -> (file: URL, source: Source)? {
        let t0 = Date()
        while true {
            let waited = Date().timeIntervalSince(t0)
            if let b = best {
                if atOnce { return b }
                // The moment it happened is still being picked: a frame of the stream now waits for it.
                let picking = findingMoment && b.source.rawValue > Source.moment.rawValue && waited < cap
                if b.source.rawValue <= Source.google.rawValue || ((googleBusy == 0 || waited >= googleWait) && !picking) { return b }
            } else if waited >= cap {
                let age = CameraStreams.shared.stillAt[camera].map { Date().timeIntervalSince($0) } ?? .infinity
                if age < Self.freshStill || (waited >= staleCap && age < Self.keptStillMost), let jpeg = CameraStreams.shared.latestStill(camera),
                   let u = write(jpeg, "kept") {
                    return (u, .kept)
                }
            }
            if waited >= last { return best }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// A better picture than [sent] (the one the alert went out with; nil: none), as soon as one has come; nil when
    /// none has by [deadline], or none can (Google's own picture, or the Mac's own frame, is the best there is).
    /// While the moment it happened is still being picked from the stream, a frame of the stream now that came first
    /// waits for it (as `result` does), until [deadline]: the alert was updated with that frame, and the moment, a better
    /// one, never came.
    /// [small]: the alert went out with a picture under 1280 pixels across (Google's stream sends a small one for a
    /// while after it starts, and when its connection is poor: seven of a hundred of the family's alerts, a blur on
    /// the phone). The stream's later frames are then looked through every second and a half for ten seconds, and
    /// the moment at full size is a better picture too (`larger`).
    func better(than sent: Source?, small: Bool = false, until deadline: Date) async -> (file: URL, source: Source)? {
        let bar = sent?.rawValue ?? Int.max
        guard bar > Source.google.rawValue || small else { return nil }
        let lookUntil = Date().addingTimeInterval(10)
        var nextLook = Date().addingTimeInterval(1.2)
        while Date() < deadline {
            if let b = best, b.source.rawValue < bar,
               !(findingMoment && b.source.rawValue > Source.moment.rawValue) { return b }
            if small, Date() >= nextLook {
                if Date() < lookUntil {
                    nextLook = Date().addingTimeInterval(1.5)
                    if let got = await larger() { return got }
                } else if bar <= Source.google.rawValue {
                    // (Nothing else can come for it.)
                    return nil
                }
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        if let b = best, b.source.rawValue < bar { return b }
        return nil
    }

    /// The moment it happened, picked again from the stream's frames now that later ones have come, when that brings
    /// a full-size frame that still shows what the alert is about: the person for a person's alert, something
    /// clearly changed for a vehicle's or a package's (a clear picture of an empty drive is no better than a small
    /// one with the car in it), any for motion.
    private func larger() async -> (file: URL, source: Source)? {
        guard !findingMoment, let happened,
              let got = await StreamMoment.pick(camera: camera, key: key, happened: happened, title: title),
              let size = CameraEventMedia.pixelSize(got.file), max(size.width, size.height) >= CameraEventMedia.leastSide else { return nil }
        switch SubjectCrop.kind(title) {
        case .person: if got.subject == nil { return nil }
        case .whole: break
        default: if got.moved == nil { return nil }
        }
        momentWhy = got.why + ", at the stream’s full size"
        momentPick = got
        return (got.file, .moment)
    }
}
#endif

/// A camera alert as it went out: what Send Test Camera Alert sends again, picture and clip included.
struct LastCameraEvent: Codable, Equatable {
    static let savedKey = "nest.lastEvent"
    var title: String
    var body: String
    var camera: String
    var key: String
    /// When it happened by Google's clock (nil: an older record).
    var happened: Date? = nil
    var event: String
    var clip: String
    var at: Date
    /// The small picture the Mac sent with it.
    var thumb: String? = nil
}

/// The cameras' alerts on this device: Settings → Notifications → Camera Alerts.
struct AlertsSection: View {
    var title = "Alerts on This Device"
    /// Offers to connect the cameras again when they can't alert yet (it signs them out first, so only where the
    /// cameras are connected); elsewhere it says where that's done.
    var showsReconnect = true
    // Read through UserDefaults (the keys `NestAlerts` keeps them under, and what each starts as), so a switch synced
    // from another device shows here at once: read once as the page was made, it kept its old place while this
    // device already alerted by the new choice.
    @AppStorage("nest.alert.person") private var person = true
    @AppStorage("nest.alert.motion") private var motion = false
    @AppStorage("nest.alert.doorbell") private var doorbell = true
    @State private var status = NestAlerts.shared.status

    var body: some View {
        Section {
            Toggle("Doorbell Rings", isOn: $doorbell).onChange(of: doorbell) { _, v in NestAlerts.shared.doorbell = v }
            Toggle("Person Seen", isOn: $person).onChange(of: person) { _, v in NestAlerts.shared.person = v }
            Toggle("Motion", isOn: $motion).onChange(of: motion) { _, v in NestAlerts.shared.motion = v }
            if !NestCameras.shared.canAlert {
                if showsReconnect {
                    Button("Connect Again to Turn On Alerts") { NestCameras.shared.signOut() }
                } else {
                    Text("Connect the cameras again in Smart Home → Cameras to turn these on.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: { Text(title) } footer: {
            #if os(iOS) || os(tvOS)
            // One block of text: a footer shows only its first view, which hid the line about the last alert.
            VStack(alignment: .leading, spacing: 6) {
                if let last = CameraEventMedia.lastPush {
                    Text("Last alert from the Mac: \(last.at.formatted(date: .abbreviated, time: .shortened)). \(last.what).")
                        .foregroundStyle(.primary)
                } else {
                    Text("No alert from the Mac has reached this iPhone yet (or its picture step couldn’t report back).")
                        .foregroundStyle(.primary)
                }
                Text("Status: \(status). Alerts come straight away while Woodruff is open or was used in the last little while; when it’s been closed a long time, iOS only lets it check now and then.")
            }
            #else
            Text("Status: \(status). The Mac listens all the time Woodruff is open (it keeps running in the menu bar).")
            #endif
        }
        .task {
            while !Task.isCancelled {
                // Only when it's changed: the switches above aren't redrawn every 2 seconds for nothing.
                let now = NestAlerts.shared.status
                if now != status { status = now }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}

#if os(iOS)
/// The alerts this iPhone had to show by itself because the Mac's push for them never came. With the Mac Studio's app
/// closed or its internet out (and no other Mac at home to send in its place), alerts came only while Woodruff was
/// open on the iPhone, late, and nothing on the iPhone said why. Three in a row and Settings says so
/// (`NeedsAttention`), with what this iPhone found of the Mac Studio when it looked (for an hour after it looked);
/// one push arriving clears it.
enum PushMissing {
    private static let key = "alerts.pushMissing"
    /// What the Mac Studio was found to be, the last time an alert came without its push: "up" (its app answers: it's
    /// on, and sent nothing), "down" (asked from the home network, it didn't answer), or nothing kept (it couldn't be
    /// told: away from home, with no way in).
    private static let foundKey = "alerts.pushMissing.macStudio"
    /// When it was found so (seconds since 1970). The Mac Studio was asked once, then, and may have been turned on
    /// or off since: Settings says what was found in the past, and after `foundFor` (an hour) nothing of it.
    private static let foundAtKey = "alerts.pushMissing.macStudioAt"
    private static let foundFor: TimeInterval = 3600
    /// How long the Mac's push is given to come after all before an alert counts as one it never brought.
    private static let patience: Double = 90

    /// This iPhone showed [event]'s alert itself: looked at again once the Mac's push has had time to come.
    static func shownHere(_ event: String) {
        guard !event.isEmpty else { return }
        let shown = Date()
        Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(patience * 1_000_000_000))
            await settle(event, shown: shown)
        }
    }

    private static func settle(_ event: String, shown: Date) async {
        // Woodruff slept past the hour a push's arrival is remembered for: nothing can be said of this one.
        guard Date().timeIntervalSince(shown) < 3000 else { return }
        if CameraEventMedia.pushArrived(event) { came(); return }
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !list.contains(event) else { return }
        list.append(event)
        UserDefaults.standard.set(Array(list.suffix(6)), forKey: key)
        guard list.count >= 3 else { return }
        // The third in a row, and each one after: is the Mac Studio there at all? (Its answer tells an alert turned
        // off on it from a Mac Studio that's off.)
        let found = await macStudio()
        // (A push came while it was asked: there's nothing to say.)
        guard UserDefaults.standard.object(forKey: key) != nil else { return }
        if let found {
            UserDefaults.standard.set(found, forKey: foundKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: foundAtKey)
        } else {
            UserDefaults.standard.removeObject(forKey: foundKey)
            UserDefaults.standard.removeObject(forKey: foundAtKey)
        }
    }

    /// "up" when the Mac Studio's app answers at one of its addresses (its camera share, open whenever the app is);
    /// "down" when it doesn't and its home address was among those asked (this iPhone is at home: `CameraShareHosts`
    /// leaves that address out anywhere else); nil when it can't be told.
    private static func macStudio() async -> String? {
        let hosts = CameraShareHosts.usable()
        var home = false
        for host in hosts {
            if CameraShareHosts.isPrivate(host) { home = true }
            if case .answers = await NetProbe.check(host: host, port: CameraShareKey.port, timeout: 3) { return "up" }
        }
        return home ? "down" : nil
    }

    /// The Mac's push brought an alert: it's sending.
    static func came() {
        guard UserDefaults.standard.object(forKey: key) != nil else { return }
        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: foundKey)
        UserDefaults.standard.removeObject(forKey: foundAtKey)
    }

    /// What Settings says, when the last three alerts all came without the Mac's push.
    static var problem: String? {
        guard CameraEventMedia.notesPushes, (UserDefaults.standard.stringArray(forKey: key) ?? []).count >= 3 else { return nil }
        return text(found: fresh(UserDefaults.standard.string(forKey: foundKey),
                                 foundAt: UserDefaults.standard.double(forKey: foundAtKey), now: Date()))
    }

    /// [found] while it can still be said at [now]: nil once it's more than an hour since it was found ([foundAt],
    /// seconds since 1970), or when no time was kept with it (0).
    static func fresh(_ found: String?, foundAt: Double, now: Date) -> String? {
        guard let found, foundAt > 0, now.timeIntervalSince1970 - foundAt <= foundFor else { return nil }
        return found
    }

    /// [found]: "up", "down" or nil (`foundKey`). What was found is said in the past: it was true when this iPhone
    /// looked, and may not be now.
    static func text(found: String?) -> String {
        switch found {
        case "up":
            return "The last three alerts came late. The Mac Studio was on with Woodruff open, but sent no push for them. "
                + "In Woodruff’s Settings on the Mac Studio, check that the same alerts are turned on and that Send from This Mac is on."
        case "down":
            return "The last three alerts came late: the Mac Studio wasn’t answering when this iPhone looked, and no other Mac sent them. "
                + "Check that the Mac Studio is on, with Woodruff open."
        default:
            return "The last three alerts came late: the Mac Studio’s push for them never arrived. "
                + "Check that Woodruff is open on the Mac Studio with the same alerts turned on."
        }
    }
}

/// Time asked of iOS to finish one camera alert (its wait for the Mac's push, its picture), so it still goes out when
/// Woodruff is closed meanwhile; given back once it's out, or when iOS says the time is up.
@MainActor
final class AlertHold {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Woodruff camera alert") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif

/// This device's own lasting id (the same one settings sync uses), made once.
enum DeviceID {
    static var value: String {
        if let s = UserDefaults.standard.string(forKey: "sync.id") { return s }
        let s = UUID().uuidString
        UserDefaults.standard.set(s, forKey: "sync.id")
        return s
    }
}
