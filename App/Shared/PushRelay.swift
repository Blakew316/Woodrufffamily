import Foundation
import SwiftUI
import Network
import CryptoKit
import UserNotifications
import os
import WoodruffKit
import UniformTypeIdentifiers
#if os(iOS) || os(tvOS)
import UIKit
#elseif os(macOS)
import AppKit
import IOKit.ps
#endif

/// Alerts that reach the iPhones even when Woodruff is closed, through Apple's push service.
///
/// The Macs are always on and already see everything (cameras, TVs, the Wi‑Fi, the washer). When one of them
/// has an alert, it sends it as a real push to every family iPhone. Each iPhone puts its own push address in
/// the synced settings; the push key (made once in the Apple developer account) syncs to every Mac.
/// Several Macs may be on: the Mac with the lowest ID among the ones currently sending is the one that sends,
/// and every alert carries a fixed ID, so even if two send, the iPhone shows it once.
@Observable @MainActor
final class PushRelay {
    static let shared = PushRelay()
    static let tokensKey = "pushTokens"
    static let service = "_woodruffrelay._tcp"

    struct Token: Codable, Equatable, Sendable {
        var token: String   // hex
        var env: String     // "development" or "production"
        var topic: String   // the iPhone app's bundle ID
        var name: String
        var at: Double
        /// iPhone: its address for starting the doorbell's Live Activity (hex), when it has one.
        var start: String? = nil
        /// iPhone: its camera widgets' push address (hex), when one of them is on its Home Screen or Lock Screen.
        var widgets: String? = nil
        /// iPhone: the cameras those widgets show (nil or empty: not known yet).
        var widgetCameras: [String]? = nil

        /// Its camera widgets show one of [cameras] (any, while it hasn't said which).
        func widgetsShow(_ cameras: Set<String>) -> Bool {
            guard let shown = widgetCameras, !shown.isEmpty else { return true }
            return shown.contains { cameras.contains($0) }
        }
    }

    private(set) var lastSent: Date?
    private(set) var lastError: String?
    private(set) var registered = false
    private(set) var otherRelays: [String] = []

    /// Every family iPhone's push address, by device (synced: each iPhone adds its own; see `reloadTokens`).
    private(set) var tokens: [String: Token] = Saved.load("pushTokens", as: [String: Token].self) ?? [:]
    /// Goes up whenever the push key changes here or arrives from another Mac, so what shows it looks again.
    private(set) var keyChanges = 0
    var keyID: String { _ = keyChanges; return Keychain.get("apns.keyid") ?? "" }
    /// Reads `keyChanges` first, whatever the Keychain holds: a page showing "Not Set Up" then shows the key as soon
    /// as it's saved here or arrives from another Mac.
    var hasKey: Bool { _ = keyChanges; return Keychain.get("apns.key") != nil && !(Keychain.get("apns.keyid") ?? "").isEmpty }
    /// This copy was built able to have push (its profile carries the push entitlement): its iPhone can sign up for
    /// instant alerts. Read from the app's profile once.
    static let builtWithPush: Bool = appEnvironment() != nil
    /// What the Mac's pushes did (Console: subsystem com.woodruff.family, category alerts).
    nonisolated static let log = Logger(subsystem: "com.woodruff.family", category: "alerts")
    /// Whether this Mac sends (each Mac's own choice; not synced).
    var sendsFromHere: Bool {
        get { UserDefaults.standard.object(forKey: "push.sendFromHere") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "push.sendFromHere"); advertise() }
    }
    var isSender: Bool {
        #if os(macOS)
        guard hasKey, sendsFromHere else { return false }
        // The Mac Studio (the updater's hub) sends; the other Macs (followers) never do. Deciding over the home Wi‑Fi
        // alone, a Mac away from it (a MacBook on the road) couldn't see the Mac Studio and sent every alert again.
        // Another Mac sends in its place only while the Mac Studio can't be found from home (`PushStandIn`).
        switch Self.updaterRole() {
        case "hub": return true
        case "follower": return standingIn
        default: break
        }
        return otherRelays.allSatisfy { DeviceID.value <= $0 }
        #else
        return false
        #endif
    }

    #if os(macOS)
    /// This Mac's role in the updater ("hub" or "follower"; nil when it isn't set up), read at most once a minute.
    private static var roleRead: (String?, Date)?
    static func updaterRole() -> String? {
        if let r = roleRead, Date().timeIntervalSince(r.1) < 60 { return r.0 }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Woodruff Family/Updater/config.json")
        var role: String?
        if let data = try? Data(contentsOf: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            role = json["role"] as? String
        }
        roleRead = (role, Date())
        return role
    }
    #endif

    @ObservationIgnored private var jwt: (String, Date)?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var browser: NWBrowser?
    /// The wait before searching again after a failed search: 5 s, doubling to five minutes, back to 5 s on a result.
    @ObservationIgnored private var browseRetry: Double = 5
    @ObservationIgnored private var wakeWatch: NSObjectProtocol?
    /// Every other Mac heard saying it's ready to send (its name → the proof in its advertisement). Only those whose
    /// proof checks out count (`recount`).
    @ObservationIgnored private var heard: [String: String] = [:]
    /// And each one's word that it's a follower (the updater's role), with its own proof: a Mac that doesn't say so
    /// may be the Mac Studio.
    @ObservationIgnored private var heardFollower: [String: String] = [:]
    /// And each follower's word that it sends in the Mac Studio's place now, with its own proof.
    @ObservationIgnored private var heardStanding: [String: String] = [:]
    /// And what each one says anew at every renewal ("" from a build from before it did).
    @ObservationIgnored private var heardFresh: [String: String] = [:]
    /// The last of those heard from each Mac, and when it last changed: a Mac that dropped off the network without a
    /// word stays listed for minutes, saying the same thing. Kept when the search starts again or fails (the same
    /// word shown again isn't a change).
    @ObservationIgnored private var freshSaid: [String: String] = [:]
    @ObservationIgnored private var freshChanged: [String: Date] = [:]
    /// When the search for the other Macs failed, while it has shown nothing since: until it does, this Mac can't hear
    /// whether another has the job (`PushStandIn.deaf`).
    @ObservationIgnored private var deafSince: Date?
    /// The Mac, a follower: it sends in the Mac Studio's place, which can't be found from home (`PushStandIn`).
    private(set) var standingIn = false
    #if os(macOS)
    /// When the Mac Studio was last heard on the network or reached at its address (this app's start, or this Mac's
    /// waking, until then); whether a Mac that may be it is heard now; and the other followers heard ready.
    @ObservationIgnored private var hubLast = Date()
    @ObservationIgnored private var hubHeard = false
    @ObservationIgnored private var followers: [String] = []
    /// Of those followers: the ones that say they send in the Mac Studio's place now, and the ones on a build from
    /// before a Mac could say so.
    @ObservationIgnored private var standers: [String] = []
    @ObservationIgnored private var quiet: [String] = []
    @ObservationIgnored private var standIn: Task<Void, Never>?
    @ObservationIgnored private var lastLook = Date()
    /// A look for the Mac Studio is going on (one at a time).
    @ObservationIgnored private var looking = false
    /// How many looks running this Mac, sending in the Mac Studio's place, couldn't show it's at home.
    @ObservationIgnored private var misses = 0
    /// The iPhones have heard with a sound that the Mac Studio is away (until it's heard or reached again).
    @ObservationIgnored private var outageTold = false
    /// When this Mac last noted the router it's behind at home, and where it keeps the ones it has noted.
    @ObservationIgnored private var routerNoted = Date.distantPast
    private static let routersKey = "standin.routers"
    #endif
    /// Renews this Mac's proof and checks the others' again, every two minutes.
    @ObservationIgnored private var renewal: Task<Void, Never>?
    #if os(macOS)
    /// Keeps the cameras watched at full speed with Woodruff's window hidden (macOS otherwise naps an app in the
    /// background, and its checks for camera events slow to a crawl).
    @ObservationIgnored private var watching: NSObjectProtocol?
    /// While this Mac sends the family's alerts: it doesn't idle to sleep (the screen still does), or the alerts stop.
    @ObservationIgnored private var awake: NSObjectProtocol?
    #endif

    // MARK: iPhone: registering

    func start() {
        #if os(iOS) || os(tvOS)
        UIApplication.shared.registerForRemoteNotifications()
        #else
        if watching == nil {
            watching = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                             reason: "Watching the cameras and TVs for alerts")
        }
        advertise()
        browse()
        keepAwake()
        #endif
        #if os(macOS)
        // After the Mac sleeps, look and say so on the Wi‑Fi again (once it's back).
        if wakeWatch == nil {
            wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wokeUp() }
            }
        }
        if renewal == nil {
            renewal = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 120_000_000_000)
                    guard let self else { return }
                    self.advertise()
                    self.recount()
                }
            }
        }
        watchForHub()
        #endif
    }

    /// Reads the iPhones' push addresses again (one signed up, or one was removed, on another device).
    func reloadTokens() {
        let t = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        if t != tokens { tokens = t }
    }

    /// The push key changed on another Mac (or was removed there): sign with the new one, and this Mac says on the
    /// Wi‑Fi whether it can send now.
    func keysChanged() {
        jwt = nil
        keyChanges += 1
        advertise()
        recount()
    }

    /// The iPhone's push address, put where every Mac can read it.
    func didRegister(_ deviceToken: Data) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        #if DEBUG
        let env = "development"
        #else
        let env = Self.appEnvironment() ?? "development"
        #endif
        #if os(iOS) || os(tvOS)
        let name = UIDevice.current.name
        #else
        let name = Host.current().localizedName ?? "Mac"
        #endif
        let topic = Bundle.main.bundleIdentifier ?? ""
        registered = true
        if let old = all[DeviceID.value], old.token == hex, old.env == env, old.topic == topic, old.name == name {
            if all != tokens { tokens = all }
            return
        }
        #if os(iOS)
        // A new address can come in a launch iOS made in the background, where the settings sync isn't running. It takes
        // its starting point first (safe to do again), so the address counts as a change made here: taken after it,
        // the family's older copy on the TVs could put the old address back.
        if !Demo.isOn {
            SettingsSync.shared.prepare(Fleet.shared)
            all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        }
        #endif
        all[DeviceID.value] = Token(token: hex, env: env, topic: topic, name: name, at: Date().timeIntervalSince1970,
                                    start: all[DeviceID.value]?.start ?? pendingStart,
                                    widgets: all[DeviceID.value]?.widgets ?? pendingWidgets,
                                    widgetCameras: all[DeviceID.value]?.widgetCameras ?? pendingWidgetCameras)
        tokens = all
        Saved.save(Self.tokensKey, all)
        #if os(iOS)
        // Sent on at once, onto the TVs, where the Mac Studio reads it (also from the background, with time asked for
        // to finish): only for a new address, so an unchanged one costs nothing.
        if !Demo.isOn { Task { await SettingsSync.shared.syncNow() } }
        #endif
    }

    func didFail(_ error: Error) { lastError = error.localizedDescription }

    /// iPhone: the address the Macs start the doorbell's Live Activity with (kept until this iPhone has signed up).
    @ObservationIgnored private var pendingStart: String?
    func setStartToken(_ hex: String) {
        guard !hex.isEmpty else { return }
        pendingStart = hex
        var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        guard var mine = all[DeviceID.value], mine.start != hex else { return }
        mine.start = hex
        all[DeviceID.value] = mine
        tokens = all
        Saved.save(Self.tokensKey, all)
    }

    /// iPhone: the address the Mac Studio reloads this iPhone's camera widgets with (WidgetKit's), nil when none of
    /// them is set up, and the cameras they show: the push goes only for those cameras' alerts (kept until this
    /// iPhone has signed up).
    @ObservationIgnored private var pendingWidgets: String?
    @ObservationIgnored private var pendingWidgetCameras: [String]?
    func setWidgetToken(_ hex: String?, cameras: [String]) {
        pendingWidgets = hex
        pendingWidgetCameras = cameras
        var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        guard var mine = all[DeviceID.value], mine.widgets != hex || mine.widgetCameras != cameras else { return }
        mine.widgets = hex
        mine.widgetCameras = cameras
        all[DeviceID.value] = mine
        tokens = all
        Saved.save(Self.tokensKey, all)
        Self.log.notice("camera widgets' push address \(hex == nil ? "cleared (none of them set up)" : "handed to the Macs", privacy: .public)")
    }

    /// What the setup page shows under it (a key file that couldn't be read).
    func showError(_ message: String) { lastError = message }

    /// "development" for apps installed from Xcode, "production" for TestFlight/App Store, from the app's own profile.
    /// (Reads only the app's own files, so from anywhere.)
    nonisolated static func provisionedEnvironment() -> String? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: url), let text = String(data: raw, encoding: .isoLatin1),
              let r = text.range(of: "<key>aps-environment</key>") else { return nil }
        let after = text[r.upperBound...]
        guard let s = after.range(of: "<string>"), let e = after.range(of: "</string>", range: s.upperBound..<after.endIndex) else { return nil }
        return String(after[s.upperBound..<e.lowerBound])
    }

    /// The push service this copy uses: its profile's, else "production". TestFlight and the App Store take the
    /// profile out of the app, and only they have none (a TestFlight iPhone signed up as "development", so the Mac
    /// sent its alerts to the wrong service and then dropped its address).
    nonisolated static func appEnvironment() -> String? {
        if let e = provisionedEnvironment() { return e }
        #if os(iOS) && !targetEnvironment(simulator)
        return Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") == nil ? "production" : nil
        #else
        return nil
        #endif
    }

    // MARK: Mac: sending

    /// Sends one alert to every iPhone (only on the Mac that's the sender; elsewhere nothing happens). Returns the
    /// sending, done once it has gone to every iPhone or given up (retries and all: up to half a minute), nil when
    /// nothing is sent: false when it reached none of them though it could have (`send`).
    /// [sound] false: a quiet update of an alert already shown (a camera's clip that came after it).
    /// [passive]: an update of an alert already shown (a camera's better picture): it replaces it in the list without
    /// lighting the screen or showing a second banner.
    @discardableResult
    func relay(id: String, title: String, body: String, category: String? = nil, userInfo: [String: String] = [:], sound: Bool = true,
               passive: Bool = false) -> Task<Bool, Never>? {
        guard isSender, !tokens.isEmpty else { return nil }
        // Numbered now, in the order they're asked for (`superseded`).
        sends += 1
        latestSend[id] = sends
        if latestSend.count > 200 {
            let oldest = sends - 200
            latestSend = latestSend.filter { $0.value > oldest }
        }
        let n = sends
        let task = Task { await send(id: id, title: title, body: body, category: category, userInfo: userInfo, sound: sound, passive: passive, n: n) }
        latestTask[id] = (n, task)
        if latestTask.count > 200 { latestTask = latestTask.filter { $0.value.n > n - 200 } }
        return task
    }

    /// The latest send of each alert (by its id), with its number: a send whose posts were all left to a newer one
    /// reached the iPhones only if that newer one did.
    @ObservationIgnored private var latestTask: [String: (n: Int, task: Task<Bool, Never>)] = [:]

    /// How many alerts this Mac has sent, and the number of the latest send of each alert (by its id): a newer one, the
    /// alert's update with a better picture, stops an older one's posts and retries (`superseded`).
    @ObservationIgnored private var sends = 0
    @ObservationIgnored private var latestSend: [String: Int] = [:]

    /// Whether a newer send of the alert [id] than [n] has begun. Then [n]'s posts and retries stop: a first push retried
    /// after its quieter update had gone could reach the iPhone after it, be taken there for a repeat, and put its older
    /// picture back in the update's place (the update itself having been taken for the alert, sound and all).
    private func superseded(_ id: String, _ n: Int?) -> Bool {
        guard let n else { return false }
        return (latestSend[id] ?? n) > n
    }

    /// The code a post that wasn't made has (a newer send of its alert had begun).
    nonisolated private static let dropped = -1

    func sendTest() async {
        guard hasKey else { lastError = "Add the push key first."; return }
        guard !tokens.isEmpty else { lastError = "No iPhone has signed up yet. Open Woodruff on each iPhone once."; return }
        await send(id: "test-\(Int(Date().timeIntervalSince1970))", title: "Woodruff", body: "Alerts from this Mac reach your iPhone.", category: nil, userInfo: [:])
    }

    /// Sends the latest camera event again to every iPhone, as a camera alert: each fetches its picture and clip
    /// (Google keeps a clip for a while; a snapshot only within 30 seconds of the event), and tapping it opens the
    /// camera with the replay. Under its own id, so it shows as a new alert.
    func sendTestCamera() async {
        guard hasKey else { lastError = "Add the push key first."; return }
        guard !tokens.isEmpty else { lastError = "No iPhone has signed up yet. Open Woodruff on each iPhone once."; return }
        guard let e = NestAlerts.lastEvent else {
            lastError = "No camera event yet. Walk past a camera once, then try again."
            return
        }
        await send(id: "nest-test-\(Int(Date().timeIntervalSince1970))", title: "Test: \(e.title)", body: e.body, category: nil,
                   userInfo: ["camera": e.camera, "key": e.key, "event": e.event, "clip": e.clip, "thumb": e.thumb ?? ""])
    }

    /// Apple's limit for an alert push's payload.
    static let pushLimit = 4096

    /// A push's payload as Apple gets it.
    static func payload(id: String, title: String, body: String, category: String?, userInfo: [String: String], sound: Bool,
                        passive: Bool = false) -> [String: Any] {
        // A camera's alerts in one group of their own, as the iPhone's own copies of them are ("nest-" and the camera).
        let camera = userInfo["camera"].flatMap { $0.isEmpty ? nil : "nest-" + $0 }
        var aps: [String: Any] = ["alert": ["title": title, "body": body],
                                  "thread-id": userInfo["tv"] ?? camera ?? id.components(separatedBy: "-").first ?? "woodruff"]
        if sound { aps["sound"] = "default" }
        if passive {
            aps["interruption-level"] = "passive"
        } else if sound, userInfo["camera"] != nil {
            // A camera's alert ("Person seen", "Someone's at the door") comes through Sleep and the other Focuses, as
            // Google Home's do: Time Sensitive, which the iPhone app's entitlement allows. Its quiet updates stay
            // passive, and every other alert (the TVs', the appliances') keeps the usual level.
            aps["interruption-level"] = "time-sensitive"
        }
        if let category { aps["category"] = category }
        // A camera's alert: the iPhone's notification extension fetches its clip or snapshot before it shows, and the
        // app itself is woken for a few seconds (when iOS allows) to keep the event's full picture and its clip for
        // the camera's page (`PushAppDelegate`). Not again for its quiet update (a better picture): the alert's own
        // wake has done that, and every iPhone's app was woken a second time for it.
        if userInfo["camera"] != nil {
            aps["mutable-content"] = 1
            if !passive { aps["content-available"] = 1 }
        }
        var payload: [String: Any] = ["aps": aps]
        for (k, v) in userInfo { payload[k] = v }
        return payload
    }

    /// The payload's bytes. "/" is left as it is (escaped, the picture's base64 grew by a few dozen bytes).
    static func encoded(_ payload: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    }

    /// How many characters of picture a camera's push has room for, with everything else it carries. When a long clip
    /// link (or event id) would leave the picture too little, the push goes without it (`send` leaves it out first,
    /// and the iPhone gets the full picture from this Mac instead).
    static func thumbnailBudget(id: String, title: String, body: String, userInfo: [String: String], sound: Bool,
                                passive: Bool = false, category: String? = nil) -> Int {
        var info = userInfo
        info["thumb"] = ""
        func room() -> Int {
            // With the alert's category, as the push itself has it: measured without, a picture made to fit could
            // leave `send` trimming the event id to get under 4 KB.
            let size = encoded(payload(id: id, title: title, body: body, category: category, userInfo: info, sound: sound,
                                       passive: passive))?.count ?? pushLimit
            return pushLimit - 32 - size
        }
        var r = room()
        if r < 2000, info["clip"] != nil { info["clip"] = nil; r = room() }
        if r < 1500, info["event"] != nil { info["event"] = nil; r = room() }
        return min(max(r, 0), 3000)
    }

    /// [n]: this send's number (`relay`): its posts stop once a newer send of the same alert has begun.
    /// False when it reached no iPhone though it could have: every post failed in a way that may not happen again (no
    /// way to Apple, Apple busy). True when one got there, there was nothing to send to, or Apple turned each down for
    /// good (sent again, it would be turned down again); and when the push key can't be read or the alert can't be made.
    @discardableResult
    private func send(id: String, title: String, body: String, category: String?, userInfo: [String: String], sound: Bool = true,
                      passive: Bool = false, n: Int? = nil) async -> Bool {
        guard let auth = token() else { lastError = "The push key couldn’t be read. Add it again."; return true }
        var payload = Self.payload(id: id, title: title, body: body, category: category, userInfo: userInfo, sound: sound, passive: passive)
        guard var data = Self.encoded(payload) else { return true }
        // Apple takes at most 4 KB. The picture matters most: the clip's long link goes first (the iPhone can only use
        // it with its own camera sign-in), then the event id, the picture's framing, and only then the picture.
        for drop in ["clip", "event", "f", "thumb"] where data.count > Self.pushLimit {
            guard payload[drop] != nil else { continue }
            payload[drop] = nil
            guard let smaller = Self.encoded(payload) else { return true }
            data = smaller
            PushRelay.log.notice("push too big: left out \(drop, privacy: .public), now \(data.count, privacy: .public) bytes")
        }
        var gone: [(device: String, token: String)] = []
        var anySent = false
        var failure: String?
        let kind = userInfo["camera"] != nil ? "camera" : "alert"
        Self.log.notice("push \(id, privacy: .public) (\(kind, privacy: .public)): \(data.count) bytes, picture \(payload["thumb"] != nil ? "in it" : "none", privacy: .public), sound \(sound ? "yes" : "no", privacy: .public)")
        var fixed: [String: (env: String, token: String)] = [:]
        // A push address is hex (it arrives through the synced settings: nothing else goes into the path).
        let targets = tokens.filter { !$0.value.token.isEmpty && $0.value.token.allSatisfy(\.isHexDigit) }
        let message = data
        // Every iPhone at once (one slow or unreachable push never holds up the others' alert).
        let sent = await withTaskGroup(of: Sent.self) { g -> [Sent] in
            for (device, t) in targets {
                g.addTask {
                    var env = t.env == "production" ? "production" : "development"
                    var key = auth
                    let began = Date()
                    // (Each post is made only while no newer send of this alert has begun: `superseded`.)
                    // Five seconds for the first: Apple answers in well under one, and a post down a connection that
                    // had died held the alert the full twenty.
                    var (code, reason) = await self.post(message, token: t, env: env, id: id, auth: key, n: n, timeout: 5)
                    // The signed key ran out, or Apple didn't take it: signed afresh (once, however many iPhones it
                    // turned down) and sent again.
                    if code == 403, reason == "ExpiredProviderToken" || reason == "InvalidProviderToken",
                       let fresh = await self.renewedToken(after: key) {
                        key = fresh
                        (code, reason) = await self.post(message, token: t, env: env, id: id, auth: key, n: n)
                    }
                    // It didn't get to Apple, or Apple was busy: again a second later, then every ten seconds until
                    // a hundred after the first (the same alert: a second copy replaces the first), each down new
                    // connections. That ends inside the two minutes Google waits for the alert's message to be
                    // acknowledged, so it still sounds. (It was tried four times, the last at twenty-six seconds: an
                    // outage longer than that left the alert to Google's own second sending, two minutes on and silent.)
                    var pause: Double = 1
                    while code == 0 || code == 429 || code >= 500, Date().timeIntervalSince(began) + pause + 10 <= 100 {
                        try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
                        (code, reason) = await self.post(message, token: t, env: env, id: id, auth: key, n: n, timeout: 10)
                        pause = 10
                    }
                    var moved = false
                    // An address for the other service (an iPhone that signed up with the wrong one): try that one, and keep it.
                    if reason == "BadDeviceToken" {
                        let other = env == "production" ? "development" : "production"
                        let (c2, r2) = await self.post(message, token: t, env: other, id: id, auth: key, n: n)
                        if c2 == Self.dropped { code = c2; reason = r2 }
                        else if c2 == 200 || r2 != "BadDeviceToken" { code = c2; reason = r2; env = other; moved = true }
                    }
                    return Sent(device: device, name: t.name, token: t.token, env: env, code: code, reason: reason, moved: moved)
                }
            }
            var all: [Sent] = []
            for await r in g { all.append(r) }
            return all
        }
        for r in sent {
            if r.moved { fixed[r.device] = (env: r.env, token: r.token) }
            Self.log.notice("push \(id, privacy: .public) to \(Self.named(r.name, r.device), privacy: .public) (\(r.env, privacy: .public)): \(r.code) \(r.reason, privacy: .public)")
            if r.code == 200 { anySent = true; continue }
            // Left to the newer send of it, which has its own retries: nothing failed.
            if r.code == Self.dropped { continue }
            if r.code == 410 || r.reason == "BadDeviceToken" || r.reason == "Unregistered" { gone.append((device: r.device, token: r.token)) }
            if r.code == 403 { jwt = nil }
            failure = "\(r.name): \(r.code == 0 ? r.reason : Self.explain(r.reason))"
        }
        // (Only the address that was used: one the iPhone has handed over since, in the same place, stays.)
        if !fixed.isEmpty {
            var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
            for (d, e) in fixed where all[d]?.token == e.token { all[d]?.env = e.env }
            tokens = all
            Saved.save(Self.tokensKey, all)
        }
        if !gone.isEmpty {
            var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
            for g in gone where all[g.device]?.token == g.token { all[g.device] = nil }
            tokens = all
            Saved.save(Self.tokensKey, all)
        }
        if anySent { lastSent = Date() }
        lastError = failure
        // A camera alert: the camera widgets of the iPhones that show that camera are reloaded by a push once it has
        // been kept for them.
        if anySent, let camera = userInfo["camera"] { widgetsChanged(camera: camera) }
        // The doorbell rang: its Live Activity on each iPhone that can show one, dated when it rang, once the alert
        // reached one. On its own, not waited for here: whether the alert got there is known now (its message isn't
        // acknowledged to Google until then), and the Live Activity's posts, one iPhone after another, could take it
        // past Google's wait. (With the key as it is now: the alert's posts may have signed it afresh.)
        if anySent, userInfo["ring"] == "1", let camera = userInfo["camera"] {
            let rang = userInfo["h"].flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            Task { await self.startDoorbell(camera: camera, name: body, key: userInfo["key"], rang: rang, thumb: userInfo["thumb"], auth: self.token() ?? auth) }
        }
        let results = sent.map { (code: $0.code, reason: $0.reason) }
        // Every post left to a newer send of this alert (its update with a better picture): it got there if that did.
        if !results.isEmpty, results.allSatisfy({ $0.code == Self.dropped }), let n,
           let newer = latestTask[id], newer.n > n {
            return await newer.task.value
        }
        return Self.reached(results)
    }

    /// Whether a send whose posts came to [results] got as far as it can: one reached an iPhone, there was none to send
    /// to, each was left to a newer send of the alert, or Apple turned each down for good. False only when none got
    /// there and one may yet (it never reached Apple, or Apple was busy): its alert is sent again then.
    nonisolated static func reached(_ results: [(code: Int, reason: String)]) -> Bool {
        if results.isEmpty || results.contains(where: { $0.code == 200 }) { return true }
        return !results.contains { $0.code == 0 || $0.code == 429 || $0.code >= 500 }
    }

    /// An iPhone as the log names it: its name and the start of its id (the family's iPhones are all called "iPhone").
    nonisolated private static func named(_ name: String, _ device: String) -> String {
        "\(name) \(device.prefix(6))"
    }

    /// The push key signed afresh after Apple turned down [failed] (run out, or not taken): once, however many posts it
    /// turned down at the same time (each asking for a new one would be too many renewals for Apple).
    private func renewedToken(after failed: String) -> String? {
        if let j = jwt, j.0 != failed { return j.0 }
        jwt = nil
        return token()
    }

    /// What one iPhone's push came to.
    private struct Sent: Sendable {
        var device: String
        var name: String
        /// The address it went to.
        var token: String
        var env: String
        var code: Int
        var reason: String
        /// Its address worked on the other push service (kept from now on).
        var moved: Bool
    }

    /// Starts the doorbell's Live Activity on every iPhone that gave an address for it (ActivityKit push-to-start).
    /// [thumb]: the ring's small picture (the alert push's): the activity shows the moment it arrives, before the
    /// alert's own picture step on the iPhone is done, and with only the door's last kept picture it showed an earlier
    /// moment, or none.
    /// [rang]: when it rang (Google's time, the alert's "h"; else now): the activity says that time and is seen out a
    /// minute after it. [key]: the ring's alert (its short id): a tap on the activity replays the ring.
    private func startDoorbell(camera: String, name: String, key: String?, rang: Date?, thumb: String?, auth: String) async {
        let now = Date()
        // Dates in ActivityKit's state are seconds since 2001 (Codable's default).
        let at = (rang ?? now).timeIntervalSinceReferenceDate
        var attributes = ["camera": camera, "name": name]
        if let key, !key.isEmpty { attributes["key"] = key }
        var aps: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970),
            "event": "start",
            "attributes-type": "DoorbellAttributes",
            "attributes": attributes,
            "content-state": ["at": at],
            "stale-date": Int(now.timeIntervalSince1970) + 120,
            // Shown as the activity itself (not a second banner), quietly: the alert already rang.
            "alert": ["title": "Someone\u{2019}s at the door", "body": name],
        ]
        guard var data = Self.encoded(["aps": aps]) else { return }
        // The picture too, while the push stays within Apple's 4 KB (without it, the door's last kept picture shows).
        if let thumb, !thumb.isEmpty {
            aps["content-state"] = ["at": at, "thumb": thumb]
            if let bigger = Self.encoded(["aps": aps]), bigger.count <= Self.pushLimit - 32 { data = bigger }
        }
        var gone: [(device: String, start: String)] = []
        for (device, t) in tokens {
            guard let start = t.start, !start.isEmpty, start.allSatisfy(\.isHexDigit) else { continue }
            let (code, reason) = await post(data, token: t, env: t.env == "production" ? "production" : "development",
                                            id: "doorbell", auth: auth, liveActivity: start)
            Self.log.notice("doorbell activity to \(Self.named(t.name, device), privacy: .public): \(code) \(reason, privacy: .public)")
            // An address Apple no longer takes is let go (the iPhone hands over its new one when Woodruff next opens there).
            if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" { gone.append((device: device, start: start)) }
        }
        guard !gone.isEmpty else { return }
        var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        for g in gone where all[g.device]?.start == g.start { all[g.device]?.start = nil }
        tokens = all
        Saved.save(Self.tokensKey, all)
    }

    // MARK: Mac: the iPhones' camera widgets

    /// How long after a camera alert the widgets' push goes: each iPhone's alert add-on has up to 20 seconds, and a
    /// moment more to frame the picture, to keep the event and its picture for the widgets, and the push should find
    /// them there.
    private static let widgetsWait: TimeInterval = 25
    /// The widgets' push waiting to go, when it's due, and the cameras it's for.
    @ObservationIgnored private var widgetsPush: Task<Void, Never>?
    @ObservationIgnored private var widgetsDue: Date?
    @ObservationIgnored private var widgetsCameras: Set<String> = []

    /// A camera alert from [camera] just went to the iPhones: a moment later a WidgetKit push to the camera widgets of
    /// each one that shows that camera has iOS reload them, even with Woodruff closed there (the add-on's own reload
    /// waits once iOS's daily allowance for the widget is used up). Each push reloads all of an iPhone's camera
    /// widgets and uses up their reloads too: so none goes for a camera they don't show, and alerts close together
    /// share one, as Apple asks.
    private func widgetsChanged(camera: String) {
        guard tokens.values.contains(where: { !($0.widgets ?? "").isEmpty && $0.widgetsShow([camera]) }) else { return }
        widgetsCameras.insert(camera)
        // Every alert of a burst is in it, and it goes only once the latest one's add-on is done too.
        widgetsDue = Date().addingTimeInterval(Self.widgetsWait)
        guard widgetsPush == nil else { return }
        widgetsPush = Task { [weak self] in
            while let due = self?.widgetsDue, due > Date() {
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, due.timeIntervalSinceNow) * 1_000_000_000))
            }
            guard let self else { return }
            let cameras = self.widgetsCameras
            self.widgetsPush = nil
            self.widgetsDue = nil
            self.widgetsCameras = []
            await self.pushWidgets(showing: cameras)
        }
    }

    /// The widgets' push to every iPhone whose camera widgets show one of [cameras]. An address Apple no longer takes
    /// is dropped (the iPhone hands over its new one when Woodruff next opens there).
    private func pushWidgets(showing cameras: Set<String>) async {
        guard let auth = token() else { return }
        // Nothing to show: it only says the widgets' content changed.
        let message = Data(#"{"aps":{"content-changed":true}}"#.utf8)
        var gone: [(device: String, widgets: String)] = []
        for (device, t) in tokens {
            guard let widgets = t.widgets, !widgets.isEmpty, widgets.allSatisfy(\.isHexDigit), t.widgetsShow(cameras) else { continue }
            var env = t.env == "production" ? "production" : "development"
            var (code, reason) = await post(message, token: t, env: env, id: "widgets", auth: auth, widgets: widgets)
            // The other push service, as for the alerts (an iPhone that signed up with the wrong one).
            if reason == "BadDeviceToken" {
                let other = env == "production" ? "development" : "production"
                let (c2, r2) = await post(message, token: t, env: other, id: "widgets", auth: auth, widgets: widgets)
                if c2 == 200 || r2 != "BadDeviceToken" { code = c2; reason = r2; env = other }
            }
            Self.log.notice("widgets push to \(Self.named(t.name, device), privacy: .public) (\(env, privacy: .public)): \(code) \(reason, privacy: .public)")
            if code == 410 || reason == "BadDeviceToken" || reason == "Unregistered" { gone.append((device: device, widgets: widgets)) }
        }
        guard !gone.isEmpty else { return }
        var all = Saved.load(Self.tokensKey, as: [String: Token].self) ?? [:]
        for g in gone where all[g.device]?.widgets == g.widgets { all[g.device]?.widgets = nil }
        tokens = all
        Saved.save(Self.tokensKey, all)
    }

    /// One push to one iPhone on one of Apple's two services: the status code and Apple's reason ("OK" when sent;
    /// the error itself when it didn't get there, with code 0). [liveActivity] and [widgets]: that address instead of
    /// the alerts', for the doorbell's Live Activity or the camera widgets. [n]: the alert's send it's part of: not made
    /// (`dropped`) once a newer send of the same alert has begun.
    private func post(_ data: Data, token t: Token, env: String, id: String, auth: String, liveActivity: String? = nil,
                      widgets: String? = nil, n: Int? = nil, timeout: TimeInterval = 20) async -> (Int, String) {
        if superseded(id, n) { return (Self.dropped, "left to a newer send of it") }
        let host = env == "production" ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(liveActivity ?? widgets ?? t.token)") else { return (0, "bad address") }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.httpBody = data
        r.setValue("bearer \(auth)", forHTTPHeaderField: "authorization")
        if liveActivity != nil {
            r.setValue(t.topic + ".push-type.liveactivity", forHTTPHeaderField: "apns-topic")
            r.setValue("liveactivity", forHTTPHeaderField: "apns-push-type")
        } else if widgets != nil {
            // WidgetKit's push: the app's id with WidgetKit's ending, and iOS reloads the widgets that take one.
            r.setValue(t.topic + ".push-type.widgets", forHTTPHeaderField: "apns-topic")
            r.setValue("widgets", forHTTPHeaderField: "apns-push-type")
        } else {
            r.setValue(t.topic, forHTTPHeaderField: "apns-topic")
            r.setValue("alert", forHTTPHeaderField: "apns-push-type")
        }
        r.setValue("10", forHTTPHeaderField: "apns-priority")
        // Same ID as the alert itself: a repeat (from a second Mac, or the iPhone's own) replaces it.
        if liveActivity == nil, widgets == nil { r.setValue(String(id.prefix(64)), forHTTPHeaderField: "apns-collapse-id") }
        // The widgets' push isn't kept for an iPhone that's switched off or out of reach: Apple keeps only one push per
        // app for it, which has to stay the alert (the alert's add-on reloads the widgets when it does arrive). The
        // doorbell's Live Activity is kept two minutes: one that came later would show a ring long over as if it were now.
        let now = Int(Date().timeIntervalSince1970)
        r.setValue(widgets != nil ? "0" : liveActivity != nil ? String(now + 120) : String(now + 3600), forHTTPHeaderField: "apns-expiration")
        do {
            let (d, resp) = try await apple.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 200 { return (200, "OK") }
            return (code, ((try? JSONSerialization.jsonObject(with: d)) as? [String: Any])?["reason"] as? String ?? "\(code)")
        } catch {
            // The next one goes down new connections: tried again on the same ones, it could go down the dead one.
            freshApple()
            #if os(macOS)
            NetworkExhaustion.failed(error)
            #endif
            return (0, error.localizedDescription)
        }
    }

    /// The pushes' own connections to Apple (not the app's shared ones), and when they were made.
    @ObservationIgnored private var apple = URLSession(configuration: .ephemeral)
    @ObservationIgnored private var appleMade = Date()

    /// New connections to Apple for the pushes from now on (what's in flight on the old ones finishes). Once for a
    /// failure, however many iPhones' posts it was.
    private func freshApple() {
        guard Date().timeIntervalSince(appleMade) > 2 else { return }
        apple.finishTasksAndInvalidate()
        apple = URLSession(configuration: .ephemeral)
        appleMade = Date()
    }

    /// "3 s after it happened", "4 min 10 s after it happened".
    static func lateness(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s < 60 ? "\(s) s after it happened" : "\(s / 60) min \(s % 60) s after it happened"
    }

    static func explain(_ reason: String) -> String {
        switch reason {
        case "InvalidProviderToken": return "Apple didn’t accept the push key. Check the Key ID matches the key."
        case "BadDeviceToken", "Unregistered": return "that iPhone’s address changed; it signs up again when Woodruff opens."
        case "TopicDisallowed", "BadTopic", "DeviceTokenNotForTopic": return "the key isn’t for this app’s team."
        case "TooManyProviderTokenUpdates": return "too many key refreshes; it settles on its own."
        default: return reason
        }
    }

    /// The signed key for Apple (ES256), made at most every 50 minutes as Apple asks.
    private func token() -> String? {
        if let j = jwt, j.1.timeIntervalSinceNow > -50 * 60 { return j.0 }
        guard let pem = Keychain.get("apns.key"), let key = try? P256.Signing.PrivateKey(pemRepresentation: pem), !keyID.isEmpty else { return nil }
        func b64(_ d: Data) -> String {
            d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        let team = Keychain.get("apns.team").flatMap { $0.isEmpty ? nil : $0 } ?? "D8D94SXAG6"
        let header = b64(Data(#"{"alg":"ES256","kid":"\#(keyID)"}"#.utf8))
        let claims = b64(Data(#"{"iss":"\#(team)","iat":\#(Int(Date().timeIntervalSince1970))}"#.utf8))
        let input = header + "." + claims
        guard let sig = try? key.signature(for: Data(input.utf8)) else { return nil }
        let t = input + "." + b64(sig.rawRepresentation)
        jwt = (t, Date())
        return t
    }

    /// Saves the push key (the .p8 file's text) and its Key ID; checks it's a usable key first.
    func saveKey(pem: String, keyID: String, team: String) -> Bool {
        let id = keyID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let p = pem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (try? P256.Signing.PrivateKey(pemRepresentation: p)) != nil else { lastError = "That isn’t a push key (.p8) file."; return false }
        guard id.count == 10 else { lastError = "The Key ID is the 10 letters and numbers shown next to the key."; return false }
        Keychain.set(p, for: "apns.key")
        Keychain.set(id, for: "apns.keyid")
        let tm = team.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        Keychain.set(tm.isEmpty ? nil : tm, for: "apns.team")
        jwt = nil
        keyChanges += 1
        lastError = nil
        advertise()
        return true
    }

    func removeKey() {
        Keychain.set(nil, for: "apns.key"); Keychain.set(nil, for: "apns.keyid"); Keychain.set(nil, for: "apns.team")
        jwt = nil
        keyChanges += 1
        advertise()
    }

    // MARK: Mac: which one sends

    /// The proof a Mac puts in its advertisement: made with the family key over its id and the time (in 5-minute
    /// steps), so a device on the Wi‑Fi without the family code can't pose as a Mac that sends and stop the alerts.
    static func proof(_ id: String, window: Int, key: SymmetricKey) -> String {
        FamilyCode.tag("woodruff-relay|\(id)|\(window)", key)
    }

    static func window(_ date: Date = Date()) -> Int { Int(date.timeIntervalSince1970 / 300) }

    /// A follower's word that it is one, made the same way (so nothing on the Wi‑Fi can make the Mac Studio out to be
    /// a follower, and have another Mac send beside it).
    static func followerProof(_ id: String, window: Int, key: SymmetricKey) -> String {
        FamilyCode.tag("woodruff-relay-follower|\(id)|\(window)", key)
    }

    /// A follower's word that it sends in the Mac Studio's place now, made the same way (so nothing on the Wi‑Fi can
    /// make a Mac out to have the job, and have the others leave it there).
    static func standingProof(_ id: String, window: Int, key: SymmetricKey) -> String {
        FamilyCode.tag("woodruff-relay-standing|\(id)|\(window)", key)
    }

    /// This Mac's advertisement, with its proof (none without the family code: then no other Mac counts it), a
    /// follower's word that it is one and, when [standing], that it sends in the Mac Studio's place now. And
    /// something new every time ("t", the time): the others count this Mac only while that keeps changing (`recount`).
    private static func advertisement(standing: Bool) -> NWListener.Service {
        var txt = NWTXTRecord()
        if let key = FamilyCode.savedKey() {
            txt["a"] = proof(DeviceID.value, window: window(), key: key)
            #if os(macOS)
            if updaterRole() == "follower" {
                txt["f"] = followerProof(DeviceID.value, window: window(), key: key)
                if standing { txt["s"] = standingProof(DeviceID.value, window: window(), key: key) }
            }
            #endif
        }
        txt["t"] = String(Int(Date().timeIntervalSince1970))
        return NWListener.Service(name: DeviceID.value, type: service, txtRecord: txt)
    }

    /// Only the other Macs whose proof checks out (this window, or the one either side for clocks a little apart)
    /// count as sending. Without the family code here, none can be checked: this Mac sends (the iPhone shows a repeat
    /// once).
    private func recount() {
        var ok: [String] = []
        var others: [String] = [], mayBeHub = false
        var have: [String] = [], older: [String] = []
        if let key = FamilyCode.savedKey() {
            let w = Self.window()
            let now = Date()
            for (name, proof) in heard where name != DeviceID.value && !proof.isEmpty {
                guard (w - 1...w + 1).contains(where: { Self.proof(name, window: $0, key: key) == proof }) else { continue }
                ok.append(name)
                // As the Mac Studio, a follower or the Mac that has the job, it counts only while what it says anew at
                // every renewal has changed lately: one that dropped off the network without a word stays listed, and
                // its proof checks out, for minutes more. A Mac on a build from before that says nothing, and counts
                // as it always did.
                let says = !(heardFresh[name] ?? "").isEmpty
                if says, now.timeIntervalSince(freshChanged[name] ?? .distantPast) >= PushStandIn.fresh { continue }
                let f = heardFollower[name] ?? ""
                if !f.isEmpty, (w - 1...w + 1).contains(where: { Self.followerProof(name, window: $0, key: key) == f }) {
                    others.append(name)
                    let s = heardStanding[name] ?? ""
                    if !says {
                        older.append(name)
                    } else if !s.isEmpty, (w - 1...w + 1).contains(where: { Self.standingProof(name, window: $0, key: key) == s }) {
                        have.append(name)
                    }
                } else {
                    mayBeHub = true
                }
            }
        }
        ok.sort()
        if ok != otherRelays { otherRelays = ok }
        #if os(macOS)
        followers = others.sorted()
        standers = have.sorted()
        quiet = older.sorted()
        hubHeard = mayBeHub
        if mayBeHub {
            hubLast = Date()
            outageTold = false
            // Heard again: this Mac stops sending for it at once (a look going on sees it too).
            if standingIn, !looking { Task { await self.lookForHub() } }
        }
        #endif
        keepAwake()
    }

    #if os(macOS)
    // MARK: Mac: sending in the Mac Studio's place

    /// A follower looks every half minute for the Mac Studio, and sends in its place while it can't be found from
    /// home (`PushStandIn` has the rule and why).
    private func watchForHub() {
        guard standIn == nil else { return }
        standIn = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                await self?.lookForHub()
            }
        }
    }

    private func lookForHub() async {
        // One look at a time: the Mac Studio heard again asks for one at once, perhaps while another is going on.
        guard !looking else { return }
        looking = true
        defer { looking = false }
        let now = Date()
        // This Mac slept, or the app was held up: what it last knew of the Mac Studio is old, not the Mac Studio gone.
        // (A Mac that has the job keeps what it knew: this Mac asleep isn't the Mac Studio back either.)
        if now.timeIntervalSince(lastLook) > 90, !standingIn { hubLast = now }
        lastLook = now
        let role = Self.updaterRole()
        let ready = hasKey && sendsFromHere
        guard role == "follower", ready else {
            if standingIn { await setStandingIn(.stopped, why: "this Mac no longer sends") }
            return
        }
        // A Mac Studio that has said nothing new for a while stops counting as heard here.
        recount()
        // Heard on the network, or reached at its address, at this look: that alone is the Mac Studio back.
        var back = hubHeard
        if !back, await Self.hubAnswers() { back = true }
        if hubHeard { back = true }
        if back {
            hubLast = Date()
            outageTold = false
        }
        var seen = PushStandIn.Seen(role: role, ready: ready, atHome: false, hubLast: hubLast, hubHeard: hubHeard,
                                    followers: followers, id: DeviceID.value, standing: standingIn, standers: standers,
                                    quiet: quiet, onBattery: Self.onBattery(),
                                    deaf: PushStandIn.deaf(since: deafSince, now: Date()))
        // This Mac is plainly on another network: it has an address, and the family's TVs aren't on that network.
        var elsewhere = false
        if !back, standingIn || PushStandIn.nearlyDue(seen, now: Date()) {
            let shown = await Self.atHome()
            // (With no address at all, the Wi‑Fi isn't back yet after waking: that says nothing.)
            elsewhere = !shown && !Fleet.shared.atHome && !LANScan.recentPrefixes().isEmpty
            if shown || !standingIn { misses = 0 } else { misses += 1 }
            seen.atHome = PushStandIn.countsAsHome(atHome: shown, standing: standingIn, misses: misses, elsewhere: elsewhere)
            // (What was heard while it asked counts too.)
            if hubHeard { back = true }
            seen.hubLast = hubLast
            seen.hubHeard = hubHeard
            seen.followers = followers
            seen.standers = standers
            seen.quiet = quiet
            seen.deaf = PushStandIn.deaf(since: deafSince, now: Date())
        }
        let on = PushStandIn.standsIn(seen, now: Date())
        if on != standingIn {
            if on {
                await setStandingIn(.started(told: outageTold),
                                    why: "the Mac Studio hasn’t been heard or reached from home for \(Int(Date().timeIntervalSince(hubLast))) s")
            } else if back {
                await setStandingIn(.hubBack, why: "the Mac Studio is back")
            } else if elsewhere {
                // (A MacBook that had the job when its lid was closed, opened somewhere else.)
                await setStandingIn(.away, why: "this Mac is on another network")
            } else if !seen.atHome {
                await setStandingIn(.stopped, why: "this Mac can’t show it’s at home")
            } else if (seen.standers + seen.quiet).contains(where: { $0 < seen.id }) {
                await setStandingIn(.anotherMac, why: "another Mac sends for it")
            } else {
                await setStandingIn(.stopped, why: "the Mac Studio was heard a moment ago, or the clock was set back")
            }
        }
        await noteRouter()
    }

    /// The Mac Studio's own address answers (its camera share: the app is open there). Its home address is tried only
    /// on the home network (`CameraShareHosts`).
    private nonisolated static func hubAnswers() async -> Bool {
        for host in CameraShareHosts.usable() {
            if case .answers = await NetProbe.check(host: host, port: CameraShareKey.port, timeout: 2) { return true }
        }
        return false
    }

    /// At home: on the network the family's TVs are on, and behind a router this Mac noted while it heard the Mac
    /// Studio there (`noteRouter`), or with one of the TVs answering. (With a TV's answer alone, no Mac was at home on
    /// a night when every TV was off.)
    private static func atHome() async -> Bool {
        guard Fleet.shared.atHome else { return false }
        let known = UserDefaults.standard.stringArray(forKey: routersKey) ?? []
        if !known.isEmpty {
            let behind = await router()
            if HomeNetwork.isHome(known, behind) { return true }
        }
        for hub in Fleet.shared.hubs {
            guard let host = hub.connection.base.host, CameraShareHosts.isPrivate(host) else { continue }
            if case .answers = await NetProbe.check(host: host, port: UInt16(hub.connection.base.port ?? 8090), timeout: 2) { return true }
        }
        return false
    }

    /// While this Mac hears the Mac Studio on the Wi‑Fi (with its proof: that only happens at home; reaching it at
    /// its address works from away too), it notes the router it's behind, every ten minutes at most. Behind one of
    /// the last few noted, it's at home.
    private func noteRouter() async {
        guard hubHeard, Fleet.shared.atHome, Date().timeIntervalSince(routerNoted) >= 600 else { return }
        routerNoted = Date()
        guard let behind = await Self.router(), hubHeard else { return }
        let known = UserDefaults.standard.stringArray(forKey: Self.routersKey) ?? []
        let kept = HomeNetwork.learned(known, behind)
        guard kept != known else { return }
        UserDefaults.standard.set(kept, forKey: Self.routersKey)
        Self.log.notice("sending in the Mac Studio’s place: noted the router this Mac is behind at home")
    }

    /// The hardware address of the router this Mac is behind now (`HomeNetwork` reads it from what macOS's `route`
    /// and `arp` print); nil when it can't be told (no network, or a VPN has the way out).
    private nonisolated static func router() async -> String? {
        guard let route = await printed(by: "/sbin/route", ["-n", "get", "default"]),
              let gateway = HomeNetwork.gateway(route: route),
              let arp = await printed(by: "/usr/sbin/arp", ["-n", gateway]) else { return nil }
        return HomeNetwork.hardware(arp: arp)
    }

    /// What a command prints, run and read off the main thread; nil when it can't be run, fails, or hasn't ended
    /// after [limit] seconds (it's ended then: nothing waits on it for ever).
    private nonisolated static func printed(by path: String, _ arguments: [String], limit: Double = 2) async -> String? {
        await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = arguments
                let out = Pipe()
                p.standardInput = FileHandle.nullDevice
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch {
                    c.resume(returning: nil)
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit) { if p.isRunning { p.terminate() } }
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                c.resume(returning: p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
        }
    }

    /// A MacBook off its charger (a Mac with no battery never is): a desktop takes the job first.
    private nonisolated static func onBattery() -> Bool {
        // (When macOS can't say, it isn't taken for a MacBook on its battery.)
        let sources: Unmanaged<CFTypeRef>? = IOPSCopyPowerSourcesInfo()
        guard let info = sources?.takeRetainedValue() else { return false }
        let providing: Unmanaged<CFString>? = IOPSGetProvidingPowerSourceType(info)
        guard let source = providing?.takeUnretainedValue() else { return false }
        // (kIOPMBatteryPowerKey.)
        return (source as String) == "Battery Power"
    }

    /// Starts or stops sending in the Mac Studio's place, and says so: in the log, in the family's log, and to the
    /// iPhones (they'd otherwise hear nothing of a Mac Studio that's off until something was missed). What the
    /// iPhones are told goes by [change] (`PushStandIn.notice`): the Mac Studio is back only when it was heard or
    /// reached, and a Mac that leaves the job to another, or finds itself away from home, says nothing.
    private func setStandingIn(_ change: PushStandIn.Change, why: String) async {
        var on = false
        if case .started = change { on = true }
        guard on != standingIn else { return }
        let name = Host.current().localizedName ?? "This Mac"
        if on {
            standingIn = true
            misses = 0
        }
        Self.log.notice("sending in the Mac Studio’s place: \(on ? "started" : "stopped", privacy: .public) (\(why, privacy: .public))")
        Diagnostics.shared.noteAlert("\(name) \(on ? "began sending the family’s alerts in the Mac Studio’s place" : "stopped sending in the Mac Studio’s place"): \(why)")
        var told: Task<Bool, Never>?
        if let notice = PushStandIn.notice(change, name: name) {
            let c = UNMutableNotificationContent()
            c.title = notice.title
            c.body = notice.body
            if notice.sound { c.sound = .default }
            if notice.passive { c.interruptionLevel = .passive }
            // (Stopping: its last word goes out while it still sends.)
            told = Notifier.deliver(c, id: "mac-studio-away")
            if on, notice.sound { outageTold = true }
        }
        if !on {
            _ = await told?.value
            standingIn = false
        }
        keepAwake()
        // Every camera kept live while it sends, as the Mac Studio keeps them; let go again after.
        CameraStreams.shared.keepWarm(on || Fleet.shared.isActive)
        // The other Macs hear that it has the job, or has left it.
        advertise()
    }
    #endif

    /// The Mac that sends stays awake (its screen can still sleep); any other may sleep as usual.
    private func keepAwake() {
        #if os(macOS)
        if isSender, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled], reason: "Sending the family's alerts to the iPhones")
        } else if !isSender, let a = awake {
            ProcessInfo.processInfo.endActivity(a)
            awake = nil
        }
        #endif
    }

    /// Macs ready to send say so on the Wi‑Fi, so only one of them does.
    private func advertise() {
        #if os(macOS)
        defer { keepAwake() }
        let want = hasKey && sendsFromHere
        if !want { listener?.cancel(); listener = nil; return }
        // Already saying so: the proof is renewed.
        if let l = listener { l.service = Self.advertisement(standing: standingIn); return }
        guard let l = try? NWListener(using: .tcp) else { return }
        l.service = Self.advertisement(standing: standingIn)
        l.newConnectionHandler = { $0.cancel() }
        l.stateUpdateHandler = { [weak self, weak l] s in
            guard case .failed = s else { return }
            // Let go of the one that failed (left as it was, it kept itself for good).
            l?.cancel()
            Task { @MainActor in self?.listener = nil; try? await Task.sleep(nanoseconds: 5_000_000_000); self?.advertise() }
        }
        l.start(queue: .main)
        listener = l
        #endif
    }

    private func browse() {
        // One search at a time: start() runs each time the main window opens.
        browser?.cancel(); browser = nil
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [String: String] = [:], said: [String: String] = [:]
            var has: [String: String] = [:], fresh: [String: String] = [:]
            for r in results {
                guard case let .service(name, _, _, _) = r.endpoint else { continue }
                var proof = "", follower = "", standing = "", word = ""
                if case let .bonjour(txt) = r.metadata {
                    proof = txt["a"] ?? ""; follower = txt["f"] ?? ""
                    standing = txt["s"] ?? ""; word = txt["t"] ?? ""
                }
                found[name] = proof
                said[name] = follower
                has[name] = standing
                fresh[name] = word
            }
            Task { @MainActor in
                guard let self else { return }
                self.browseRetry = 5
                // (The search shows something again: the others can be heard.)
                self.deafSince = nil
                self.heard = found
                self.heardFollower = said
                self.heardStanding = has
                self.heardFresh = fresh
                // A Mac first heard, or saying something new: it's there now.
                for (name, word) in fresh where !word.isEmpty && self.freshSaid[name] != word {
                    self.freshSaid[name] = word
                    self.freshChanged[name] = Date()
                }
                self.recount()
            }
        }
        b.stateUpdateHandler = { [weak self, weak b] s in
            guard case .failed = s else { return }
            Task { @MainActor in
                // Only the search running now (not one already replaced), and again after a pause, not in a spin.
                guard let self, let b, self.browser === b else { return }
                b.cancel()
                self.browser = nil
                self.heard = [:]
                self.heardFollower = [:]
                self.heardStanding = [:]
                self.heardFresh = [:]
                self.otherRelays = []
                // Nothing can be heard until the search shows something again, a Mac that has the job neither: this
                // Mac doesn't take it meanwhile (`PushStandIn.deaf`; from the first failure of several running).
                self.deafSince = self.deafSince ?? Date()
                // (Nothing is heard now, the Mac Studio neither: not left as it was until the next renewal.)
                self.recount()
                let wait = self.browseRetry
                self.browseRetry = min(wait * 2, 300)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                if self.browser == nil { self.browse() }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// After the Mac wakes or the network changes, look again.
    func wake() {
        #if os(macOS)
        browseRetry = 5
        browse()
        advertise()
        #endif
    }

    #if os(macOS)
    /// The Mac woke from sleep: once the Wi‑Fi is back, look and say so again.
    private func wokeUp() {
        // (Asleep, this Mac heard nothing of the Mac Studio: that isn't the Mac Studio gone. Nor is it the Mac Studio
        // back: a Mac that has the job keeps what it knew.)
        if !standingIn { hubLast = Date() }
        lastLook = Date()
        Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            wake()
        }
    }
    #endif
}

#if os(iOS) || os(tvOS)
/// Receives the iPhone's push address from iOS.
final class PushAppDelegate: NSObject, UIApplicationDelegate {
    #if os(iOS)
    /// Every launch signs up for pushes, also one iOS makes in the background (to look for camera alerts, to refresh the
    /// widgets), where the app's own launch steps never run. An iPhone moved to the other push service (the Mac Studio's
    /// build installed over TestFlight's, or the other way round) has a new address, and until the Macs have it its
    /// alerts and widget pushes stop. Signing up again with the same address changes nothing (`didRegister`).
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        MainActor.assumeIsolated { if !Demo.isOn { PushRelay.shared.start() } }
        return true
    }
    #endif

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        MainActor.assumeIsolated { PushRelay.shared.didRegister(deviceToken) }
    }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        MainActor.assumeIsolated { PushRelay.shared.didFail(error) }
    }

    #if os(iOS)
    /// A camera's alert also wakes the app for a few seconds, in the background or in front: the event's full picture
    /// and its clip are fetched from the Mac Studio and kept on this device, so the camera's page has its last events
    /// as videos without having been opened first, and when the Mac Studio can't be asked. (They were fetched only
    /// while the camera's page was open with the Mac Studio answering.) Never longer than twenty-four seconds: iOS
    /// allows about thirty.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard let camera = userInfo["camera"] as? String, !camera.isEmpty,
              let key = userInfo["key"] as? String, !key.isEmpty else {
            completionHandler(.noData)
            return
        }
        let done = WakeDone(completionHandler)
        let focus = CameraEventMedia.focus(userInfo["f"] as? String)
        let work = Task {
            // The alert's own picture too, when it went out with only the push's small one.
            async let sharp: Void = AlertSharpen.run(key: key, focus: focus)
            let kept = await CameraHistoryStore.keepArriving(camera: camera, key: key)
            await sharp
            // The alert's line in the family's log (its notification step noted it here for the app).
            await MainActor.run { Diagnostics.shared.takeExtensionAlerts() }
            done.call(kept ? .newData : .noData)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 24) {
            work.cancel()
            done.call(.noData)
        }
    }

    /// Downloads (Settings → Watch → Downloads) go on with the app closed: iOS opens it in the background as one
    /// finishes or stops, for it to be kept and the next one started (the rest waited until the app was next opened).
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        MainActor.assumeIsolated { DriveDownloads.shared.backgroundEvents(identifier, completionHandler) }
    }
    #endif
}

#if os(iOS)
/// An alert that went out with only the push's small picture (this iPhone had no network yet when its notification
/// step asked the Mac Studio, or the Mac was slow to answer) gets the Mac's close-up, or its whole picture, when that
/// can be had in the seconds after: in the alert's place, quietly, and only while the alert is still in the list (one
/// opened or cleared doesn't come back). It stayed a picture 280 pixels across for good.
enum AlertSharpen {
    static func run(key: String, focus: CGRect?) async {
        // The step first: it says what its alert went out with (it has three seconds, seven for an update). Before
        // that the alert isn't in the list, and its own delivery would land second with the small picture.
        let began = Date(), noted = Date().addingTimeInterval(9)
        var small: Bool?
        while Date() < noted, !Task.isCancelled {
            small = CameraEventMedia.alertWentSmall(key)
            if small != nil { break }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard small == true else { return }
        let deadline = Date().addingTimeInterval(12)
        var file = await CameraEventMedia.fromMac(key: key, deadline: deadline, close: true)?.file
        var what = "the Mac’s close-up"
        if file == nil, !Task.isCancelled, let whole = await CameraEventMedia.fromMac(key: key, deadline: deadline)?.file {
            file = whole
            what = "the Mac’s full picture"
            if let focus, let cut = await CameraEventMedia.closeUp(whole, focus: focus) { file = cut; what += ", close on its subject" }
        }
        guard let file, !Task.isCancelled else { return }
        let center = UNUserNotificationCenter.current()
        let id = "nest-" + key
        // (Not one a later push has since given a full picture.)
        guard let shown = await center.deliveredNotifications().first(where: { $0.request.identifier == id }),
              CameraEventMedia.alertWentSmall(key) == true,
              let c = shown.request.content.mutableCopy() as? UNMutableNotificationContent,
              let a = CameraEventMedia.attachment(file) else { return }
        c.attachments = [a]
        c.sound = nil
        c.interruptionLevel = .passive
        guard (try? await center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))) != nil else { return }
        CameraEventMedia.noteAlertPicture(key, small: false)
        CameraEventMedia.noteAlertLine("\(c.body): the alert’s small picture replaced by \(what) " + String(format: "%.1f s after it arrived", Date().timeIntervalSince(began)))
    }
}

/// iOS is told once that a background wake's work is over, whichever of the work and its time limit ends first.
private final class WakeDone: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UIBackgroundFetchResult) -> Void)?

    init(_ handler: @escaping (UIBackgroundFetchResult) -> Void) { self.handler = handler }

    func call(_ result: UIBackgroundFetchResult) {
        lock.lock()
        let h = handler
        handler = nil
        lock.unlock()
        guard let h else { return }
        DispatchQueue.main.async { h(result) }
    }
}
#endif
#endif

/// Settings → Notifications (→ Instant iPhone Alerts on the Mac): instant alerts on the iPhones.
struct PushSettingsSection: View {
    private let push = PushRelay.shared
    #if os(macOS)
    @State private var importing = false
    @State private var keyText = ""
    @State private var keyID = ""
    @State private var team = "D8D94SXAG6"
    @State private var testing = false
    @State private var testingCamera = false
    @State private var confirmRemove = false
    #endif

    var body: some View {
        Section {
            #if os(iOS) || os(tvOS)
            LabeledContent("This iPhone", value: push.registered || push.tokens[DeviceID.value] != nil ? "Signed Up" : "Not Yet")
            LabeledContent("Sent From", value: push.hasKey ? "Your Macs" : "Not Set Up")
            if let e = push.lastError { Text(e).font(.caption).foregroundStyle(Palette.attention) }
            #else
            if push.hasKey {
                LabeledContent("Push Key", value: push.keyID)
                LabeledContent("iPhones", value: push.tokens.isEmpty ? "None Yet" : push.tokens.values.map(\.name).sorted().joined(separator: ", "))
                Toggle("Send from This Mac", isOn: Binding(get: { push.sendsFromHere }, set: { push.sendsFromHere = $0 }))
                LabeledContent("This Mac", value: push.isSender ? (push.standingIn ? "Sending for the Mac Studio" : "Sending")
                               : (push.sendsFromHere ? "Standing By (another Mac sends)" : "Off"))
                if let t = push.lastSent { LabeledContent("Last Sent", value: t.formatted(date: .omitted, time: .shortened)) }
                Button(testing ? "Sending…" : "Send Test Alert") {
                    testing = true
                    Task { await push.sendTest(); testing = false }
                }
                .disabled(testing)
                if let e = NestAlerts.lastEvent {
                    LabeledContent("Last Camera Event", value: "\(e.title), \(e.body), \(e.at.formatted(date: .omitted, time: .shortened))")
                    // How late Google delivered it to this Mac: the alert can't go out before it arrives.
                    if let h = e.happened {
                        LabeledContent("Reached This Mac", value: PushRelay.lateness(e.at.timeIntervalSince(h)))
                    }
                }
                Button(testingCamera ? "Sending…" : "Send Test Camera Alert") {
                    testingCamera = true
                    Task { await push.sendTestCamera(); testingCamera = false }
                }
                .disabled(testingCamera || NestAlerts.lastEvent == nil)
                // It goes from every Mac (the key syncs): asked first.
                Button("Remove Push Key", role: .destructive) { confirmRemove = true }
                    .confirmationDialog("Remove the push key from every Mac?", isPresented: $confirmRemove) {
                        Button("Remove Push Key", role: .destructive) { push.removeKey() }
                    } message: { Text("iPhones stop getting alerts while Woodruff is closed until it’s added again.") }
            } else {
                Button("Choose .p8 Key File…") { importing = true }
                if !keyText.isEmpty { Text("Key file loaded.").font(.caption).foregroundStyle(.secondary) }
                TextField("Key ID (10 characters)", text: $keyID)
                TextField("Team ID", text: $team)
                Button("Save Push Key") { if push.saveKey(pem: keyText, keyID: keyID, team: team) { keyText = "" } }
                    .disabled(keyText.isEmpty || keyID.isEmpty)
            }
            if let e = push.lastError { Text(e).font(.caption).foregroundStyle(Palette.attention) }
            #endif
        } header: {
            Text("Instant iPhone Alerts")
        } footer: {
            #if os(macOS)
            Text("Camera, doorbell, TV, internet and appliance alerts go from this Mac straight to every family iPhone, even when Woodruff is closed there. Make the key once at developer.apple.com → Certificates, IDs & Profiles → Keys → + → Apple Push Notifications service, then download the .p8 file. It syncs to your other Macs.")
            #else
            Text("Your Macs send camera, doorbell, TV, internet and appliance alerts here even when Woodruff is closed. Set it up once on a Mac, in Settings → Notifications → Instant iPhone Alerts.")
            #endif
        }
        #if os(macOS)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .text, .item]) { result in
            guard case let .success(url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            keyText = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            if keyText.isEmpty { push.showError("That file couldn’t be read. Choose the .p8 file you downloaded.") }
            // "AuthKey_ABC123DEFG.p8" carries the Key ID in its name.
            let name = url.deletingPathExtension().lastPathComponent
            if keyID.isEmpty, name.hasPrefix("AuthKey_") { keyID = String(name.dropFirst("AuthKey_".count)) }
        }
        #endif
    }
}
