import SwiftUI
#if canImport(WebKit)
import WebKit
#endif
#if canImport(WidgetKit)
import WidgetKit
#endif
import os
import CryptoKit
#if os(macOS)
import AppKit
import ImageIO
#endif
import WoodruffKit
#if os(iOS) || os(tvOS)
import AVFoundation
#endif
#if os(iOS)
// The system's player, for an event's clip full screen (`ReplayClip`).
import AVKit
#endif

/// Where the cameras are kept between launches (on this device only: never synced).
private let nestCamerasKey = "nestCameras"

/// Google Home / Nest cameras and doorbells, live, through Google's Device Access (the same project and Google
/// app keys the TVs use). This device signs in for itself once; the video plays over WebRTC.
@Observable @MainActor
final class NestCameras {
    static let shared = NestCameras()
    static let sdm = "https://smartdevicemanagement.googleapis.com/v1/"

    struct Camera: Identifiable, Hashable, Codable {
        var id: String          // enterprises/{project}/devices/{id}
        var name: String
        var room: String?
        var doorbell: Bool
        var webRTC: Bool
        /// Google can reach it, by its Connectivity trait (or a Pub/Sub update of it). Cameras without the
        /// trait count as online; a stream refused as offline shows "Offline" on the player instead.
        var online = true
    }

    /// The cameras, starting as they were last found (kept for the next launch while signed in), so Home shows them
    /// at once; Google is asked again straight away.
    private(set) var cameras: [Camera] = NestCameras.saved()
    private(set) var error: String?
    private(set) var busy = false
    /// Signed in (kept in memory; the Keychain is only read when it changes).
    private(set) var connected = Keychain.get("nest.refresh") != nil
    @ObservationIgnored private var refreshing: Task<String, Error>?
    @ObservationIgnored private var poll: Task<Void, Never>?

    private var project: String? { Keychain.get("nest.project") }
    private var clientID: String? { Keychain.get("nest.client") }
    /// The sign-in Google last refused to renew here (`token`): kept, not asked with again.
    @ObservationIgnored private var refusedSignIn: String? {
        didSet { if signInRefused != (refusedSignIn != nil) { signInRefused = refusedSignIn != nil } }
    }
    /// The sign-in was marked refused because its client or secret wasn't here (not by Google): cleared when they come.
    @ObservationIgnored private var refusedForKeys = false
    /// Google refused this device's sign-in: Settings → Cameras offers to connect again (in place, without signing any
    /// device out), and the tiles say "Connect the cameras again."
    private(set) var signInRefused = false
    /// When this device first held the sign-in it has now (signed in here, or arrived from another device), by a short
    /// fingerprint of it (never the sign-in itself): Google ends a test app's sign-ins after seven days.
    private static let signInSeenKey = "nest.signInSeen", signInAtKey = "nest.signInAt"
    /// How long ago that was, nil when it isn't known.
    var signInAge: TimeInterval? {
        let at = UserDefaults.standard.double(forKey: Self.signInAtKey)
        return at > 0 ? Date().timeIntervalSince1970 - at : nil
    }

    /// Notes when the sign-in held now was first seen here (a new one restarts the count).
    private func noteSignIn() {
        guard let r = Keychain.get("nest.refresh") else { return }
        let mark = String(SHA256.hash(data: Data(r.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined())
        let d = UserDefaults.standard
        guard d.string(forKey: Self.signInSeenKey) != mark else { return }
        d.set(mark, forKey: Self.signInSeenKey)
        d.set(Date().timeIntervalSince1970, forKey: Self.signInAtKey)
    }

    /// The Device Access project, Google app and its secret this device last signed in with (kept in the Keychain).
    var keptSignIn: (project: String, client: String, secret: String) {
        (Keychain.get("nest.project") ?? "", Keychain.get("nest.client") ?? "", Keychain.get("nest.secret") ?? "")
    }
    /// When Google last answered a request made with the cameras' sign-in here.
    @ObservationIgnored private var lastWorked: Date?
    /// The cameras' sign-in worked here in the last quarter hour: a removal of it arriving from another device is
    /// then that device's trouble (an old sign-in refused there), not the family signing out (`SettingsSync`).
    var workedLately: Bool { lastWorked.map { Date().timeIntervalSince($0) < 900 } ?? false }
    /// Saved (and sent to the family's devices) when someone disconnects the cameras by hand: only then does a
    /// removal of the sign-in on one device disconnect the others.
    static let signedOutKey = "nest.signedOut"

    /// The cameras kept from last time, if this device is still signed in (never in Demo mode). An Apple TV in the
    /// family shows them with or without a camera sign-in of its own: their pictures come from the Mac Studio
    /// (`CameraShare`), reached with the family's code, not from Google.
    nonisolated private static func saved() -> [Camera] {
        guard !Demo.isOn else { return [] }
        #if os(tvOS)
        guard Keychain.get("nest.refresh") != nil || CameraShareKey.token() != nil else { return [] }
        #else
        guard Keychain.get("nest.refresh") != nil else { return [] }
        #endif
        return Saved.load(nestCamerasKey, as: [Camera].self) ?? []
    }

    /// Keeps the cameras for the next launch.
    private func keep() { Saved.save(nestCamerasKey, cameras) }

    /// The camera list came from another device: shown at once if this one has none yet (Google's list follows).
    func reloadSaved() {
        guard cameras.isEmpty else { return }
        let list = Self.saved()
        if !list.isEmpty { cameras = list }
    }

    func start() {
        let signedIn = Keychain.get("nest.refresh") != nil
        if connected != signedIn { connected = signedIn }
        let alerts = (Keychain.get("nest.scopes") ?? "").contains("pubsub")
        if canAlert != alerts { canAlert = alerts }
        guard connected, !Demo.isOn else { return }
        // A sign-in that came from another device in place of the one Google refused here: tried as it comes.
        // So does the client and secret it lacked, when they come (it wasn't Google that refused it then).
        if let refused = refusedSignIn,
           Keychain.get("nest.refresh") != refused || (refusedForKeys && clientID != nil && Keychain.get("nest.secret") != nil) {
            refusedSignIn = nil
            refusedForKeys = false
        }
        noteSignIn()
        shareSignIn()
        #if os(iOS) || os(tvOS)
        CameraEventMedia.prune()
        #endif
        // Ready before the first camera is opened: the video engine, and a fresh Google sign-in.
        #if !os(tvOS)
        if LivePlayer.nativeEnabled { NativeRTC.prewarm() }
        #endif
        Task { _ = try? await self.token() }
        if poll == nil { startPolling(now: true) } else { Task { await load() } }
    }

    /// The sign-in, where the notification extension can use it to fetch an alert's clip (iPhone and iPad only).
    private func shareSignIn() {
        #if os(iOS) || os(tvOS)
        CameraEventMedia.keepCredentials(clientID: Keychain.get("nest.client"), secret: Keychain.get("nest.secret"),
                                         refresh: Keychain.get("nest.refresh"), access: Keychain.get("nest.access"),
                                         expires: Keychain.get("nest.expires").flatMap(Double.init))
        // And where it can ask the Mac Studio for its picture of an event.
        CameraEventMedia.keepShare(token: CameraShareKey.token(), hosts: UserDefaults.standard.string(forKey: CameraShareKey.hostsKey))
        #endif
    }

    /// Now (or after the first wait), then every five minutes: a camera going offline (or coming back)
    /// shows without a manual refresh.
    private func startPolling(now: Bool) {
        poll?.cancel()
        poll = Task { [weak self] in
            var first = now
            while !Task.isCancelled {
                // Every fifteen minutes while the app isn't in use (alerts come on their own, not from this).
                if !first { await Fleet.pause(inUse: 300, idle: 900) }
                first = false
                guard !Task.isCancelled, let self, self.connected else { break }
                await self.load()
            }
            // Stopped by itself (signed out elsewhere, sign-in revoked): a later start begins it again.
            if !Task.isCancelled { self?.poll = nil }
        }
    }

    /// Google said a camera went offline or came back (a Pub/Sub Connectivity update).
    func setOnline(_ id: String, _ online: Bool) {
        guard let i = cameras.firstIndex(where: { $0.id == id }), cameras[i].online != online else { return }
        cameras[i].online = online
        keep()
        CameraStreams.shared.availability(cameras)
    }

    @ObservationIgnored private var offlineLook: Task<Void, Never>?

    /// Google refused a camera's stream as offline. These cameras have no Connectivity trait (the list calls every one
    /// online), so it's marked offline here, its tile says so, and nothing asks for its stream again until the list is
    /// looked at again, in three minutes (a camera back by then starts by itself). It was asked again every minute,
    /// on every device, for as long as it was off: a camera command each time.
    func streamOffline(_ id: String) {
        setOnline(id, false)
        guard offlineLook == nil else { return }
        offlineLook = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000_000)
            guard let self, !Task.isCancelled else { return }
            self.offlineLook = nil
            await self.load()
        }
    }

    /// Signs in with Google using the TVs' Device Access project and Google app (Client ID from the TV;
    /// the Secret is typed once here, as it was on the TV).
    func signIn(project: String, clientID: String, secret: String) async {
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !project.isEmpty, !clientID.isEmpty, !sec.isEmpty else { error = "Enter the Client Secret first."; return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let code = try await OAuthRelay().signIn { state in
                var c = URLComponents(string: "https://nestservices.google.com/partnerconnections/\(project)/auth")!
                c.queryItems = [
                    URLQueryItem(name: "redirect_uri", value: OAuthRelay.redirect), URLQueryItem(name: "access_type", value: "offline"),
                    URLQueryItem(name: "prompt", value: "consent"), URLQueryItem(name: "client_id", value: clientID),
                    URLQueryItem(name: "response_type", value: "code"),
                    // Pub/Sub too, for doorbell, person and motion alerts (as the TVs do).
                    URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/sdm.service https://www.googleapis.com/auth/pubsub"),
                    URLQueryItem(name: "state", value: state),
                ]
                return c.url!
            }
            let t = try await formPost("https://oauth2.googleapis.com/token", [
                "code": code, "client_id": clientID, "client_secret": sec,
                "redirect_uri": OAuthRelay.redirect, "grant_type": "authorization_code",
            ])
            Keychain.set(project, for: "nest.project")
            Keychain.set(clientID, for: "nest.client")
            Keychain.set(sec, for: "nest.secret")
            store(t)
            await load()
            startPolling(now: false)
        } catch { self.error = error.localizedDescription }
    }

    /// [elsewhere]: the sign-in was removed on another device (the settings sync saying so), not here by hand.
    func signOut(elsewhere: Bool = false) {
        if !elsewhere { UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.signedOutKey) }
        for k in ["nest.refresh", "nest.access", "nest.expires"] { Keychain.set(nil, for: k) }
        #if os(iOS) || os(tvOS)
        CameraEventMedia.forgetCredentials()
        #endif
        #if os(iOS)
        // The widgets' pictures of the cameras, off the main thread (it touches only the shared folder).
        DispatchQueue.global(qos: .utility).async { PhoneWidgetShare.forgetCameras() }
        #endif
        connected = false
        error = nil
        poll?.cancel(); poll = nil
        offlineLook?.cancel(); offlineLook = nil
        cameras = []
        UserDefaults.standard.removeObject(forKey: nestCamerasKey)
        CameraStreams.shared.reset()
    }

    /// Whether this sign-in included Pub/Sub (alerts). Older ones didn't; connecting again adds it.
    private(set) var canAlert = (Keychain.get("nest.scopes") ?? "").contains("pubsub")

    private func store(_ t: [String: Any]) {
        if let sc = t["scope"] as? String { Keychain.set(sc, for: "nest.scopes"); canAlert = sc.contains("pubsub") }
        if t["refresh_token"] is String { connected = true }
        if let a = t["access_token"] as? String { Keychain.set(a, for: "nest.access") }
        if let r = t["refresh_token"] as? String {
            Keychain.set(r, for: "nest.refresh")
            // A new sign-in: the one Google refused is behind it.
            if r != refusedSignIn { refusedSignIn = nil }
        }
        let exp = (t["expires_in"] as? Double) ?? Double((t["expires_in"] as? Int) ?? 3600)
        Keychain.set(String(Date().addingTimeInterval(exp - 120).timeIntervalSince1970), for: "nest.expires")
        noteSignIn()
        shareSignIn()
    }

    func accessToken() async throws -> String { try await token() }

    private func token() async throws -> String {
        if let a = Keychain.get("nest.access"), let e = Keychain.get("nest.expires").flatMap(Double.init), e > Date().timeIntervalSince1970 { return a }
        // One refresh at a time; everyone else waits for it.
        if let r = refreshing { return try await r.value }
        let task = Task<String, Error> { @MainActor in
            defer { self.refreshing = nil }
            guard let r = Keychain.get("nest.refresh"), let id = self.clientID, let sec = Keychain.get("nest.secret") else {
                // Nothing to renew it with: as good as refused (nothing asks again until a sign-in, or the missing
                // keys, come).
                self.refusedSignIn = Keychain.get("nest.refresh") ?? ""
                self.refusedForKeys = true
                throw OAuthRelay.Failure.refused("Connect the cameras again.")
            }
            // The sign-in Google refused a moment ago: not asked again until another one arrives.
            if r == self.refusedSignIn { throw OAuthRelay.Failure.refused("Connect the cameras again.") }
            do {
                let t = try await formPost("https://oauth2.googleapis.com/token", ["refresh_token": r, "client_id": id, "client_secret": sec, "grant_type": "refresh_token"])
                // Disconnected while Google answered (or another sign-in came meanwhile): this renewal is of the sign-in
                // that was here, and isn't written back (it put a removed sign-in back on every device).
                guard Keychain.get("nest.refresh") == r else {
                    guard Keychain.get("nest.refresh") != nil else { throw OAuthRelay.Failure.refused("Connect the cameras again.") }
                    if let a = Keychain.get("nest.access"), let e = Keychain.get("nest.expires").flatMap(Double.init),
                       e > Date().timeIntervalSince1970 { return a }
                    throw Busy()
                }
                self.store(t)
                self.refusedSignIn = nil
            } catch {
                // Google won't renew the sign-in this device holds. It's NOT removed: the family's sign-in travels to
                // every device, so removing it here removed it everywhere, and the one this device holds may only be
                // an old one (another device signed in again, and that hasn't reached this one yet: after an update
                // every device starts afresh, and one with the old sign-in took the cameras away from all of them,
                // minutes after they had been connected again). It's only remembered as refused, so Google isn't
                // asked with it again; a newer one arriving from another device is used as it comes.
                // (Also a Google app it no longer takes: its secret changed, or the app was removed from Google Cloud.)
                let why = error.localizedDescription
                if ["invalid_grant", "expired or revoked", "invalid_client", "unauthorized_client"].contains(where: { why.contains($0) }) {
                    self.refusedSignIn = r
                    self.refusedForKeys = false
                    throw OAuthRelay.Failure.refused("Connect the cameras again.")
                }
                throw error
            }
            return Keychain.get("nest.access") ?? ""
        }
        refreshing = task
        return try await task.value
    }

    private func call(_ method: String, _ path: String, _ body: [String: Any]? = nil, retried: Bool = false) async throws -> [String: Any] {
        guard let url = URL(string: Self.sdm + path) else { throw OAuthRelay.Failure.refused("Google answered oddly.") }
        // A camera command answers in a second or two: one that hangs is given up on sooner, and the player tries again.
        var r = URLRequest(url: url, timeoutInterval: path.hasSuffix(":executeCommand") ? 10 : 20)
        r.httpMethod = method
        let used = try await token()
        r.setValue("Bearer \(used)", forHTTPHeaderField: "Authorization")
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        // One of the ten camera commands Google allows the family a minute: the TVs are told (on a Mac).
        if path.hasSuffix(":executeCommand") { CameraEventMedia.commandSent?() }
        let (d, resp) = try await URLSession.shared.data(for: r)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // How far Google's clock is from this device's (its answer's Date): a stream's expiry is by Google's clock.
        if let text = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Date"), let server = Self.httpDate.date(from: text) {
            clockAhead = server.timeIntervalSinceNow
        }
        let json = (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
        if (200..<300).contains(code) { lastWorked = Date() }
        guard (200..<300).contains(code) else {
            if code == 401 {
                // The sign-in ran out early (Google ended it, or another device's renewal replaced it): renew it once
                // and ask again, rather than showing an error until the next look. (Only the token this request used:
                // one renewed while it was out is left be.)
                if Keychain.get("nest.access") == used { Keychain.set(nil, for: "nest.access") }
                if !retried { return try await call(method, path, body, retried: true) }
            }
            if code == 429 { throw RateLimited() }
            // Google's own hiccups ("Internal error encountered", unavailable): try again, quietly.
            if code >= 500 { throw Busy() }
            let msg = ((json["error"] as? [String: Any])?["message"] as? String) ?? "Google answered \(code)."
            // A stream asked of a camera that's off or off the Wi‑Fi. Google's own words for it are "The camera is not
            // available for streaming." (its list of errors), which none of the others here matched: such a camera
            // said "Reconnecting…" over a spinner for good, never "Offline".
            let lower = msg.lowercased()
            if path.hasSuffix(":executeCommand"), lower.contains("offline") || lower.contains("not online") || lower.contains("unavailable") || lower.contains("not available") || lower.contains("not reachable") || lower.contains("unreachable") {
                throw Offline()
            }
            throw OAuthRelay.Failure.refused(code == 403 ? "Google refused access: \(msg)" : msg)
        }
        return json
    }

    /// A look at Google's camera list already under way: everyone asking meanwhile waits for it (one request, not one
    /// each from the launch, the five-minute look, a synced sign-in and a pull to refresh).
    @ObservationIgnored private var loading: Task<Void, Never>?

    func load() async {
        if let l = loading { await l.value; return }
        let t = Task { await self.loadOnce() }
        loading = t
        await t.value
        loading = nil
    }

    private func loadOnce() async {
        // Sign-ins can arrive from another device (settings sync): look again.
        let signedIn = Keychain.get("nest.refresh") != nil
        if connected != signedIn { connected = signedIn }
        let alerts = (Keychain.get("nest.scopes") ?? "").contains("pubsub")
        if canAlert != alerts { canAlert = alerts }
        guard let project, connected else { return }
        do {
            let devices = (try await call("GET", "enterprises/\(project)/devices"))["devices"] as? [[String: Any]] ?? []
            let found: [Camera] = devices.compactMap { d in
                guard let name = d["name"] as? String, let traits = d["traits"] as? [String: Any],
                      let live = traits["sdm.devices.traits.CameraLiveStream"] as? [String: Any] else { return nil }
                let type = d["type"] as? String ?? ""
                let room = ((d["parentRelations"] as? [[String: Any]])?.first?["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let custom = ((traits["sdm.devices.traits.Info"] as? [String: Any])?["customName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let doorbell = type.hasSuffix("DOORBELL")
                let label = custom ?? room.map { "\($0) \(doorbell ? "Doorbell" : "Camera")" } ?? (doorbell ? "Doorbell" : "Camera")
                let webRTC = (live["supportedProtocols"] as? [String] ?? []).contains("WEB_RTC")
                var cam = Camera(id: name, name: label, room: room, doorbell: doorbell, webRTC: webRTC)
                if let status = (traits["sdm.devices.traits.Connectivity"] as? [String: Any])?["status"] as? String {
                    cam.online = status.uppercased() != "OFFLINE"
                }
                return cam
            }
            .sorted { ($0.doorbell ? 0 : 1, $0.name) < ($1.doorbell ? 0 : 1, $1.name) }
            // Signed out while Google answered: nothing comes back.
            guard connected else { return }
            // The cameras that make no event snapshots aren't asked for them (`keepNoSnapshots`): the ones Google
            // lists without them, and every one that streams over WebRTC. (Google still lists snapshots for the
            // family's six, moved over from the Nest app, and refuses every one asked for: the list stayed empty, and
            // each alert went on spending camera commands on them, on every device.)
            let unlisted = devices.compactMap { d -> String? in
                guard let name = d["name"] as? String, let traits = d["traits"] as? [String: Any],
                      traits["sdm.devices.traits.CameraLiveStream"] != nil,
                      traits["sdm.devices.traits.CameraEventImage"] == nil else { return nil }
                return name
            }
            CameraEventMedia.keepNoSnapshots(Array(Set(unlisted + found.filter { $0.webRTC }.map { $0.id })).sorted())
            // Only a real change reaches Home (and is kept for the next launch); most looks find the same cameras.
            if found != cameras {
                cameras = found
                keep()
            }
            CameraStreams.shared.availability(cameras)
            if error != nil { error = nil }
        } catch let e as OAuthRelay.Failure {
            // Only Google's own words (a sign-in to connect again, access refused) are worth showing.
            self.error = e.localizedDescription
        } catch {
            // Google busy, too many asks, no network: the next look tries again, and nothing needs anyone's attention.
            Logger(subsystem: "com.woodruff.family", category: "camera").notice("camera list not read (\(error.localizedDescription, privacy: .public))")
        }
    }

    // MARK: Live

    struct RateLimited: Error {}
    struct Busy: Error {}
    struct Offline: Error {}

    /// Google allows only so many camera commands a minute. Commands wait their turn: a few seconds apart
    /// overall, longer for the same camera, and a refusal just means waiting longer and trying again,
    /// never an error on screen.
    private var nextAny = Date.distantPast
    private var nextFor: [String: Date] = [:]
    private var backoff: [String: Double] = [:]
    /// Google's own wait for a camera: after it refused a command (too many), or a hiccup of its own. It holds every
    /// command for that camera, the open one's too (`nextFor` is only the gap that spaces the others out).
    @ObservationIgnored private var holdFor: [String: Date] = [:]
    /// Renewals of live streams waiting their turn: new starts for tiles wait behind them.
    @ObservationIgnored private var urgent = 0
    /// When this device sent each of its commands of the last minute (`perMinute`).
    @ObservationIgnored private var sentAt: [Date] = []
    /// After Google refused one (too many), nothing more is sent until then, for any camera: the family's minute is
    /// used up, and a command sent before it frees is refused too (and counted).
    @ObservationIgnored private var refusedUntil = Date.distantPast
    /// Google refused the last one: one command at a time goes (every `afterRefusal` s), until one is let through.
    @ObservationIgnored private var probing = false

    /// Google allows the family ten camera commands a minute, all its devices together. This one sends at most eight
    /// in any minute (the Mac Studio keeps six cameras live; an iPhone opening one needs a command or two), the last two
    /// of them only for a live stream's renewal or the camera that's open. Past that a command waits for the minute to
    /// free up, rather than being refused: renewals refused, and tried again every two seconds, kept the family's
    /// minute used up until every camera's stream ran out.
    static let perMinute = 8
    /// The last of each minute's commands kept for renewals and the open camera.
    static let keptForUrgent = 2
    /// After a refusal: how long nothing is sent, and how soon the refused one may be tried again, at the least.
    static let afterRefusal: Double = 8

    /// [first]: a live stream's renewal, which goes ahead of new starts for tiles. [deadline]: the latest a refused one
    /// may wait until (its stream ends soon after): from then it's tried every two seconds. [refused]: said after the
    /// second refusal in a row, so the player can say why it's waiting.
    private func paced<T>(_ cam: String, first: Bool = false, by deadline: Date? = nil, refused: (() -> Void)? = nil,
                          _ op: () async throws -> T) async throws -> T {
        var busy = 0
        var refusals = 0
        if first { urgent += 1 }
        defer { if first { urgent -= 1 } }
        while true {
            try Task.checkCancellation()
            // The camera that's open goes first, and so does a live stream's renewal: neither waits behind the tiles'
            // starts, nor for the gap kept between two commands for the same camera (a camera closed and opened again
            // straight away waited up to 8 s for it); only for Google's own wait after a refusal.
            let open = CameraStreams.shared.expanded == cam || CameraStreams.shared.full == cam || CameraStreams.shared.opening == cam
            let ahead = open || first
            var gate = holdFor[cam] ?? .distantPast
            if !ahead { gate = max(gate, nextAny, nextFor[cam] ?? .distantPast) }
            let wait = gate.timeIntervalSinceNow
            // A second at a time: a camera opened meanwhile stops waiting behind the others.
            if wait > 0 { try await Task.sleep(nanoseconds: UInt64(min(wait, 1) * 1_000_000_000)); continue }
            if !ahead, urgent > 0 { try await Task.sleep(nanoseconds: 250_000_000); continue }
            // The family's minute: nothing while Google's refusal holds, and no more than this device's share of it.
            let now = Date()
            let held = refusedUntil.timeIntervalSince(now)
            if held > 0 { try await Task.sleep(nanoseconds: UInt64(min(held, 1) * 1_000_000_000)); continue }
            sentAt.removeAll { now.timeIntervalSince($0) >= 60 }
            let room = Self.perMinute - (ahead ? 0 : Self.keptForUrgent)
            if sentAt.count >= room, let oldest = sentAt.first {
                let free = 60 - now.timeIntervalSince(oldest)
                try await Task.sleep(nanoseconds: UInt64(min(max(free, 0.05), 1) * 1_000_000_000)); continue
            }
            // Half a second between any two, longer for the same camera.
            nextAny = now.addingTimeInterval(0.5)
            nextFor[cam] = now.addingTimeInterval(8)
            sentAt.append(now)
            if probing { refusedUntil = now.addingTimeInterval(Self.afterRefusal) }
            do {
                let r = try await op()
                backoff[cam] = nil
                if probing {
                    probing = false
                    refusedUntil = .distantPast
                }
                return r
            } catch is RateLimited {
                // The family's minute is used up: nothing goes for a few seconds (any camera), and this one is tried
                // again after 8, 12, 24… up to a minute; a renewal no later than just before its stream's end, but never
                // sooner than 8 s (every two seconds, five cameras at once, kept the minute used up).
                refusals += 1
                var b = min(60, max(Self.afterRefusal, (backoff[cam] ?? 3) * 2))
                backoff[cam] = b
                if let deadline { b = max(Self.afterRefusal, min(b, deadline.timeIntervalSinceNow)) }
                let who = cameras.first(where: { $0.id == cam })?.name ?? cam
                Logger(subsystem: "com.woodruff.family", category: "camera").notice("Google refused a camera command (too many): \(who, privacy: .public) waits \(Int(b), privacy: .public) s")
                holdFor[cam] = Date().addingTimeInterval(b)
                refusedUntil = max(refusedUntil, Date().addingTimeInterval(Self.afterRefusal))
                probing = true
                nextAny = Date().addingTimeInterval(Self.afterRefusal)
                if refusals >= 1 { refused?() }
            } catch is Busy {
                // A couple of quick retries; after that the player starts over with a fresh offer.
                busy += 1
                if busy >= 3 { throw Busy() }
                holdFor[cam] = Date().addingTimeInterval(Double(busy) * 4)
            }
        }
    }

    /// How many seconds Google's clock is ahead of this device's (from its last answer's Date header).
    @ObservationIgnored private var clockAhead: TimeInterval = 0
    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    /// When a stream Google started or renewed ends ([results]' expiresAt, RFC 3339), by this device's clock; nil when
    /// it doesn't say, or says something no stream lasts (it's about five minutes).
    private func expiry(_ results: [String: Any]) -> Date? {
        guard let text = results["expiresAt"] as? String, !text.isEmpty else { return nil }
        // Its fraction of a second (any number of digits) is left out: a second either way changes nothing here.
        let plain = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        guard let google = f.date(from: plain) else { return nil }
        let here = google.addingTimeInterval(-clockAhead)
        return (20...900).contains(here.timeIntervalSinceNow) ? here : nil
    }

    /// [refused]: Google refused it twice in a row (it's still being tried).
    func startStream(_ cam: Camera, offer: String, refused: (() -> Void)? = nil) async throws -> (answer: String, session: String, expires: Date?) {
        let r = try await paced(cam.id, refused: refused) {
            try await call("POST", "\(cam.id):executeCommand", [
                "command": "sdm.devices.commands.CameraLiveStream.GenerateWebRtcStream", "params": ["offerSdp": offer],
            ])
        }
        let res = r["results"] as? [String: Any] ?? [:]
        guard let a = res["answerSdp"] as? String, let s = res["mediaSessionId"] as? String else { throw OAuthRelay.Failure.refused("The camera didn’t answer.") }
        return (Self.receiveOnly(a), s, expiry(res))
    }

    /// Google's answer with its media lines' "a=sendrecv" as "a=sendonly": this device only receives (its offer's audio
    /// and video are recvonly), and newer WebRTC (and Safari's) refuse an answer that says it sends both ways
    /// ("Incompatible send direction"). Google answers sendonly now; this only guards against it changing.
    nonisolated static func receiveOnly(_ sdp: String) -> String {
        guard sdp.contains("a=sendrecv") else { return sdp }
        return sdp.replacingOccurrences(of: "(?m)^a=sendrecv(?=\\r?$)", with: "a=sendonly", options: .regularExpression)
    }

    /// [expires]: when the stream ends without it. [live]: the stream is playing (its renewal goes ahead of new starts).
    func extend(_ cam: Camera, session: String, expires: Date? = nil, live: Bool = false) async -> (session: String, expires: Date?)? {
        let r = try? await paced(cam.id, first: live, by: expires.map { $0.addingTimeInterval(-10) }) {
            try await call("POST", "\(cam.id):executeCommand", [
                "command": "sdm.devices.commands.CameraLiveStream.ExtendWebRtcStream", "params": ["mediaSessionId": session],
            ])
        }
        guard let r else { return nil }
        let res = r["results"] as? [String: Any] ?? [:]
        return ((res["mediaSessionId"] as? String) ?? session, expiry(res))
    }
}

// MARK: - Home section

struct CamerasSection: View {
    /// Two across on iPhone; on the Mac, as many as fit at a comfortable size.
    #if os(macOS)
    static let compactWidth: CGFloat = 340
    #else
    static let compactWidth: CGFloat = 160
    #endif
    var room: String? = nil
    /// Only the favourites (Home's Favorites).
    var favorites = false
    /// Two across on iPhone (inside a room), rather than one big one each.
    var compact = false
    /// Off inside a room on Home (the room is the heading).
    var titled = true
    /// Cameras shown elsewhere on the same screen (Favorites): one live picture can only be in one place.
    var excluding: Set<String> = []
    private let nest = NestCameras.shared
    @State private var open: NestCameras.Camera?

    private var shown: [NestCameras.Camera] {
        let list = room.map { r in nest.cameras.filter { roomMatches(SmartHome.shared.rooms[$0.id] ?? $0.room, r) } } ?? nest.cameras
        return favorites ? HomeLayout.shared.favoritesOnly(nest.cameras) : HomeLayout.shared.arrange(list.filter { !excluding.contains($0.id) }, in: "cameras")
    }

    var body: some View {
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                if titled { Text("Cameras").font(.title2.bold()) }
                LazyVGrid(columns: compact ? [GridItem(.adaptive(minimum: Self.compactWidth), spacing: 10)] : [GridItem(.adaptive(minimum: 320), spacing: 14)], spacing: compact ? 10 : 14) {
                    ForEach(shown) { cam in
                        LiveCameraTile(camera: cam, compact: compact) { open = cam }
                    }
                }
            }
            .cameraPresenter($open)
        }
    }
}

/// One live stream per camera, kept for the whole time the app is open: the Home tile and the big view
/// show the same stream, scrolling doesn't restart it, and it's only let go a while after nobody is
/// looking (the app in the background, or Home out of view for a couple of minutes). That keeps the
/// camera commands to one start and a renewal every four minutes per camera.
@Observable @MainActor
final class CameraStreams {
    static let shared = CameraStreams()

    private(set) var status: [String: String] = [:]
    /// Each camera's last live picture, kept between launches: its tile shows it while the stream connects.
    private(set) var stills: [String: PlatformImage] = [:]
    /// When each camera last sent an alert: its tile glows for a minute after.
    private(set) var alertAt: [String: Date] = [:]
    func noteAlert(_ id: String) { alertAt[id] = Date() }

    /// When each of those was taken.
    @ObservationIgnored private(set) var stillAt: [String: Date] = [:]
    /// The camera open in the big view (its tile shows a still while it's there).
    var expanded: String?
    /// A camera to open in the big view straight away (a tapped camera or doorbell alert).
    var requested: String?
    /// Mac: the camera filling the whole app window.
    var full: String?
    /// The alert a camera was opened from: its clip or snapshot replays above the live view.
    var replay: CameraReplay?
    /// iPhone and iPad: counted up each time the app goes to the background (an open camera's sound button shows it off
    /// then).
    private(set) var wentAway = 0
    /// A camera being opened from a tapped alert, before its view is up: its stream goes first, and the tiles wait.
    @ObservationIgnored private(set) var opening: String?
    @ObservationIgnored private var openingEnds: Task<Void, Never>?
    /// When a tapped alert last opened a camera (the app's launch holds its other starts back a moment for it).
    @ObservationIgnored private(set) var openedFromAlertAt: Date?
    /// Streams started ahead of their view (`warm`), each let go again if nothing shows it in time.
    @ObservationIgnored private var warmEnds: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var players: [String: LivePlayer] = [:]
    @ObservationIgnored private var watching = 0
    @ObservationIgnored private var idle: Task<Void, Never>?
    @ObservationIgnored private var backgroundAt: Date?
    /// Mac: cameras whose stream runs all the time (Vehicle Alerts watches them), never let go.
    @ObservationIgnored private(set) var pinned: Set<String> = []
    /// The Mac: cameras whose picture is being taken for an alert right now, and how many pictures of each (two alerts
    /// at once: the first to finish let the stream go while the second still waited for its picture).
    @ObservationIgnored private var grabbing: [String: Int] = [:]
    /// The Mac: cameras whose stream a picture for an alert started (let go again once the last such picture is taken).
    @ObservationIgnored private var grabStarted: Set<String> = []
    /// When each camera's stream was first asked for and isn't live yet (for Settings → General → Speed).
    @ObservationIgnored private var askedAt: [String: Date] = [:]
    /// Every stream was let go (nothing on screen); a picture taken meanwhile lets its stream go too.
    @ObservationIgnored private var letGo = false
    /// iPhone: the tiles' streams paused while a camera is open over them.
    @ObservationIgnored private var heldBack: [String] = []
    /// How many tiles and big views show each camera now (only those are started again on coming back).
    @ObservationIgnored private var shownCount: [String: Int] = [:]
    #if os(iOS)
    /// iPhone: the tiles' Google streams that are live are paused only once a camera has stayed open this long.
    @ObservationIgnored private var holdingBack: Task<Void, Never>?
    #endif

    /// Lets every stream go and forgets them (signed out).
    func reset() {
        idle?.cancel(); idle = nil
        #if os(macOS)
        warming?.cancel(); warming = nil
        warmed = []
        // The off-screen window lets go of their pictures.
        for id in pinned { stopKeeping(id) }
        #endif
        for p in players.values { p.close() }
        players = [:]
        status = [:]
        watching = 0
        shownCount = [:]
        heldBack = []
        askedAt = [:]
        pinned = []
        expanded = nil
        // The cameras' last pictures go too, from memory and from this device: none stays once they're disconnected.
        stills = [:]
        stillAt = [:]
        alertAt = [:]
        let folder = Self.stillsFolder
        Self.disk.async {
            for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    /// The stills' files are written (and removed) here, one at a time and in order, off the main thread.
    nonisolated private static let disk = DispatchQueue(label: "com.woodruff.family.camera-stills", qos: .utility)

    /// Whether a tile or the big view shows [id] now.
    private func isShown(_ id: String) -> Bool { (shownCount[id] ?? 0) > 0 }

    nonisolated private static let stillsFolder: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("CameraStills", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Where [id]'s still is kept: the id as a file name, its last 120 characters only (a Google id is longer).
    nonisolated private static func stillFile(_ id: String) -> URL {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "camera"
        return stillsFolder.appendingPathComponent(String(safe.suffix(120)) + ".jpg")
    }

    private init() {
        // Read in the background as the app opens, so the tiles have them by the time Home draws them: each camera's own
        // file (`stillFile`), for the cameras kept from last time. The files' names were read back into cameras instead,
        // and a name cut to its last 120 characters is no camera's id: none was ever found again, and every launch and
        // update started the tiles black.
        Task.detached(priority: .utility) {
            var found: [String: (Data, Date)] = [:]
            let kept = Saved.load(nestCamerasKey, as: [NestCameras.Camera].self) ?? []
            for id in Set(kept.map(\.id)) {
                let f = Self.stillFile(id)
                guard let d = try? Data(contentsOf: f) else { continue }
                let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
                found[id] = (d, at)
            }
            #if os(iOS) || os(tvOS)
            // Decoded here as well. Made from their bytes on the main thread, each camera's picture was decoded
            // there the moment Home first drew its tile.
            var decoded: [String: (UIImage, Date)] = [:]
            for (id, d) in found {
                if let img = UIImage(data: d.0) { decoded[id] = (img.preparingForDisplay() ?? img, d.1) }
            }
            let ready = decoded
            await MainActor.run {
                for (id, d) in ready where CameraStreams.shared.stills[id] == nil {
                    CameraStreams.shared.stillAt[id] = d.1
                    CameraStreams.shared.stills[id] = d.0
                }
            }
            #else
            // Decoded here too, as the iPhone's are: made from their bytes on the main thread, each camera's picture
            // (1280 pixels across on the Mac) was decoded there the moment Home first drew its tile.
            var decoded: [String: (NSImage, Date)] = [:]
            for (id, d) in found {
                guard let src = CGImageSourceCreateWithData(d.0 as CFData, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                else { continue }
                decoded[id] = (NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), d.1)
            }
            let ready = decoded
            await MainActor.run {
                for (id, d) in ready where CameraStreams.shared.stills[id] == nil {
                    CameraStreams.shared.stillAt[id] = d.1
                    CameraStreams.shared.stills[id] = d.0
                }
            }
            #endif
        }
    }

    /// A camera alert was tapped: that camera's stream starts now, before its view is up (on a cold launch, before
    /// anything else the app starts), and it goes first until the view is there.
    func openFromAlert(_ id: String) {
        opening = id
        openedFromAlertAt = Date()
        // Google's sign-in renewed now, while the view comes up, when it has run out (an app opened cold by the alert):
        // the stream's own ask then shares this one. It was renewed only once the stream asked, a second later.
        Task { _ = try? await NestCameras.shared.accessToken() }
        openingEnds?.cancel()
        openingEnds = Task { [weak self] in
            // The view says it's up (`opened`); if it never comes, the tiles aren't held back for long.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled, self.opening == id else { return }
            self.opening = nil
            // The tiles that waited behind it start again (when its view is up, they do as it closes instead).
            if self.expanded == nil { self.unfocus() }
        }
        #if !os(tvOS)
        if LivePlayer.nativeEnabled { NativeRTC.prewarm() }
        #endif
        warm(id)
        // The tiles behind it wait from now, as they do once its view is up (iPhone: one already showing the Mac's
        // picture on its tile starts Google's stream now, and the tiles behind slow down).
        focus(id)
    }

    /// The camera's view is up (it starts and focuses its own stream).
    func opened(_ id: String) {
        guard opening != nil else { return }
        opening = nil
        openingEnds?.cancel(); openingEnds = nil
    }

    /// Starts [id]'s stream ahead of its view (a tapped alert, or one arriving while the app is open), so its live
    /// picture is ready the moment it's wanted. Let go again after [seconds] if nothing has shown it by then.
    func warm(_ id: String, letGoAfter seconds: Double = 60) {
        #if os(tvOS)
        // Apple TV: its pictures come from the Mac Studio, with the family's code, signed in to Google here or not
        // (as its kept cameras are, `saved`).
        guard NestCameras.shared.connected || CameraShareKey.token() != nil, !Demo.isOn else { return }
        #else
        guard NestCameras.shared.connected, !Demo.isOn else { return }
        #endif
        // Another camera is open: it keeps the bandwidth (unless this one's alert was just tapped).
        if let e = expanded ?? full, e != id, opening != id { return }
        let cam = NestCameras.shared.cameras.first { $0.id == id }
            ?? NestCameras.Camera(id: id, name: "Camera", room: nil, doorbell: false, webRTC: true)
        guard cam.webRTC, cam.online else { return }
        #if os(iOS)
        // An alert arriving while the Mac Studio's pictures come: none of Google's commands is spent ahead of a tap that
        // may never come, since the Mac's picture is there the moment the camera opens. (A tapped one still starts
        // Google's stream at once, `openFromAlert`, and so does any alert while the Mac's pictures don't come.)
        if opening != id, ShareFeed.answering { return }
        #endif
        let p = player(cam)
        // (Marked as warming before it starts: the iPhone's player starts Google's stream for a camera nobody is
        // looking at only when it's warming.)
        warmEnds[id]?.cancel()
        warmEnds[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.warmEnds[id] = nil
            // (One waiting to try again too: it would have gone on trying, for nobody.)
            guard let p = self.players[id], p.isRunning || p.isRetrying, !self.isShown(id), !self.pinned.contains(id),
                  self.grabbing[id] == nil, self.expanded != id, self.full != id, self.opening != id else { return }
            p.pause()
            if self.status[id] != "Offline" { self.status[id] = "Paused" }
        }
        if !p.isRunning {
            if status[id] != "Live", askedAt[id] == nil { askedAt[id] = Date() }
            p.start()
        }
    }

    /// The cameras kept ready: the doorbell and the driveway.
    static func isImportant(_ c: NestCameras.Camera) -> Bool {
        c.doorbell || c.name.localizedCaseInsensitiveContains("door") || c.name.localizedCaseInsensitiveContains("drive")
    }

    #if os(macOS)
    /// The Mac: while one of its windows can be seen, the doorbell's and driveway's streams play (off screen when no
    /// tile shows them), so opening either is instant; once none can be seen they're let go (unless Vehicle Alerts
    /// watches them). The Mac that sends the family's alerts keeps every camera live all the time, seen or not, so
    /// each alert's picture is taken from the stream at once and a camera opened anywhere is already warm. They start
    /// a few seconds apart (all at once, Google refused some and they waited), and each renews on its own clock.
    @ObservationIgnored private(set) var warmed: Set<String> = []
    @ObservationIgnored private var warming: Task<Void, Never>?
    func keepWarm(_ on: Bool) {
        let always = PushRelay.shared.isSender
        // The Mac that sends keeps each stream's last few seconds too: an alert's picture is the moment it happened.
        FrameGrabber.keepsMoments = always
        if on || always {
            // A kept stream that's been "running" for over a minute without being live (dropped, its reconnects
            // refused) is started over: an alert's picture comes from it.
            for c in NestCameras.shared.cameras where warmed.contains(c.id) && c.online {
                if let p = players[c.id], p.isRunning, !p.isLive, let s = p.lastStart, Date().timeIntervalSince(s) > 60 { p.restart() }
            }
            let due = NestCameras.shared.cameras.filter { c in
                c.webRTC && c.online && (always || Self.isImportant(c)) && !(warmed.contains(c.id) && players[c.id]?.isRunning == true)
            }
            guard !due.isEmpty, warming == nil else { return }
            // The doorbell and driveway first.
            let ordered = due.filter(Self.isImportant) + due.filter { !Self.isImportant($0) }
            warming = Task { [weak self] in
                for (i, c) in ordered.enumerated() {
                    if i > 0 { try? await Task.sleep(nanoseconds: 4_000_000_000) }
                    guard let self, !Task.isCancelled else { return }
                    self.keepPlaying(c)
                    self.warmed.insert(c.id)
                }
                self?.warming = nil
            }
        } else {
            warming?.cancel(); warming = nil
            for id in warmed where !VehicleWatch.shared.keeps.contains(id) { stopKeeping(id) }
            warmed = []
        }
    }
    #endif

    /// A live picture from [id]'s stream: kept for its tile, and on disk for next time. [image]: the same picture
    /// already decoded (Apple TV's), so the tile doesn't decode it again on the main thread. [large]: a larger copy
    /// of it for the disk (the Mac's: when nothing better comes, an alert's picture is the one kept there, and at
    /// 480 pixels across it was a fog).
    func keepStill(_ cam: NestCameras.Camera, _ jpeg: Data, image: PlatformImage? = nil, large: Data? = nil) {
        let id = cam.id
        guard let img = image ?? PlatformImage(data: jpeg) else { return }
        #if os(macOS)
        // The Mac's TVs & Cameras widget shows two cameras: the doorbell and the driveway, or the first two it knows
        // when the house has neither. Only a picture the widget shows is kept for it. (Every camera's picture, every
        // two minutes, was a file written on the main thread and two kinds of widget reloaded, each a look at
        // every TV.) The widgets aren't reloaded for it: they read it the next time they look (every five or ten
        // minutes). Reloaded for each one, every two minutes for each camera kept live (all day on the Mac Studio), they
        // could use up the reloads macOS allows them in a day early on, and an alert's reload of them was then put off
        // (the widget showing the alert minutes late). An alert still reloads them at once.
        let shown = Self.isImportant(cam) || NestCameras.shared.cameras.filter(Self.isImportant).count < 2
        if shown { MacCameraShare.save(id: id, name: cam.name, doorbell: cam.doorbell, jpeg: jpeg) }
        #endif
        stillAt[id] = Date()
        stills[id] = img
        let file = Self.stillFile(id)
        let kept = large ?? jpeg
        Self.disk.async { try? kept.write(to: file, options: .atomic) }
    }

    /// The camera's latest live picture as kept on disk (a JPEG), nil when there's none: an alert's picture when
    /// nothing better comes.
    func latestStill(_ id: String) -> Data? {
        guard let d = try? Data(contentsOf: Self.stillFile(id)), d.count > 500 else { return nil }
        return d
    }

    /// The same, read off the main thread (after any still being written).
    func latestStillOffMain(_ id: String) async -> Data? {
        let file = Self.stillFile(id)
        return await withCheckedContinuation { (c: CheckedContinuation<Data?, Never>) in
            Self.disk.async {
                let d = try? Data(contentsOf: file)
                c.resume(returning: d.flatMap { $0.count > 500 ? $0 : nil })
            }
        }
    }

    /// The same, only when it was taken in the last [within] seconds (dated when it was taken, also one kept from before
    /// the app started again): an alert's picture stands for the moment it alerts for, and one from hours before (the
    /// afternoon, for an alert at night) only misleads.
    func recentStill(_ id: String, within: TimeInterval) -> Data? {
        guard let at = stillAt[id], Date().timeIntervalSince(at) < within else { return nil }
        return latestStill(id)
    }

    func player(_ cam: NestCameras.Camera) -> LivePlayer {
        if let p = players[cam.id] { return p }
        let p = LivePlayer(camera: cam)
        p.onStatus = { [weak self] s in
            // Only a change: every tile reads the statuses, and each one set redraws them all.
            guard let self, self.status[cam.id] != s else { return }
            withAnimation(.smooth) { self.status[cam.id] = s }
            // How long the first camera took to go live (Settings → General → Speed).
            if s == "Live", let t = self.askedAt.removeValue(forKey: cam.id) { Timings.note("Camera", since: t) }
        }
        players[cam.id] = p
        return p
    }

    /// A tile or the big view came on screen.
    func show(_ cam: NestCameras.Camera) {
        if status[cam.id] != "Live", askedAt[cam.id] == nil { askedAt[cam.id] = Date() }
        watching += 1
        shownCount[cam.id, default: 0] += 1
        idle?.cancel(); idle = nil
        letGo = false
        let p = player(cam)
        p.camera = cam
        #if os(iOS) || os(tvOS)
        // A tile coming on screen behind a camera that's open (or being opened from an alert) waits, as `focus` has
        // the others wait: the open camera has the phone's bandwidth and Google's commands to itself.
        if let f = expanded ?? opening, f != cam.id, cam.online {
            #if os(iOS)
            // The Mac Studio's picture costs none of Google's commands: the tile shows it (its player starts no Google
            // stream while another camera is open).
            if ShareFeed.configured, !ShareFeed.isDown { p.start(); return }
            #endif
            if p.isRunning || p.isRetrying { p.pause() }
            if !heldBack.contains(cam.id) { heldBack.append(cam.id) }
            if status[cam.id] != "Offline" { status[cam.id] = "Paused" }
            return
        }
        #endif
        if cam.online { p.start() } else { p.pause(); status[cam.id] = "Offline" }
    }

    /// The cameras as Google last described them: an offline one stops trying (and says Offline, not a
    /// spinner); one back online starts again if it's on screen.
    func availability(_ cams: [NestCameras.Camera]) {
        #if os(macOS)
        // The list is in (or changed): the doorbell and driveway kept ready while a window can be seen.
        defer { if Fleet.shared.isActive || PushRelay.shared.isSender { keepWarm(true) } }
        #endif
        for c in cams {
            guard let p = players[c.id] else { continue }
            let was = p.camera.online
            p.camera = c
            if !c.online {
                p.pause()
                status[c.id] = "Offline"
            } else if !was {
                if isShown(c.id) || pinned.contains(c.id) { p.start() } else { status[c.id] = "Paused" }
            } else if (backgroundAt == nil && isShown(c.id)) || pinned.contains(c.id), !p.isRunning, !p.isRetrying,
                      !heldBack.contains(c.id), !behindOpenCamera(c.id), !NestCameras.shared.signInRefused {
                // On screen and stopped (it said "Connect the cameras again." while the sign-in was refused, and the
                // sign-in works again now): it starts again by itself.
                p.start()
            }
        }
    }

    /// iPhone: a camera opened over Home. The other streams pause meanwhile (their tiles are behind it), so this
    /// one has the phone's bandwidth and Google's camera commands to itself.
    func focus(_ id: String) {
        #if os(iOS)
        // iPhone: a tile showing the Mac Studio's picture has nothing to pause (it only slows down). Of the tiles on
        // Google's streams, those not live yet wait at once; the live ones only if the camera stays open half a minute
        // (a quick look and back found every tile starting again, a command to Google each).
        holdingBack?.cancel()
        for (k, p) in players where k != id && p.isRunning && p.usesGoogle && !p.googleLive { holdBack(k, p) }
        holdingBack = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, !Task.isCancelled, self.expanded == id || self.full == id else { return }
            self.holdingBack = nil
            for (k, p) in self.players where k != id && p.isRunning && p.usesGoogle { self.holdBack(k, p) }
        }
        rethink()
        #elseif os(tvOS)
        for (k, p) in players where k != id && p.isRunning {
            p.pause()
            heldBack.append(k)
            if status[k] != "Offline" { status[k] = "Paused" }
        }
        #endif
    }

    #if os(iOS)
    /// A tile's Google stream waits while a camera is open over it.
    private func holdBack(_ k: String, _ p: LivePlayer) {
        p.pause()
        if !heldBack.contains(k) { heldBack.append(k) }
        if status[k] != "Offline" { status[k] = "Paused" }
    }

    /// iPhone: each camera's player looks again at what it should show (a camera opened or closed over it).
    private func rethink() {
        for p in players.values where p.isRunning { p.reconsiderNow() }
    }

    /// iPhone: whether [id]'s player may start a Google stream now (each start is one of the few camera commands Google
    /// allows the family a minute): for the camera that's open, and for a tile on screen, or one warming for an alert,
    /// that no open camera covers, while the app is in use.
    func mayStartGoogle(_ id: String) -> Bool {
        if isOpenLarge(id) { return true }
        guard backgroundAt == nil, !behindOpenCamera(id) else { return false }
        return isShown(id) || warmEnds[id] != nil
    }

    /// [id] is open in the big view, or being opened from a tapped alert.
    func isOpenLarge(_ id: String) -> Bool { expanded == id || full == id || opening == id }

    /// A tile or the big view shows [id] now.
    func isShownNow(_ id: String) -> Bool { isShown(id) }

    /// [id] is behind a camera that's open (or being opened from an alert).
    func isBehind(_ id: String) -> Bool { behindOpenCamera(id) }
    #endif

    /// It closed: the tiles' streams start again (if Home is still showing them).
    func unfocus() {
        // A camera being opened from a tapped alert keeps the tiles waiting (its view, once up, has them wait as long as
        // it's open; if it never comes, `openFromAlert` lets them go).
        guard opening == nil else { return }
        #if os(iOS)
        holdingBack?.cancel(); holdingBack = nil
        // The camera that closed goes back to the Mac's picture on its tile; the others speed up again.
        defer { rethink() }
        #endif
        let back = heldBack
        heldBack = []
        guard watching > 0 else { return }
        for k in back { if let p = players[k], p.camera.online, isShown(k) || pinned.contains(k) { p.start() } }
    }

    /// The network came back, or the Mac woke ([after] seconds ago): a stream that dropped and is waiting to try again
    /// tries now. (Nothing started one sooner: after a Wi‑Fi drop its tile said "Reconnecting…" for up to another minute,
    /// the wait it was on.) Not on Apple TV, whose pictures come from the Mac Studio and are asked for again within seconds.
    func networkBack(after seconds: Double = 0) {
        #if !os(tvOS)
        Task { [weak self] in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            guard let self else { return }
            for (k, p) in self.players where p.isRetrying && !self.behindOpenCamera(k) { p.start() }
            #if os(iOS)
            for p in self.players.values { p.nudgeShare() }
            #endif
        }
        #endif
    }

    /// iPhone: [id] is behind a camera that's open (or being opened from an alert), which has the network to itself.
    private func behindOpenCamera(_ id: String) -> Bool {
        #if os(iOS)
        if let f = expanded ?? opening { return f != id }
        #endif
        return false
    }

    #if os(macOS)
    /// Far off screen: a camera's picture plays here while no window shows it (a web view in no window plays no video).
    @ObservationIgnored private lazy var grabWindow: NSWindow = {
        let w = OffscreenCameraWindow(contentRect: NSRect(origin: OffscreenCameraWindow.away, size: NSSize(width: 640, height: 360)),
                                      styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.ignoresMouseEvents = true
        w.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        w.keepAway()
        return w
    }()

    /// The Mac: a picture of what the camera sees now, for its alert (Google has none for these cameras). Its stream,
    /// already running or started just for this, gives its first good frame, and one started for this is let go
    /// again. Nil if no frame comes within [timeout] seconds.
    /// A frame of a camera that's already live (kept ready, or on screen): at once, nil when it isn't live.
    func liveFrame(_ id: String, maxSide: Int = 480) async -> Data? {
        guard let p = players[id], p.isLive else { return nil }
        return await p.frameJPEG(maxSide: maxSide)
    }

    /// When the camera's live stream last sent a frame (its native player's), nil when it isn't live or that isn't
    /// known (the web page's): how old the camera share's pictures of it are.
    func frameTime(_ id: String) -> Date? { players[id]?.lastFrameTime }

    /// [maxSide]: how large a picture is wanted. A large one (an alert's, which is cut close on its subject) isn't
    /// taken in the stream's first second: a stream starts small and coarse and takes a few seconds to reach the
    /// camera's full size, so it's waited for until it's at least 1280 pixels across, three and a half seconds at
    /// most.
    func grabFrame(_ cam: NestCameras.Camera, timeout: Double = 20, maxSide: Int = 480) async -> Data? {
        let p = player(cam)
        // Kept running but not live for a while (dropped and never came back): started again for this picture,
        // rather than waited on.
        if p.isRunning, !p.isLive, let s = p.lastStart, Date().timeIntervalSince(s) > 20 { p.restart() }
        let started = !p.isRunning
        grabbing[cam.id, default: 0] += 1
        if started { grabStarted.insert(cam.id) }
        if p.surface.window == nil, let host = grabWindow.contentView {
            p.surface.frame = host.bounds
            host.addSubview(p.surface)
            grabWindow.orderBack(nil)
        }
        if started { p.start() }
        defer {
            // Only once the last picture being taken of this camera is done (two alerts at once: the first one done let
            // go of the stream the second was still waiting on).
            let left = (grabbing[cam.id] ?? 1) - 1
            grabbing[cam.id] = left > 0 ? left : nil
            if left <= 0 {
                let startedHere = grabStarted.remove(cam.id) != nil
                // Back out of the far-off window, unless Vehicle Alerts keeps it there (or it's on screen now).
                if !pinned.contains(cam.id), p.surface.superview === grabWindow.contentView { p.surface.removeFromSuperview() }
                if grabWindow.contentView?.subviews.isEmpty ?? true { grabWindow.orderOut(nil) }
                // Started for these pictures: let go again unless something shows this camera. (Any tile on screen kept
                // it, one of another camera too: it streamed, renewing with Google every 3½ minutes, until Home was left.)
                if !pinned.contains(cam.id), letGo || (startedHere && expanded != cam.id && full != cam.id && !isShown(cam.id)) { p.pause() }
            }
        }
        let end = Date().addingTimeInterval(timeout)
        // Already playing (on screen, or Vehicle Alerts keeping it): its picture now, no settling needed.
        if !started, p.isLive, let jpeg = await p.frameJPEG(maxSide: maxSide) { return jpeg }
        var firstLive: Date?
        while Date() < end {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard p.isLive else { continue }
            if firstLive == nil { firstLive = Date() }
            // A second in, past the first frames (often grey while the picture settles).
            guard let f = firstLive, Date().timeIntervalSince(f) > 1, let jpeg = await p.frameJPEG(maxSide: maxSide) else { continue }
            if maxSide > 1280, Date().timeIntervalSince(f) < 3.5, let size = CameraEventMedia.pixelSize(jpeg),
               max(size.width, size.height) < 1280 { continue }
            return jpeg
        }
        return nil
    }

    /// The last few seconds of [id]'s stream since [since], oldest first: kept on the Mac that sends the family's
    /// alerts, so an alert's picture can be the moment it happened (`StreamMoment`).
    func moments(_ id: String, since: Date) -> [FrameGrabber.Moment] {
        players[id]?.moments(since: since) ?? []
    }
    #endif

    #if os(macOS)
    /// Mac: keeps a camera's stream playing all the time, in the far-off window when no window shows it (Vehicle
    /// Alerts). Called again every second or so: it puts the picture back there after the camera was open on screen,
    /// and starts the stream again if it stopped.
    @discardableResult
    func keepPlaying(_ cam: NestCameras.Camera) -> LivePlayer {
        pinned.insert(cam.id)
        let p = player(cam)
        if p.surface.window == nil, let host = grabWindow.contentView {
            p.surface.frame = host.bounds
            host.addSubview(p.surface)
            grabWindow.orderBack(nil)
        }
        // Not one that's waiting to try again after it failed: that wait grows each time (a second, up to a minute).
        // Asked every second for a camera watched for vehicles, this started it again at once: nine tries in a minute
        // while the driveway's connection was down, each a command to Google (which allows only so many, for every
        // camera together) and each a stream that starts small again.
        // Nor while Google refuses the sign-in: each start would fail at once (it said "Connect the cameras again."),
        // and this is asked every second or two: a connection made and closed each time. A new sign-in starts it again
        // (`availability`).
        if cam.online, !p.isRunning, !p.isRetrying, !NestCameras.shared.signInRefused { p.start() }
        return p
    }

    /// No longer kept playing (its switch went off): let go unless it's on screen (this camera, not just any tile).
    func stopKeeping(_ id: String) {
        guard pinned.remove(id) != nil, let p = players[id] else { return }
        if p.surface.superview === grabWindow.contentView { p.surface.removeFromSuperview() }
        if grabWindow.contentView?.subviews.isEmpty ?? true { grabWindow.orderOut(nil) }
        if letGo || (expanded != id && full != id && !isShown(id)) { p.pause() }
    }
    #endif

    /// One went off screen ([id]: the camera it showed); if nothing is watched for two minutes, the streams are let go.
    func hide(_ id: String? = nil) {
        if let id {
            let n = (shownCount[id] ?? 0) - 1
            shownCount[id] = n > 0 ? n : nil
            #if os(iOS)
            if n <= 0 { players[id]?.reconsiderNow() }
            #endif
        }
        watching = max(0, watching - 1)
        guard watching == 0 else { return }
        #if os(tvOS)
        // Apple TV, under a film playing full screen: let go at once (the tiles start again when it closes), so the
        // film's first minutes don't share the connection with every camera's pictures.
        letGoSoon(after: NativePlayer.shared.isOpen ? 1 : 120)
        #else
        letGoSoon(after: 120)
        #endif
    }

    #if os(tvOS)
    /// Apple TV: a film is starting full screen. Streams that no page shows any more (Home left for Watch, say) are
    /// let go now rather than two minutes after they went out of sight.
    func filmStarting() {
        guard watching == 0 else { return }
        letGoSoon(after: 0)
    }
    #endif

    #if os(tvOS)
    /// How long the streams are kept once the app is in the background. Apple TV: not at all. The app is put to sleep
    /// there, where a picture stream left open only piles up old pictures (shown in a rush on the way back) and keeps
    /// the Mac Studio taking them; coming back starts the cameras on screen again at once, from their last pictures
    /// (`foreground`).
    nonisolated static let keptInBackground: Double = 0
    #else
    /// How long the streams are kept once the app is in the background (a quick switch finds them still going).
    nonisolated static let keptInBackground: Double = 60
    #endif

    /// The app went to the background (or, on the Mac, every window went out of sight; on Apple TV, the screen saver
    /// came up): keep the streams a while, in case it's a quick switch.
    func background(after seconds: Double = CameraStreams.keptInBackground) {
        backgroundAt = Date()
        #if os(iOS)
        // The sound stops now: the streams are kept a minute, in case it's a quick switch, and an open camera's sound
        // played on all that time.
        for p in players.values { p.setMuted(true) }
        wentAway += 1
        #endif
        guard seconds > 0 else {
            // Each ends now, its tile left as it was (no "Paused" in the app switcher's picture of it).
            idle?.cancel(); idle = nil
            for (k, p) in players where !pinned.contains(k) && grabbing[k] == nil { p.pause() }
            return
        }
        letGoSoon(after: seconds)
    }

    func foreground() {
        #if os(iOS) || os(tvOS)
        // Replays older than ten minutes go each time the app comes back.
        CameraEventMedia.prune()
        #endif
        idle?.cancel(); idle = nil
        letGo = false
        // Away more than a minute: iOS froze the streams, so start them fresh.
        let away = backgroundAt
        let long = away.map { $0.timeIntervalSinceNow < -60 } ?? false
        backgroundAt = nil
        // A stream started since then (a tapped alert opens its camera as the app comes back) isn't frozen: starting
        // it over would throw away its connection and wait out Google's pause between two commands for one camera.
        func fresh(_ p: LivePlayer) -> Bool { p.lastStart.map { s in away.map { s > $0 } ?? false } ?? false }
        // Streams iOS froze that nothing shows now are let go, so each starts fresh when it's shown again.
        if long { for (k, p) in players where (p.isRunning || p.isRetrying) && !pinned.contains(k) && grabbing[k] == nil && !isShown(k) && !fresh(p) && warmEnds[k] == nil { p.pause() } }
        guard watching > 0 else { return }
        // Only the cameras on screen (not every stream opened since launch, nor the tiles paused behind an open
        // camera); one Vehicle Alerts kept playing isn't interrupted. (iPhone: a tile behind a camera that's open, or
        // being opened from the alert just tapped, starts no Google stream of its own: `mayStartGoogle`.)
        for (k, p) in players where p.camera.online && !heldBack.contains(k) && (isShown(k) || pinned.contains(k)) {
            if long && !pinned.contains(k) && !fresh(p) { p.restart() } else { p.start() }
        }
    }

    private func letGoSoon(after seconds: Double) {
        idle?.cancel()
        idle = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.letGo = true
            // A stream Vehicle Alerts watches, or a picture being taken for an alert, keeps going.
            let keep = self.pinned.union(self.grabbing.keys)
            for (k, p) in self.players where !keep.contains(k) { p.pause() }
            for k in self.status.keys where self.status[k] != "Offline" && !keep.contains(k) { self.status[k] = "Paused" }
        }
    }
}

/// A camera tile's shape: its own (16:9, or 4:3 two across), or whatever size Home's grid gives it.
private struct CameraTileShape: ViewModifier {
    var fill: Bool
    var compact: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if fill {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            content.aspectRatio(compact ? 4 / 3 : 16 / 9, contentMode: .fit)
        }
    }
}

/// A camera on Home: its live picture right in the tile (muted), its name over it. Tap for the big view.
struct LiveCameraTile: View, Equatable {
    static func nameFont(_ compact: Bool) -> Font {
        #if os(macOS)
        compact ? .headline : .title3.weight(.semibold)
        #else
        compact ? .footnote.weight(.semibold) : .subheadline.weight(.semibold)
        #endif
    }
    var camera: NestCameras.Camera
    /// Two across: taller (4:3) so the picture isn't small, and a smaller LIVE mark so the name fits.
    var compact = false
    /// Fills whatever size it's given (a tile on Home's grid, sized there) instead of keeping its own shape.
    var fill = false
    var open: () -> Void
    private let streams = CameraStreams.shared
    /// On one of Home's tabs: every tile there is laid out at once, on screen or not.
    @Environment(\.inHomeBoard) private var inBoard
    /// The Mac keeps Home behind the page showing: the tile lets its stream go then, as it did when Home was left.
    @Environment(\.pageHidden) private var pageHidden
    /// An offline camera was tapped: Google is being asked about it again.
    @State private var checking = false
    /// The tile has been drawn once: its live picture's web view is made only now (making one held up the frame).
    @State private var ready = false
    /// Between appearing and disappearing.
    @State private var appeared = false
    /// At least a fifth of it is on screen (Home's scrolling says).
    @State private var visible = false
    /// This tile has asked for the camera's stream (each ask is matched by one let-go).
    @State private var watching = false

    /// Drawn again for a change to the camera or the tile's shape, not each time the grid around it is.
    nonisolated static func == (a: LiveCameraTile, b: LiveCameraTile) -> Bool {
        a.camera == b.camera && a.compact == b.compact && a.fill == b.fill
    }

    /// A click on the tile (on the Mac, Space or Return too, with the keyboard on it): the camera, live and large. (Its
    /// view marks it open as it comes up: marked before, a view the system didn't put up was never asked for again.)
    private func tapped() {
        guard HomeLayout.shared.tapsAllowed else { return }
        if camera.webRTC && online { open() }
        else if !online { checkAgain() }
    }

    /// Google can reach it: listed online, and its stream wasn't refused as offline (opened, it was a black view and a
    /// camera command spent).
    private var online: Bool { camera.online && streams.status[camera.id] != "Offline" }

    var body: some View {
        let online = self.online
        let status = online ? (streams.status[camera.id] ?? "Starting…") : (checking ? "Checking…" : "Offline")
        ZStack(alignment: .bottomLeading) {
            Color.black
            if camera.webRTC && ready && streams.expanded != camera.id {
                LiveWebView(player: streams.player(camera)).allowsHitTesting(false)
            }
            // Its last live picture, dimmed, over the black of a stream still connecting (gone once it's live).
            if status != "Live", online, let still = streams.stills[camera.id] {
                Color.black.overlay { Image(platformImage: still).resizable().scaledToFill().opacity(0.55) }.clipped()
                    .allowsHitTesting(false)
            }
            if status != "Live" || streams.expanded == camera.id {
                VStack(spacing: 8) {
                    if (camera.webRTC || checking) && status.hasSuffix("…") && streams.expanded != camera.id { ProgressView().tint(.white) }
                    Text(caption(status))
                        .font(.caption).foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center).padding(.horizontal)
                    // The picture behind is the last live one: how old it is, so it's never taken for live (said again
                    // as it ages: drawn once, it said "1 minute ago" for an hour).
                    if online, streams.stills[camera.id] != nil, let at = streams.stillAt[camera.id] {
                        TimelineView(.periodic(from: .now, by: 30)) { _ in
                            Text("Last picture " + at.formatted(.relative(presentation: .named)))
                                .font(.caption2).foregroundStyle(.white.opacity(0.6))
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            HStack(alignment: .bottom) {
                Text(camera.name).font(Self.nameFont(compact))
                    .foregroundStyle(.white).lineLimit(1).minimumScaleFactor(0.85)
                Spacer()
            }
            .padding(compact ? 10 : 12)
        }
        .modifier(CameraTileShape(fill: fill, compact: compact))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.08)))
        // Just sent an alert: a soft cyan glow pulses round it for a minute (not behind a camera that's open: it
        // breathed there unseen, every frame, under the live picture).
        .overlay {
            if streams.expanded == nil, let at = streams.alertAt[camera.id], Date().timeIntervalSince(at) < 60 {
                AlertGlow(since: at).id(at)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        #if os(tvOS)
        .modifier(TVFocusTile())
        #endif
        .onTapGesture { tapped() }
        #if os(macOS)
        // The keyboard reaches it too: Tab (with the Mac's Keyboard Navigation on), then Space or Return.
        .modifier(MacKeyTile(radius: 20) { tapped() })
        #endif
        .contextMenu {
            ArrangeHomeButton()
            if camera.webRTC && online { Button("Open") { open() } }
            if !online { Button("Check Again") { checkAgain() } }
            FavoriteButton(id: camera.id)
        }
        // After the first frame: the web view, and the stream.
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            ready = true
            appeared = true
            follow()
        }
        // On Home's tabs a camera streams once it's on screen (and is let go the usual two minutes after nothing is
        // watched), rather than as soon as it's laid out somewhere off the bottom of the page.
        .onScrollVisibilityChange(threshold: 0.2) { on in
            visible = on
            follow()
        }
        .onDisappear {
            appeared = false
            follow()
        }
        .onChange(of: pageHidden) { _, _ in follow() }
    }

    /// Asks for the stream while the tile shows (on Home's tabs: while it's on screen), and lets it go after.
    private func follow() {
        // The doorbell and the driveway start as soon as Home lays them out (not only once on screen), so they're live
        // by the time you look.
        let wanted = !pageHidden && appeared && ready && camera.webRTC && (!inBoard || visible || CameraStreams.isImportant(camera))
        guard wanted != watching else { return }
        watching = wanted
        if wanted { streams.show(camera) } else { streams.hide(camera.id) }
    }

    /// What the tile says over its picture when it isn't simply live.
    private func caption(_ status: String) -> String {
        if !online { return checking ? "Checking…" : "Offline · \(tapWord) to Check Again" }
        if !camera.webRTC { return "Live view not supported" }
        if streams.expanded == camera.id { return "Open in the big view" }
        return status
    }

    /// Offline: ask Google about the cameras now (otherwise it's every five minutes). One that's back starts
    /// playing by itself.
    private func checkAgain() {
        guard !checking else { return }
        checking = true
        Task {
            await NestCameras.shared.load()
            checking = false
        }
    }
}

// MARK: - Live view

/// The big view: the same stream as the tile (no new one), with sound.
struct CameraLiveView: View {
    var camera: NestCameras.Camera
    /// iPhone: closes it (the presenter takes it away without the cover's slide); nil: dismissed as a cover.
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var muted = true
    /// iPhone and iPad: the live view filling the whole screen.
    @State private var fullScreen = false
    /// Bumped when full screen closes, so the live view takes the picture back.
    @State private var reattach = 0
    /// Opened from an alert: the live picture instead of the event's replay.
    @State private var showLive = false
    /// iPhone: the card has floated in (it fades and settles as it opens).
    @State private var appeared = false
    /// iPhone: how far the card has been pulled down (past a point, it closes).
    @State private var drag: CGFloat = 0
    /// iPhone: the drag under way on the card, as it began (where, and whether it's the card's): heard once, whether
    /// it began on the picture or the pane round it (`cardSwipe`).
    @State private var swipe: (start: CGPoint, mine: Bool)?
    #if os(iOS)
    /// The event's clip playing in the picture: the card's Full Screen button opens it in the system's player.
    @State private var clipOnCard: ReplayClip?
    /// The event whose moment has had its turn with live (given way to it by itself, or picked from the list): each once.
    @State private var settled: String?
    #endif
    #if os(macOS)
    /// Mac, opened from an alert: its picture of the moment, filling the window until the stream is live, then kept
    /// in a corner (`AlertMoment`).
    @State private var alertPicture: NSImage?
    /// Mac: the alert's moment clicked, so it fills the window over the live picture until it's clicked again.
    @State private var momentWhole = false
    #endif
    #if os(tvOS)
    /// Apple TV: the remote is on the picture (the only place it can be), so its buttons are heard there.
    @FocusState private var onPicture: Bool
    #endif
    /// Its coming up has been noted (`opened`, `focus`, `show`): noted once, and undone once as it goes.
    @State private var noted = false
    private let streams = CameraStreams.shared

    /// Google can reach it: as the camera list says now (not as it was when the view opened), and its stream wasn't
    /// refused as offline.
    private var online: Bool {
        let listed = NestCameras.shared.cameras.first(where: { $0.id == camera.id })?.online ?? camera.online
        return listed && streams.status[camera.id] != "Offline"
    }

    /// How the live picture stands, in words.
    private var statusText: String {
        guard online else { return "Offline" }
        #if !os(tvOS)
        // Disconnected while it was open: its stream is gone and nothing will start one (Apple TV's pictures come from
        // the Mac Studio, signed in or not).
        if !NestCameras.shared.connected { return "Connect the cameras again." }
        #endif
        return streams.status[camera.id] ?? "Starting…"
    }

    var body: some View {
        let player = streams.player(camera)
        Group {
            #if os(macOS)
            // Just the picture, filling everything right of the sidebar (centred, edge to edge), with the name and
            // buttons floating over its top, below the window's title bar so a click on them is never a window drag.
            ZStack(alignment: .top) {
                Color.black
                    .ignoresSafeArea()
                LiveWebView(player: player)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .allowsHitTesting(false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
                // Opened from an alert: its picture at once (else the camera's last live one, dimmed) until it's live.
                if streams.status[camera.id] != "Live", let still = alertPicture ?? streams.stills[camera.id] {
                    Image(nsImage: still)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(alertPicture == nil ? 0.55 : 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
                // Live now: what the alert saw stays, in a corner. (A Mac whose stream was live already, as the Mac
                // Studio's always is, showed only the live picture: never the moment the alert was about.) A click
                // shows it whole, another puts it back; it goes with the alert (`streams.replay`).
                if streams.status[camera.id] == "Live", let moment = alertPicture, let r = streams.replay, r.camera == camera.id {
                    AlertMoment(image: moment, caption: "\(r.title) · \(r.at.formatted(date: .omitted, time: .shortened))", whole: $momentWhole)
                }
                // A shade from the very top (under the title bar too) behind the name and buttons.
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 140)
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(camera.name).font(.title3.bold()).foregroundStyle(.white)
                        Text(statusText).font(.subheadline).foregroundStyle(.white.opacity(0.7))
                    }
                    Spacer()
                    GlassCircle(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 36) {
                        muted.toggle(); player.setMuted(muted)
                    }
                    .accessibilityLabel(muted ? "Turn Sound On" : "Turn Sound Off")
                    GlassCircle(symbol: "xmark", size: 36) { close() }
                        .accessibilityLabel("Close")
                }
                .padding(14)
            }
            .onExitCommand { close() }
            // Esc closes it wherever the focus is (onExitCommand only hears it while something in it has focus).
            .background { Button("Close") { close() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true) }
            .task(id: streams.replay?.key) { momentWhole = false; await loadAlertPicture() }
            #elseif os(tvOS)
            tvBody(player)
            #else
            phoneBody(player)
            #endif
        }
        .onAppear {
            guard !noted else { return }
            noted = true
            streams.expanded = camera.id; streams.opened(camera.id); streams.focus(camera.id); streams.show(camera)
            #if os(iOS) || os(tvOS)
            // The screen stays on while a camera is open (the iPhone locked, and the Apple TV's screen saver came up,
            // over the picture).
            CameraAwake.hold()
            #endif
        }
        .onDisappear {
            guard noted else { return }
            noted = false
            player.setMuted(true)
            if streams.replay?.camera == camera.id { streams.replay = nil }
            if streams.expanded == camera.id { streams.expanded = nil }
            streams.hide(camera.id)
            // (Not while another camera is being opened from a tapped alert: the tiles keep waiting for it. This
            // camera's own alert, tapped while it was open, is over with it.)
            if streams.opening == camera.id { streams.opened(camera.id) }
            if streams.opening == nil { streams.unfocus() }
            #if os(iOS) || os(tvOS)
            CameraAwake.release()
            #endif
        }
        #if os(iOS) || os(tvOS)
        // A new alert for this camera while it's open (its replay replaced): the alert's moment shows, not live.
        // (Unless it was opened with the alert's Live button: then live does, from the start.) Full screen closes for
        // the moment, which is on the card under it: the card's frame took the picture, and full screen stayed up black.
        .onChange(of: replay?.key, initial: true) { _, key in
            guard key != nil else { return }
            let live = replay?.live == true
            showLive = live
            if !live { fullScreen = false }
        }
        #endif
        #if os(iOS)
        // Away from the app: its sound has stopped (`CameraStreams.background`), and its button says so.
        .onChange(of: streams.wentAway) { _, _ in muted = true }
        // An alert tapped within half a minute of what it's about is about what's happening now: its moment stays
        // only until the live picture is up, then live shows by itself, with Replay a tap away. It took a second tap
        // on a small symbol to see who was still at the door. An older alert keeps its moment first, as before.
        .onChange(of: streams.status[camera.id], initial: true) { _, status in
            guard status == "Live", !showLive, let r = replay, settled != r.key, Date().timeIntervalSince(r.at) < 30 else { return }
            settled = r.key
            withAnimation(.smooth(duration: 0.25)) { showLive = true }
        }
        #endif
    }

    private func close() {
        #if os(iOS) || os(tvOS)
        // The card settles away before the cover closes.
        withAnimation(.easeOut(duration: 0.18)) { appeared = false }
        Task {
            try? await Task.sleep(nanoseconds: 170_000_000)
            if let onClose { onClose() } else { dismiss() }
        }
        #else
        // The Mac shows it over the window's own page, never in a sheet: closing it is putting that away. Nothing
        // else: while it fades out a second Esc or click landed here again, and `dismiss` closed the whole window.
        if streams.full == camera.id { withAnimation(.smooth(duration: 0.25)) { streams.full = nil } }
        #endif
    }

    #if os(macOS)
    /// The alert's picture, from what's already on this Mac (the alert's own picture, the clip or snapshot kept for it,
    /// or the small picture in it): nothing fetched, so it shows the moment the camera opens.
    private func loadAlertPicture() async {
        guard let r = streams.replay, r.camera == camera.id else { alertPicture = nil; return }
        // The whole picture this Mac alerted with first (kept full size for an hour): the alert's own picture is its
        // close-up, a few hundred pixels across, and it was drawn across the whole window while the stream started.
        let whole = CameraEventMedia.eventFile(r.key).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let kept = whole ?? r.media.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } ?? CameraEventMedia.cached(r.key)
        if let kept {
            if kept.pathExtension == "mp4" {
                if let frame = await CameraEventMedia.picture(kept, maxSide: 1280) {
                    alertPicture = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                    return
                }
            } else {
                // Read and decoded off the main thread, as the clip's frame is: made with NSImage here, the alert's
                // full-size picture was read and decoded on it as the camera opened.
                let file = kept
                let frame = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                    guard let src = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
                    return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
                }.value
                guard !Task.isCancelled else { return }
                if let frame {
                    alertPicture = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
                    return
                }
            }
        }
        // (A newer alert has taken over: its picture is its own load's to set.)
        guard !Task.isCancelled else { return }
        // With nothing for this alert, none: the picture of the alert before it stayed, under this one's words.
        if let t = r.thumb, let d = Data(base64Encoded: t), let img = NSImage(data: d) { alertPicture = img } else { alertPicture = nil }
    }
    #endif

    #if os(iOS) || os(tvOS)
    /// The alert this camera was opened from, if any.
    private var replay: CameraReplay? { streams.replay.flatMap { $0.camera == camera.id ? $0 : nil } }

    private var subtitle: String {
        if let r = replay, !showLive { return "\(r.title) · \(Self.when(r.at))" }
        return statusText
    }

    /// When an alert's moment was, as the camera's events say it: the time today, else with the day ("Yesterday, 7:34 PM").
    private static func when(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday, " + time }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()) + ", " + time
    }

    /// The dot by the status: red only while the picture is live (an older picture can be up while the stream starts
    /// again, and a red dot by "Reconnecting…" called it live).
    private var dotColor: Color {
        online && statusText == "Live" ? .red : .gray
    }

    /// The live picture's sound: on (if asked for) only while it's the picture shown. Under an alert's replay it played
    /// unseen, over the replay's silent clip.
    private func applySound(_ player: LivePlayer) {
        player.setMuted(muted || (replay != nil && !showLive))
    }

    /// A drag that begins mostly across an event's clip playing in the picture: the clip's (it moves through it,
    /// `ReplayClipView`), not the card's.
    private func acrossClip(_ t: CGSize) -> Bool {
        #if os(iOS)
        return clipOnCard != nil && abs(t.width) > abs(t.height)
        #else
        return false
        #endif
    }

    /// iPhone: the card's swipe down. Past a point (or flicked), it closes; short of it, it springs back. On the pane
    /// round the picture as before, and on the picture itself alongside the clip's own drag ([onPicture]): an event's
    /// clip has a drag of its own across it, which kept the pane's from ever starting there. Whichever hears a drag
    /// first decides it, once.
    private func cardSwipe(onPicture: Bool) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { v in
                if swipe?.start != v.startLocation {
                    swipe = (start: v.startLocation, mine: !(onPicture && acrossClip(v.translation)))
                }
                guard swipe?.mine == true else { return }
                drag = v.translation.height
            }
            .onEnded { v in
                guard let s = swipe else { return }
                swipe = nil
                if s.mine, v.translation.height > 110 || v.predictedEndTranslation.height > 260 { close() }
                else { withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { drag = 0 } }
            }
    }

    #if os(tvOS)
    /// Apple TV: how the picture stands, under the camera's name. Opened from an alert, it also says what the remote's
    /// Play/Pause button goes to (the live picture, or back to the alert's moment).
    private var tvStatus: String {
        guard replay != nil else { return subtitle }
        return subtitle + (showLive ? " · Play/Pause for Replay" : " · Play/Pause for Live")
    }

    /// Apple TV: the picture fills the screen, with the camera's name and how it stands at the top left. No card and
    /// no buttons to move between: Menu closes it, and when it was opened from an alert, Play/Pause goes between the
    /// alert's moment (shown first) and the live picture.
    private func tvBody(_ player: LivePlayer) -> some View {
        ZStack(alignment: .topLeading) {
            ZStack {
                Color.black
                // The live picture is under the alert's moment from the start (hidden by it), so Live is there at once.
                LiveWebView(player: player)
                if let r = replay, !showLive {
                    // (A new view for each event, as on the iPhone: a new alert's moment starts afresh.)
                    EventReplayView(replay: r) { withAnimation(.smooth(duration: 0.25)) { showLive = true } }
                        .id(r.key)
                }
            }
            .ignoresSafeArea()
            // A shade from the very top behind the name, so it reads on any scene.
            VStack(spacing: 0) {
                LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 260)
                Spacer(minLength: 0)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 6) {
                Text(camera.name).font(.system(size: 40, weight: .bold)).lineLimit(1)
                HStack(spacing: 10) {
                    if showLive || replay == nil {
                        Circle().fill(dotColor).frame(width: 12, height: 12)
                    }
                    Text(tvStatus).font(.system(size: 27, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.85))
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.4), radius: 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Fades in over the page (the cover itself comes without a slide), and out as it closes.
        .opacity(appeared ? 1 : 0)
        // The picture is what the remote is on (nothing marks it: there's nowhere else to go), so the remote's
        // Play/Pause and Menu buttons are heard here.
        .focusable()
        .focusEffectDisabled()
        .focused($onPicture)
        .onPlayPauseCommand {
            CameraAwake.pressed()
            guard replay != nil else { return }
            withAnimation(.smooth(duration: 0.25)) { showLive.toggle() }
        }
        // (Someone's at the remote: the screen stays on.)
        .onMoveCommand { _ in CameraAwake.pressed() }
        .onExitCommand { close() }
        .presentationBackground(.clear)
        .onAppear {
            onPicture = true
            withAnimation(.easeOut(duration: 0.25)) { appeared = true }
        }
    }
    #endif

    /// iPhone and iPad: the camera floats in the middle of the screen as one rounded picture over the dimmed, blurred
    /// app, with its name over the top of the picture and small controls in its corners. Tap outside it or swipe it
    /// down to close.
    private func phoneBody(_ player: LivePlayer) -> some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.45))
                .ignoresSafeArea()
                .opacity(appeared ? 1 : 0)
                .onTapGesture { close() }
            VStack(spacing: 0) {
                card(player)
                #if os(iOS)
                // The camera's last events in one pane of glass under the live picture, and nothing else: one tapped
                // plays where the live picture is (the alert's own replay), with Live a tap away. (The pane brings
                // its own space above it, so a camera with no events yet sits where it always did.)
                CameraEventsList(camera: camera.id) { event, file in
                    // (Its file can come after the camera has closed: then it's no replay for the next time it opens.)
                    guard streams.expanded == camera.id else { return }
                    streams.replay = CameraReplay(camera: camera.id, key: event.key, event: nil, clip: nil, title: event.title,
                                                  at: Date(timeIntervalSince1970: event.at), media: file)
                    // (Picked to be looked at: it doesn't give way to live by itself, however new.)
                    settled = event.key
                    // (Its file can come after Full Screen was tapped: that closes, for the event on the card under it.)
                    fullScreen = false
                    withAnimation(.smooth(duration: 0.25)) { showLive = false }
                }
                #endif
            }
                #if os(tvOS)
                // Apple TV: a camera not opened from an alert has no button on it (see `card`), so the picture itself is
                // what the remote is on: nothing shows for it, and a click does nothing. Menu closes the camera from
                // it as it does from a button. (With nothing at all here for the remote to be on, Menu may never be
                // heard here.) Opened from an alert, its Live and Replay button is.
                .focusable(replay == nil)
                .focusEffectDisabled(replay == nil)
                #endif
                .padding(.horizontal, 14)
                .offset(y: max(0, drag))
                .scaleEffect(appeared ? 1 : 0.92)
                .opacity(appeared ? 1 : 0)
                .gesture(cardSwipe(onPicture: false))
        }
        .presentationBackground(.clear)
        .onAppear { withAnimation(.spring(response: 0.42, dampingFraction: 0.82)) { appeared = true } }
        // Live shown or the replay: the live picture's sound only with the live picture.
        .onChange(of: showLive) { _, _ in applySound(player) }
        // (An event picked from the list while live was the picture comes without that changing: the camera opened
        // from its tile, whose live sound played on over the event. Only while the camera is up: closing it takes
        // its replay away after its sound is turned off, and that stays off.)
        .onChange(of: replay?.key) { _, _ in if noted { applySound(player) } }
        .fullScreenCover(isPresented: $fullScreen, onDismiss: { reattach += 1 }) {
            CameraFullScreen(camera: camera, player: player, muted: $muted)
                // Over the camera's view, which stays in place underneath (a plain cover takes the view under it off
                // the screen: the camera was taken for closed, muted, its replay dropped, the tiles started again, and
                // two minutes on the stream the full screen showed was let go).
                .presentationBackground(.black)
        }
    }

    private func card(_ player: LivePlayer) -> some View {
        ZStack {
            // One picture: opened from an alert, the event first (its clip or picture); with nothing to replay, live.
            if let r = replay, !showLive {
                ZStack {
                    // The live picture connects underneath meanwhile (hidden by the replay), so Live is ready at once.
                    // (No touches for the pictures: a swipe down on them closes the card, as anywhere on it.)
                    LiveWebView(player: player, big: true).id(reattach).allowsHitTesting(false)
                    // (A new view for each event: one picked from the list under the picture starts afresh, with
                    // nothing of the event before it.)
                    #if os(iOS)
                    // Its clip, once it's playing, is what the card's Full Screen button opens.
                    EventReplayView(replay: r, none: { withAnimation(.smooth(duration: 0.25)) { showLive = true } },
                                    clipShown: { clip, up in
                                        if up { clipOnCard = clip } else if clipOnCard === clip { clipOnCard = nil }
                                    })
                        .id(r.key)
                    #else
                    EventReplayView(replay: r) { withAnimation(.smooth(duration: 0.25)) { showLive = true } }
                        .id(r.key)
                    #endif
                }
            } else if fullScreen {
                Color.black
            } else {
                LiveWebView(player: player, big: true).id(reattach).allowsHitTesting(false)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        #if os(iOS)
        // A swipe down on the picture closes the card, alongside the drag across an event's clip (`cardSwipe`). (Not
        // on the name or the buttons over it: those are the pane's, as before.)
        .simultaneousGesture(cardSwipe(onPicture: true))
        #endif
        // The name over the top of the picture, on a soft shade so it reads on any scene.
        .overlay(alignment: .top) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(camera.name).font(.headline).lineLimit(1)
                    HStack(spacing: 5) {
                        if showLive || replay == nil {
                            Circle().fill(dotColor).frame(width: 6, height: 6)
                        }
                        Text(subtitle).font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .foregroundStyle(.white.opacity(0.85))
                }
                Spacer(minLength: 0)
                // Not on Apple TV: Menu on the remote closes the camera, and this was one more place for the remote
                // to stop.
                #if !os(tvOS)
                GlassCircle(symbol: "xmark", size: 30) { close() }
                    .accessibilityLabel("Close")
                #endif
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 22)
            .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom))
            .shadow(color: .black.opacity(0.3), radius: 2)
        }
        // The controls, small in the bottom corner.
        .overlay(alignment: .bottomTrailing) {
            HStack(spacing: 8) {
                if replay != nil {
                    #if os(iOS)
                    // In words (it was a small symbol nobody took for a button).
                    Button(showLive ? "Replay" : "Live") {
                        settled = replay?.key
                        withAnimation(.smooth(duration: 0.25)) { showLive.toggle() }
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
                    #else
                    GlassCircle(symbol: showLive ? "gobackward" : "dot.radiowaves.left.and.right", size: 30) {
                        withAnimation(.smooth(duration: 0.25)) { showLive.toggle() }
                    }
                    .accessibilityLabel(showLive ? "Replay" : "Live")
                    #endif
                }
                // Apple TV's cameras are pictures without sound: no sound button there (it did nothing). And no Full
                // Screen: the picture takes most of the screen there already, so it was only a stop for the remote.
                #if !os(tvOS)
                GlassCircle(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 30) {
                    muted.toggle(); applySound(player)
                }
                .accessibilityLabel(muted ? "Turn Sound On" : "Turn Sound Off")
                if showLive || replay == nil {
                    GlassCircle(symbol: "arrow.up.left.and.arrow.down.right", size: 30) { fullScreen = true }
                        .accessibilityLabel("Full Screen")
                } else if let clip = clipOnCard {
                    // An event's clip playing: the system's player, from where the clip is.
                    GlassCircle(symbol: "arrow.up.left.and.arrow.down.right", size: 30) {
                        // (Opened to be watched: it doesn't give way to live by itself, which closed the player.)
                        settled = replay?.key
                        clip.openFullScreen()
                    }
                        .accessibilityLabel("Full Screen")
                }
                #endif
            }
            .padding(10)
        }
        .environment(\.colorScheme, .dark)
        .background(Color.black)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
        // Its shadow cast by a plain card of its shape behind it: the same shadow (the card is opaque). Cast by the card
        // itself, it was worked out off screen again for every frame of the live picture.
        .background {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.black)
                .shadow(color: .black.opacity(0.45), radius: 30, y: 14)
        }
    }
    #endif
}

#if os(iOS) || os(tvOS)
/// Holds the screen on while a camera is open (the iPhone's auto-lock, and the Apple TV's screen saver with nothing
/// pressed on the remote for a few minutes, came up over the picture), and lets it sleep again as it would once every
/// open camera has closed. Apple TV: also twenty minutes after the remote was last pressed, so a camera left open
/// doesn't keep the TV's screen on all night.
@MainActor
enum CameraAwake {
    private static var holds = 0
    #if os(tvOS)
    private static var lapse: Task<Void, Never>?
    #endif

    static func hold() {
        holds += 1
        UIApplication.shared.isIdleTimerDisabled = true
        #if os(tvOS)
        pressed()
        #endif
    }

    static func release() {
        guard holds > 0 else { return }
        holds -= 1
        guard holds == 0 else { return }
        #if os(tvOS)
        lapse?.cancel(); lapse = nil
        #endif
        mayRest()
    }

    /// The screen may sleep again. Apple TV: not under a film that's open (its player keeps the screen on while it plays,
    /// and the value it had before the camera opened was the film's from then: put back, it kept the screen saver away
    /// for good once that film had ended). The iPhone's film player keeps its screen on by itself.
    private static func mayRest() {
        #if os(tvOS)
        UIApplication.shared.isIdleTimerDisabled = NativePlayer.shared.isOpen
        #else
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }

    #if os(tvOS)
    /// A press on the remote while a camera is open: twenty minutes more.
    static func pressed() {
        guard holds > 0 else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        lapse?.cancel()
        lapse = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000_000)
            guard !Task.isCancelled, holds > 0 else { return }
            mayRest()
        }
    }
    #endif
}
#endif

#if os(iOS) || os(tvOS)
typealias StageView = UIView
#else
typealias StageView = NSView
#endif

#if !os(tvOS)
/// One camera's WebRTC session: the web view makes the offer, Google answers through Device Access, and
/// it's renewed every four minutes (Google ends it after five). If it drops, it reconnects by itself.
@MainActor
final class LivePlayer: NSObject, WKNavigationDelegate {
    /// The page's web view, made only when the page is needed. The native player is tried first for every stream (and
    /// plays nearly all of them), and a web view made for each camera as Home opened held the screen up: several in a
    /// row on the main thread, a second in all on an iPhone.
    private var madeWeb: WKWebView?
    /// The stage shows the native picture (a web view made later starts hidden then).
    private var showingNative = false
    private var web: WKWebView {
        if let w = madeWeb { return w }
        let config = WKWebViewConfiguration()
        #if os(iOS) || os(tvOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        let w = WKWebView(frame: .zero, configuration: config)
        #if os(iOS) || os(tvOS)
        w.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #else
        w.autoresizingMask = [.width, .height]
        #endif
        w.frame = surface.bounds
        // Over the native picture, as when it was made first.
        surface.addSubview(w)
        // A weak go-between, so the page doesn't keep the player alive forever.
        let proxy = ScriptProxy(self)
        config.userContentController.add(proxy, name: "offer")
        config.userContentController.add(proxy, name: "state")
        w.navigationDelegate = self
        #if os(iOS) || os(tvOS)
        w.isOpaque = false
        w.backgroundColor = .black
        w.scrollView.isScrollEnabled = false
        #endif
        w.isHidden = showingNative
        madeWeb = w
        return w
    }
    /// What's put on screen (a tile, the big view, the Mac's off-screen window): the native picture, or the web page.
    let surface: PictureStage
    /// The native player, tried first for each stream; the web page takes over by itself if it doesn't go live.
    private lazy var native: NativeRTC = {
        let n = NativeRTC()
        n.cameraID = camera.id
        n.onState = { [weak self] s in self?.received("state", s) }
        n.onSize = { [weak self] size in self?.surface.videoSize = size }
        return n
    }()
    private var usingNative = false
    /// The native player didn't work for this camera: the web page plays it until then (`fallBack`), and the native one
    /// is tried again after. It was the web page until the app restarted, which has none of the native player's checks
    /// (that its picture is still coming, how old its frame is) nor its last few seconds for an alert: a first connect
    /// that failed in a moment's network trouble left the camera without them for the rest of the run.
    private var webUntil: Date?
    /// How long the next fall back to the web page lasts: ten minutes, twice that each time the native player fails again
    /// before it has played (an hour at most).
    private var webFor: TimeInterval = 600
    /// On the web page for now.
    private var nativeOff: Bool { webUntil.map { Date() < $0 } ?? false }
    /// The native player has played this camera live: a failure after that is the network's (the router restarting),
    /// so it starts again natively, not on the web page (which has no check that its picture is still coming).
    private var nativeWorked = false
    /// The native player's failures in a row before it has played this camera: the web page takes over at the second
    /// (one failure on a phone's network was often only the network's, and the page did no better).
    private var nativeMisses = 0
    /// The wait for the native connection's first frame, before "Live" is said (`liveOnFirstFrame`).
    private var firstFrame: Task<Void, Never>?
    /// Sound was asked for (the web page needs telling again when it takes over).
    private var soundOn = false
    private var nativeWatch: Task<Void, Never>?
    /// The native player can be turned off for every camera (defaults on).
    static var nativeEnabled: Bool { UserDefaults.standard.object(forKey: "camera.native") as? Bool ?? true }
    /// Kept current by CameraStreams (name, and whether Google can reach it).
    var camera: NestCameras.Camera
    var onStatus: ((String) -> Void)?
    private var session: String?
    private var running = false
    private var live = false
    private var work: Task<Void, Never>?
    private var renew: Task<Void, Never>?
    private var retry: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    /// From each start until its offer is made (`watchOffer`).
    private var offerWatch: Task<Void, Never>?
    /// When Google's stream ends unless it's renewed (its start's and each renewal's answer say), and the wait for it.
    private var expiresAt: Date?
    private var expiry: Task<Void, Never>?
    /// While it's live: whether the picture keeps coming (`watchFrames`).
    private var frameWatch: Task<Void, Never>?
    private var failures = 0
    /// Google's last answer was that the camera is offline (it's tried again every minute, quietly).
    private var offline = false
    /// When this start began, for the stage times in the log (Console: subsystem com.woodruff.family, category camera).
    private var startedAt: Date?
    /// Each start's number: what an earlier start brings back after a restart (an offer that failed as the restart
    /// closed its connection) isn't taken for this one's.
    private var starts = 0
    private static let log = Logger(subsystem: "com.woodruff.family", category: "camera")
    var isRunning: Bool {
        #if os(iOS)
        return wanted || running
        #else
        return running
        #endif
    }
    /// Google's stream runs, or waits to try again.
    var usesGoogle: Bool { running || retry != nil }
    /// Google's stream is live.
    var googleLive: Bool { live }
    /// It failed and is waiting to try again (`reconnect`): whoever keeps it playing leaves it to that.
    var isRetrying: Bool { retry != nil }
    /// When the stream last started.
    var lastStart: Date? { startedAt }

    /// What Google's stream says of itself. iPhone and iPad: put together with how the Mac Studio's picture stands, and
    /// looked at again (`reconsider`) a moment later, never from inside the change that said it.
    private func say(_ s: String) {
        #if os(iOS)
        googleSaid = s
        guard wanted else { return }
        publish(Date())
        reconsiderSoon()
        #else
        onStatus?(s)
        #endif
    }

    /// When each step of the current start happened (for the breakdown of the first camera each launch).
    private var marks: [String: Date] = [:]
    private static var reportedBreakdown = false

    private func stage(_ what: String) {
        marks[what] = Date()
        guard let t = startedAt else { return }
        Self.log.notice("\(self.camera.name, privacy: .public): \(what, privacy: .public) after \(String(format: "%.1f", Date().timeIntervalSince(t)), privacy: .public)s")
    }

    /// The first camera to go live each launch: how long each step took, into this device's diagnostics (which sync
    /// to the Macs' log), so the iPhone's own timings can be read there.
    private func reportBreakdown() {
        guard !Self.reportedBreakdown, let t0 = marks["start"] else { return }
        Self.reportedBreakdown = true
        func at(_ k: String) -> Double? { marks[k].map { $0.timeIntervalSince(t0) } }
        let offer = at("offer ready"), answered = at("Google answered"), live = Date().timeIntervalSince(t0)
        var parts: [String] = []
        if let offer { parts.append(String(format: "offer %.1f", offer)) }
        if let offer, let answered { parts.append(String(format: "Google %.1f", answered - offer)) }
        if let answered { parts.append(String(format: "connect %.1f", live - answered)) }
        parts.append(String(format: "total %.1f s", live))
        let line = "\(camera.name): " + parts.joined(separator: ", ") + (usingNative ? " (native)" : " (web)")
        Diagnostics.shared.noteTiming(line)
    }

    init(camera: NestCameras.Camera) {
        self.camera = camera
        surface = PictureStage(frame: .zero)
        super.init()
        #if os(iOS) || os(tvOS)
        surface.backgroundColor = .black
        surface.clipsToBounds = true
        #else
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor.black.cgColor
        surface.layer?.masksToBounds = true
        // The native picture is drawn only while the stage is in a window that can be seen (`NativeRTC.screenChanged`).
        surface.onWindowChange = { [weak self] in self?.stageMoved() }
        #endif
    }

    #if os(macOS)
    /// The stage went into a window, or out of one (the far-off one the cameras play in while no window shows them).
    private func stageMoved() {
        if usingNative { native.screenChanged() }
    }
    #endif

    /// Starts the stream unless it's already running. iPhone and iPad: the camera is wanted on screen, and what plays
    /// (the Mac Studio's picture, Google's stream, or both) is worked out from there (`reconsider`).
    func start() {
        #if os(iOS)
        if !wanted {
            wanted = true
            said = nil
            shareFreshSince = nil
            // The wait for the Mac's picture counts from now (left from before, it looked long overdue, and the tile
            // started Google's stream for the second before the Mac's picture came: a command for nothing).
            shareTryingSince = nil
            lastFreshArrival = nil
            ticking()
        } else if retry != nil {
            // Asked again while Google's stream waits to try again (the network came back): it tries now, if wanted.
            retry?.cancel(); retry = nil
        }
        reconsider()
        #else
        beginGoogle()
        #endif
    }

    /// Google's stream starts, unless it's already running.
    private func beginGoogle() {
        guard !running else { return }
        retry?.cancel(); retry = nil
        running = true
        live = false
        starts += 1
        startedAt = Date()
        marks = [:]
        expiresAt = nil
        #if os(iOS)
        rtcFirstSeen = nil
        #endif
        stage("start")
        say(offline ? "Offline" : "Starting…")
        watchOffer()
        // A connection of the other player's goes first: one that dropped is left open for the next start to close
        // (`reconnect`), and only the same player's start closes it. (Left open, the page's would also have spoken for
        // the native player: its "failed" taken for the native one's.)
        if Self.nativeEnabled && !nativeOff {
            // Back on the native player after the web page's while: the page goes, with its process (it could end
            // later, and that was taken for this stream's trouble).
            if madeWeb != nil { dropWeb() }
            startNative()
            return
        }
        if usingNative { native.sound = false; native.stop() }
        usingNative = false
        show(native: false)
        // The page stays loaded between streams: starting again is a fresh connection in it, not a new page (quicker).
        if pageLoaded { web.evaluateJavaScript("start()") } else {
            web.loadHTMLString(Self.page, baseURL: URL(string: "https://localhost/"))
            pageLoaded = true
        }
    }

    /// The player's page has been loaded (it starts its first stream as it loads).
    private var pageLoaded = false

    /// The web page let go of for good (made again if it's needed again): its messages first, so nothing it still says
    /// is taken for the native player's.
    private func dropWeb() {
        guard let w = madeWeb else { return }
        w.configuration.userContentController.removeAllScriptMessageHandlers()
        w.navigationDelegate = nil
        w.evaluateJavaScript("stop()")
        w.removeFromSuperview()
        madeWeb = nil
        pageLoaded = false
    }

    /// The native player's start: its offer goes to Google the same way as the page's.
    private func startNative() {
        usingNative = true
        native.sound = soundOn
        show(native: true)
        stage("native start")
        nativeWatch?.cancel()
        let mine = starts
        Task { [weak self] in
            // The native player's engine is made off the main thread (`NativeRTC.prewarm`, which a camera's first start
            // can come before): the offer, made on the main thread, waits for it here.
            await Task.detached(priority: .userInitiated) { _ = NativeRTC.factory }.value
            guard let self, self.starts == mine, self.running, self.usingNative else { return }
            do {
                let sdp = try await self.native.offer()
                guard self.starts == mine, self.running, self.usingNative else { return }
                self.received("offer", sdp)
            } catch {
                // Only this start's own failure: an earlier one's offer fails as a restart (or a pause) closes it.
                guard self.starts == mine, self.running, self.usingNative else { return }
                self.fallBack("no offer: \(error.localizedDescription)")
            }
        }
    }

    /// The native player gave up on this camera: the web page plays it for a while (`webUntil`).
    private func fallBack(_ why: String) {
        guard usingNative else { return }
        // The first failure before it has ever played: tried natively again, once (on a phone's network one failure was
        // often the network's, and the page did no better).
        nativeMisses += 1
        if nativeMisses < 2, running {
            Self.log.notice("\(self.camera.name, privacy: .public): native player failed (\(why, privacy: .public)): trying it again")
            nativeWatch?.cancel()
            say("Reconnecting…")
            reconnect()
            return
        }
        nativeMisses = 0
        Self.log.notice("\(self.camera.name, privacy: .public): native player off for \(Int(self.webFor / 60), privacy: .public) min (\(why, privacy: .public)), using the web player")
        webUntil = Date().addingTimeInterval(webFor)
        webFor = min(3600, webFor * 2)
        usingNative = false
        nativeWatch?.cancel()
        native.sound = false   // the web page plays it from here (told again once it's live)
        native.stop()
        show(native: false)
        work?.cancel(); renew?.cancel(); watchdog?.cancel()
        session = nil
        if running { running = false; beginGoogle() }
    }

    /// Which picture the stage shows.
    private func show(native on: Bool) {
        let v = native.view
        if on && v.superview !== surface {
            v.frame = surface.bounds
            #if os(iOS) || os(tvOS)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // Under the page's web view when there is one (it's made only when the page is needed).
            if let w = madeWeb { surface.insertSubview(v, belowSubview: w) } else { surface.addSubview(v) }
            #else
            if let w = madeWeb { surface.addSubview(v, positioned: .below, relativeTo: w) } else { surface.addSubview(v) }
            #endif
            surface.picture = v
        }
        v.isHidden = !on
        showingNative = on
        madeWeb?.isHidden = on
        #if os(macOS)
        if on { native.screenChanged() }
        #endif
    }

    /// Starts over with a fresh stream.
    func restart() { pause(); start() }

    /// Google's stream alone starts over (iPhone and iPad: if it's still wanted).
    private func restartGoogle() {
        stopGoogle()
        #if os(iOS)
        reconsider()
        #else
        beginGoogle()
        #endif
    }

    /// Lets the stream go without a command to Google (it ends by itself within five minutes). iPhone and iPad: the
    /// Mac's picture stops coming too (its last stays on the stage).
    func pause() {
        #if os(iOS)
        if wanted { openEnded(Date()) }
        wanted = false
        tick?.cancel(); tick = nil
        madeShare?.stop()
        shareFreshSince = nil
        said = nil
        #endif
        stopGoogle()
    }

    /// Google's stream let go (without a command to Google).
    private func stopGoogle() {
        // Dropped and waiting to try again: `reconnect` leaves its connection for the next start to close, and none comes
        // now. Closed here too, or it stayed open (still gathering, and one only "disconnected" could even come back and
        // play into a view nobody sees) until the camera next started.
        let waiting = !running && retry != nil
        retry?.cancel(); retry = nil
        watchdog?.cancel(); watchdog = nil
        offerWatch?.cancel(); offerWatch = nil
        expiry?.cancel(); expiry = nil
        if waiting { closeConnection() }
        guard running else { return }
        running = false
        live = false
        work?.cancel(); renew?.cancel(); nativeWatch?.cancel(); stills?.cancel(); frameWatch?.cancel(); firstFrame?.cancel()
        session = nil
        expiresAt = nil
        closeConnection()
    }

    /// Closes the connection of the player in use (either close does nothing to one that's closed already).
    private func closeConnection() {
        if usingNative { native.stop() } else { madeWeb?.evaluateJavaScript("stop()") }
    }

    /// For good: no more page or messages.
    func close() {
        pause()
        native.sound = false
        native.stop()
        pageLoaded = false
        madeWeb?.configuration.userContentController.removeAllScriptMessageHandlers()
        madeWeb?.navigationDelegate = nil
    }

    func setMuted(_ m: Bool) {
        soundOn = !m
        // The native player has sound of its own (on the iPhone, speaker only: the microphone is never opened). The page
        // is told as well, whichever plays: it kept its sound on while the native player had it, and played it again
        // when it took over.
        if usingNative { native.sound = !m }
        madeWeb?.evaluateJavaScript("setMuted(\(m))")
    }

    /// Dropped: try again after a wait that grows each time it fails (5 s up to a minute), or a set wait.
    private func reconnect(after fixed: UInt64? = nil) {
        guard running else { return }
        running = false
        live = false
        work?.cancel(); renew?.cancel(); watchdog?.cancel(); frameWatch?.cancel(); offerWatch?.cancel(); expiry?.cancel()
        firstFrame?.cancel()
        session = nil
        expiresAt = nil
        #if os(iOS)
        rtcFirstSeen = nil
        #endif
        failures += 1
        stage("reconnecting (failure \(failures))")
        // Quick at first (a passing hiccup), slower if it keeps failing: 1, 3, 6, 12, 24 seconds, then a minute.
        let quick: [UInt64] = [1, 3, 6, 12, 24]
        let wait = fixed ?? (failures <= quick.count ? quick[failures - 1] : 60)
        retry?.cancel()
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.retryGoogle()
        }
    }

    /// The wait after a failure is over: Google's stream starts again (iPhone and iPad: if it's still wanted).
    private func retryGoogle() {
        #if os(iOS)
        retry = nil
        reconsider()
        #else
        start()
        #endif
    }

    /// A start whose offer never comes (the page's script stuck, the native engine not answering) is tried again after
    /// 12 s, the native player handing over to the web page if it has never played this camera: never "Starting…" for
    /// good with nothing happening.
    private func watchOffer() {
        offerWatch?.cancel()
        let mine = starts
        offerWatch = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !Task.isCancelled, self.running, self.starts == mine, self.marks["offer ready"] == nil else { return }
            Self.log.notice("\(self.camera.name, privacy: .public): no offer 12 s after the start: started again")
            if self.usingNative, !self.nativeWorked { self.fallBack("no offer in 12 s"); return }
            self.say("Reconnecting…")
            self.reconnect()
        }
    }

    /// Google's stream ends at its expiry unless it's renewed first: one that gets there unrenewed (its renewals refused
    /// again and again) starts over right then, rather than once 20 s without a picture have shown it stopped.
    private func watchExpiry() {
        expiry?.cancel(); expiry = nil
        guard let end = expiresAt else { return }
        let mine = starts
        expiry = Task { [weak self] in
            let wait = end.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            guard let self, !Task.isCancelled, self.running, self.starts == mine,
                  let e = self.expiresAt, e.timeIntervalSinceNow < 0.5 else { return }
            Self.log.notice("\(self.camera.name, privacy: .public): Google's stream ran out before it was renewed: started again")
            self.stage("ran out unrenewed")
            self.restartGoogle()
        }
    }

    // The web page's process was ended by the system: start again.
    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor in
            self.pageLoaded = false
            // (Not a native stream's trouble: the page wasn't playing it.)
            guard self.running, !self.usingNative else { return }
            self.say("Reconnecting…")
            self.reconnect()
        }
    }

    private var stills: Task<Void, Never>?

    /// While the picture is live, a still of it a few seconds in and then every two minutes: for the camera's tile
    /// next time it connects, and on the iPhone for the TVs & Cameras widget.
    private func keepStills() {
        stills?.cancel()
        stills = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            while let self, !Task.isCancelled, self.live, self.running {
                self.saveStill()
                try? await Task.sleep(nanoseconds: 120_000_000_000)
            }
        }
    }

    /// While it's live (the native player): a stream that stays connected but stops sending pictures is started again.
    /// Nothing noticed one: it stayed "live" with its last frame from the afternoon, which went out as the camera's
    /// picture now (the widget at a quarter to ten at night showed the drive in daylight).
    private func watchFrames() {
        frameWatch?.cancel()
        guard usingNative else { return }
        // A new stream has no frame until its first comes: it has the same time from going live to send one. (A camera
        // slower than ten seconds to send its first picture was started again every twelve seconds or so, for ever.)
        let liveAt = Date()
        frameWatch = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard let self, !Task.isCancelled, self.running, self.live, self.usingNative else { return }
                let quiet = Date().timeIntervalSince(max(self.native.lastFrameAt, liveAt))
                guard quiet > 20 else { continue }
                Self.log.notice("\(self.camera.name, privacy: .public): no picture for \(Int(quiet), privacy: .public) s while live: started again")
                self.say("Reconnecting…")
                self.reconnect()
                return
            }
        }
    }

    /// The native connection is up: "Live" is said once a frame of it is on screen (looked for every 50 ms, then, after
    /// three seconds without one, every quarter of a second until the frame watch starts it over). While it waits it
    /// says what it said before ("Starting…"). (iPhone and iPad: on screen as the app's own view counts it,
    /// `NativeRTC.lastPictureAt`. It was a frame that had come: every frame came, and none was drawn.)
    private func liveOnFirstFrame() {
        firstFrame?.cancel()
        let mine = starts, since = startedAt ?? .distantPast, began = Date()
        firstFrame = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.running, self.live, self.usingNative, self.starts == mine else { return }
                let at = self.native.lastPictureAt
                if at > since, Date().timeIntervalSince(at) < 1 { self.say("Live"); return }
                let quick = Date().timeIntervalSince(began) < 3
                try? await Task.sleep(nanoseconds: quick ? 50_000_000 : 250_000_000)
            }
        }
    }

    var isLive: Bool {
        #if os(iOS)
        return live || CameraPlan.isFresh(shareShot, now: Date())
        #else
        return live
        #endif
    }

    #if os(macOS)
    /// When the native player's latest frame came, while it's live (nil from the web page: it doesn't say).
    var lastFrameTime: Date? { usingNative && live ? native.lastFrameAt : nil }
    #endif

    /// The video's current frame as a JPEG at most 480 pixels across, drawn into a canvas in the page (a snapshot of
    /// the web view can miss the video). Nil before the first frame.
    func frameJPEG(maxSide: Int = 480) async -> Data? {
        if usingNative { return await native.frameJPEG(maxSide: maxSide) }
        let js = """
        (() => { const v = document.querySelector('video'); if (!v || !v.videoWidth) return null;
          const k = Math.min(1, \(maxSide) / Math.max(v.videoWidth, v.videoHeight)); const c = document.createElement('canvas');
          c.width = Math.round(v.videoWidth * k); c.height = Math.round(v.videoHeight * k);
          c.getContext('2d').drawImage(v, 0, 0, c.width, c.height); return c.toDataURL('image/jpeg', 0.75); })()
        """
        guard let page = madeWeb, let url = try? await page.evaluateJavaScript(js) as? String, let comma = url.firstIndex(of: ","),
              let jpeg = Data(base64Encoded: String(url[url.index(after: comma)...])), jpeg.count > 1000 else { return nil }
        return jpeg
    }

    #if os(macOS)
    /// The picture's last few seconds (kept on the Mac that sends the family's alerts); none from the web page.
    func moments(since: Date) -> [FrameGrabber.Moment] { usingNative ? native.moments(since: since) : [] }
    #endif

    private func saveStill() {
        let cam = camera
        Task { @MainActor in
            guard let jpeg = await frameJPEG() else { return }
            #if os(macOS)
            let large = await frameJPEG(maxSide: 1280)
            // Decoded off the main thread, as the stills kept from last time are (`CameraStreams.init`): made with
            // NSImage from its bytes, it was decoded on the main thread as its tile drew.
            // (The larger one when there is one: the 480-pixel picture was drawn across the whole window while a
            // camera started. The widget still gets the small one.)
            let shownBytes = large ?? jpeg
            let cg = await Task.detached(priority: .utility) { () -> CGImage? in
                guard let src = CGImageSourceCreateWithData(shownBytes as CFData, nil) else { return nil }
                return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
            }.value
            let image = cg.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            CameraStreams.shared.keepStill(cam, jpeg, image: image, large: large)
            #else
            // Decoded off the main thread: made from its bytes there, the picture was decoded on it as its tile drew.
            let image = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let i = UIImage(data: jpeg) else { return nil }
                return i.preparingForDisplay() ?? i
            }.value
            CameraStreams.shared.keepStill(cam, jpeg, image: image)
            #endif
            #if os(iOS) || os(tvOS)
            // The widgets' copy (their list, shared with the alerts' extension, and the picture) is written off the
            // main thread too. The camera widgets reload now if they haven't for a minute, otherwise a moment later (so
            // the latest picture always gets there).
            Task.detached(priority: .utility) {
                let now = PhoneWidgetShare.saveCamera(id: cam.id, name: cam.name, doorbell: cam.doorbell, jpeg: jpeg)
                await MainActor.run { if now { PhoneWidgetSync.reloadCameras() } else { PhoneWidgetSync.camerasChanged() } }
            }
            #endif
        }
    }

    /// A message from the web page. Its offer goes to Google only for a start of the page's own: one it made while
    /// nothing was starting (it starts a connection as it loads), or while the native player plays, is stopped there
    /// (it was sent to Google as the native player's, or stayed open). What it says of its state counts only while
    /// it's the player.
    func fromPage(_ name: String, _ body: String) {
        guard running, !usingNative else {
            if name == "offer" { madeWeb?.evaluateJavaScript("stop()") }
            return
        }
        received(name, body)
    }

    func received(_ name: String, _ body: String) {
        if name == "state" {
            // A page being let go still reports ("closed"…): only a running stream speaks.
            guard running else { return }
            // The native player failed before it was ever live: the web page takes over. (Once it has played this
            // camera, a failure is the network's: it starts again, below, as any other does.)
            if body == "failed", usingNative, !live, !nativeWorked { fallBack("failed"); return }
            if body != "Live" && body != "Starting…" { stage("\(usingNative ? "native" : "web"): \(body)") }
            if body == "failed" { say("Reconnecting…"); reconnect(); return }
            if body == "Live" {
                stage(usingNative ? "live (native)" : "live")
                reportBreakdown()
                if usingNative { nativeWorked = true; nativeMisses = 0; webFor = 600 }
                live = true; failures = 0; offline = false; watchdog?.cancel(); nativeWatch?.cancel(); offerWatch?.cancel(); keepStills(); watchFrames()
                // The page's sound as asked for (on or off: it kept what it had before the native player took over).
                if !usingNative { web.evaluateJavaScript("setMuted(\(!soundOn))") }
                // The native connection is up, but its picture may not be yet: "Live" once its first frame has come.
                // (Said at the connection, a tile went black under "Live" until the picture came.) The page says it
                // only once its video plays.
                if usingNative { liveOnFirstFrame(); return }
            }
            // While it's known offline, the page's "Starting…" doesn't replace "Offline".
            if offline && body == "Starting…" { return }
            if body == "Reconnecting…", live {
                // Was live and dropped ("disconnected"): WebRTC may come back by itself; if not in 8 s, start over.
                live = false
                watchdog?.cancel()
                watchdog = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    guard let self, !Task.isCancelled, self.running, !self.live else { return }
                    self.reconnect()
                }
            }
            say(body)
            return
        }
        guard running else { return }
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            do {
                if !self.offline { self.say("Starting…") }
                self.stage("offer ready")
                #if os(iOS) || os(macOS)
                // Refused (Google allows the family only so many camera commands a minute): said, while it's tried
                // again. (Said only on an iPhone and only at the second refusal, eight seconds on: until then, and
                // always on a Mac, it read "Starting…" as if nothing were wrong.)
                let refused: (() -> Void)? = { [weak self] in self?.say(LivePlayer.googleBusy) }
                #else
                let refused: (() -> Void)? = nil
                #endif
                let (answer, s, expires) = try await NestCameras.shared.startStream(self.camera, offer: body, refused: refused)
                self.stage("Google answered")
                #if os(macOS)
                NetworkExhaustion.worked()
                #endif
                guard self.running, !Task.isCancelled else { return }
                self.offline = false
                self.say("Starting…")
                self.session = s
                self.expiresAt = expires
                let js = (try? String(data: JSONSerialization.data(withJSONObject: [answer]), encoding: .utf8)) ?? "[\"\"]"
                if self.usingNative {
                    // Not live 8 seconds after Google's answer: the web page takes over for this camera, or, once the
                    // native player has played it, it starts again. (Counted from the answer, not the start: the wait
                    // for Google, whose commands go two seconds apart, isn't the player's. Watched from before the
                    // answer goes in: one that never finished going in left it "Starting…" with nothing watching.)
                    self.nativeWatch?.cancel()
                    self.nativeWatch = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        guard let self, !Task.isCancelled, self.running, self.usingNative, !self.live else { return }
                        if self.nativeWorked {
                            self.stage("native: not live 8 s after Google answered")
                            self.say("Reconnecting…")
                            self.reconnect()
                            return
                        }
                        self.fallBack("not live 8 s after Google answered")
                    }
                    do { try await self.native.answer(answer) } catch {
                        // Not when a pause or restart closed the connection meanwhile: that's no failure of the player.
                        if !Task.isCancelled, self.running { self.fallBack("answer: \(error.localizedDescription)") }
                        return
                    }
                    // (Let go while the answer went in: see below.)
                    guard self.running, !Task.isCancelled else { return }
                } else {
                    _ = try? await self.web.evaluateJavaScript("answer(\(js)[0])")
                }
                // Let go while the answer went in (a tile back on the Mac's picture, a pause): nothing more for this
                // start, whose renewals and watchdogs would otherwise act on the next one's.
                guard self.running, !Task.isCancelled else { return }
                self.keepAlive()
                // Not live within 15 seconds of Google's answer: start over.
                self.watchdog?.cancel()
                self.watchdog = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    guard let self, !Task.isCancelled, self.running, !self.live else { return }
                    self.say("Reconnecting…")
                    self.reconnect()
                }
            } catch is CancellationError {
            } catch is NestCameras.Offline {
                // Let go meanwhile (a pause, a restart): nothing to say for this start.
                guard !Task.isCancelled, self.running else { return }
                // Off or off the Wi‑Fi: say so (no spinner). The camera is marked offline (its tile says so, and a tap
                // asks Google again), and its stream isn't asked for again until the list says it's back.
                self.offline = true
                self.failures = 0
                self.say("Offline")
                self.reconnect(after: 60)
                NestCameras.shared.streamOffline(self.camera.id)
            } catch {
                // Let go by a pause or a restart (its request to Google is cancelled with it): nothing failed, and the
                // start a restart has just begun is left to go on. (Only then: a request cancelled for any other reason
                // left the camera on "Starting…" with nothing to start it again.)
                if Task.isCancelled { return }
                // Only a sign-in problem is worth words; anything else (Google busy, no internet) just retries.
                let m = error.localizedDescription
                // In the log, why (it said only "reconnecting" for hours while every connection was being refused).
                Self.log.notice("\(self.camera.name, privacy: .public): couldn’t start (\(m, privacy: .public))")
                #if os(macOS)
                NetworkExhaustion.failed(error)
                #endif
                self.say(m.contains("Connect") || m.contains("refused access") ? m : "Reconnecting…")
                if m.contains("Connect") {
                    // Signed out, or the sign-in refused: wait for a new sign-in. iPhone and iPad: only Google's stream
                    // waits (`signInRefused`); the Mac's picture, which needs no sign-in, goes on. (The whole player was
                    // let go: the Mac's picture stopped where it was, still called live.)
                    #if os(iOS)
                    self.stopGoogle()
                    self.reconsider()
                    #else
                    self.pause()
                    #endif
                    return
                }
                self.reconnect()
            }
        }
    }

    private func keepAlive() {
        renew?.cancel()
        watchExpiry()
        // 3½ minutes, inside Google's five, less up to 45 s by camera: the Mac Studio starts its six cameras together,
        // and their renewals, all in the same few seconds, were more commands than Google allows the family in a minute.
        let every = UInt64((210 - Self.spread(camera.id)) * 1_000_000_000)
        renew = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: every)
                guard let self, self.running, let s = self.session, !Task.isCancelled else { return }
                // On the web page past its while (`fallBack`): started over on the native player, in place of this
                // renewal. (A stream that keeps playing never starts over by itself: a camera kept live, as the Mac
                // Studio keeps them all, would stay on the web page.) Not while it's open large: it's renewed then, and
                // looked at again next time.
                if !self.usingNative, Self.nativeEnabled, let until = self.webUntil, Date() >= until, !self.openLarge {
                    Self.log.notice("\(self.camera.name, privacy: .public): the native player again, after the web player's while")
                    self.restartGoogle()
                    return
                }
                // (A live stream's renewal goes ahead of new starts, and its retries never wait past its end.)
                var next = await NestCameras.shared.extend(self.camera, session: s, expires: self.expiresAt, live: self.live)
                // Not renewed (a moment's trouble with the network, or Google's): asked once more five seconds on, before
                // a picture that's still playing is torn down. (It plays until its expiry: `watchExpiry` starts it
                // again then, if it comes to that.)
                if next == nil, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled, self.running, self.session == s else { return }
                    next = await NestCameras.shared.extend(self.camera, session: s, expires: self.expiresAt, live: self.live)
                }
                // Let go meanwhile (a pause, or a restart that has begun a new start): not a failure to start again for.
                guard !Task.isCancelled else { return }
                if let next {
                    self.session = next.session
                    self.expiresAt = next.expires
                    self.watchExpiry()
                } else { self.reconnect(); return }
            }
        }
    }

    /// How many seconds sooner than the others [camera]'s stream is renewed (0 to 44, the same each time).
    static func spread(_ camera: String) -> Double {
        Double(camera.utf8.reduce(0) { ($0 &* 31 &+ Int($1)) & 0xffff } % 45)
    }

    /// Open in the big view, or filling the Mac's window: someone is watching it.
    private var openLarge: Bool { CameraStreams.shared.expanded == camera.id || CameraStreams.shared.full == camera.id }

    /// Said while Google refuses this camera's start (too many commands): it's still being tried.
    static let googleBusy = "Google is busy · trying again"

    #if os(iOS)
    // MARK: The Mac Studio's picture (iPhone and iPad)

    /// The Mac Studio's pictures of this camera (its camera share), made when first wanted.
    private var madeShare: ShareFeed?
    private var share: ShareFeed {
        if let s = madeShare { return s }
        let s = ShareFeed(camera: camera.id)
        s.rate = { [weak self] tail in
            guard let self else { return ShareFeed.Rate(fps: 2, side: 640) }
            let streams = CameraStreams.shared
            let r = CameraPlan.rate(open: self.isOpen, shown: streams.isShownNow(self.camera.id),
                                    behind: streams.isBehind(self.camera.id), tailscale: tail)
            return ShareFeed.Rate(fps: r.fps, side: r.side)
        }
        s.onPicture = { [weak self] p in self?.sharePicture(p) }
        s.onDown = { [weak self] _ in self?.reconsider() }
        madeShare = s
        return s
    }
    /// Someone shows this camera (from `start` until `pause`): what plays is worked out from there.
    private var wanted = false
    /// When the Mac's picture on the stage was taken (by this device's clock).
    private var shareShot: Date?
    /// Since when the Mac's pictures have been fresh without a break, and when a fresh one last came.
    private var shareFreshSince: Date?
    private var lastFreshArrival: Date?
    /// When the Mac's picture stream was last started.
    private var shareTryingSince: Date?
    /// When a picture of the Mac's was last kept as the camera's still.
    private var shareKeptAt: Date?
    /// What Google's stream last said of itself, and what was last said for the camera.
    private var googleSaid = "Starting…"
    private var said: String?
    /// Twice a second while wanted (four times while open): what's fresh changes with time alone.
    private var tick: Task<Void, Never>?
    private var lookSoon = false
    private var reconsidering = false
    /// Google's picture: when this connection's first frame was seen, and when its latest came.
    private var rtcFirstSeen: Date?
    private var rtcLastShot: Date?
    /// Open in the big view: since when, and how soon each picture came (this device's diagnostics, which the Macs' log
    /// gathers).
    private var openedAt: Date?
    private var firstPicture: (seconds: Double, from: String)?
    private var googleUpAfter: Double?
    private var lastStats: (fps: Double, freezes: Int, frozen: Double, dropped: Int)?
    private var statsAt = Date.distantPast
    /// Said once for each time it's opened: how Google's picture is drawn, and that its frames come and none is on
    /// screen (`noteDrawing`).
    private var saidDrawing = false
    private var saidUndrawn = false
    /// Said once for each time it's opened: that its picture's view isn't in the big view (`noteDrawing`).
    private var saidAstray = false
    /// Times a tile's frame asked for the picture while the big view's had it, since it was last closed (`StageHost`:
    /// each was a black big view up to build 1036).
    var stageReached = 0

    /// Open in the big view, or being opened from a tapped alert.
    private var isOpen: Bool { CameraStreams.shared.isOpenLarge(camera.id) }

    /// Where the picture's view is as this is asked, in words: the big view's lines say it, so the iPhone itself says
    /// whether the picture it draws is where it can be seen.
    private var stageWords: String {
        let s = surface
        var words: String
        if s.superview == nil {
            words = "its view in no frame"
        } else if s.window == nil {
            words = "its view off screen"
        } else {
            let r = s.convert(s.bounds, to: nil)
            let big = (s.superview as? StageHost)?.big == true
            words = "its view in " + (big ? "the big view" : "a tile") + " \(Int(r.width.rounded()))×\(Int(r.height.rounded()))"
            var v: UIView? = s
            while let x = v {
                if x.isHidden || x.alpha < 0.01 { words += ", hidden"; break }
                v = x.superview
            }
        }
        if stageReached > 0 { words += ", kept from a tile \(stageReached)×" }
        return words
    }

    /// The picture's view is in the big view's frame, on screen, with room to show.
    private var stageInBigView: Bool {
        let s = surface
        guard s.window != nil, (s.superview as? StageHost)?.big == true else { return false }
        return s.bounds.width > 20 && s.bounds.height > 20
    }

    /// A camera was opened or closed (over this one, or this one): it looks again now.
    func reconsiderNow() { reconsider() }

    /// The network came back: the Mac's pictures are asked for again now, if they were waiting to.
    func nudgeShare() { madeShare?.nudge() }

    private func ticking() {
        tick?.cancel()
        tick = Task { [weak self] in
            while !Task.isCancelled {
                let quick = self?.isOpen ?? false
                try? await Task.sleep(nanoseconds: quick ? 250_000_000 : 500_000_000)
                guard let self, !Task.isCancelled, self.wanted else { return }
                self.reconsider()
                self.sampleStats()
            }
        }
    }

    private func reconsiderSoon() {
        guard !lookSoon else { return }
        lookSoon = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lookSoon = false
            self.reconsider()
        }
    }

    /// The Mac's newest picture (decoded off the main thread): onto the stage, and what plays is looked at again.
    private func sharePicture(_ p: ShareFeed.Picture) {
        guard wanted else { return }
        let now = Date()
        surface.setShare(p.image)
        shareShot = p.shot
        if CameraPlan.isFresh(p.shot, now: now) {
            lastFreshArrival = now
            if shareFreshSince == nil { shareFreshSince = now }
            keepShareStill(p, now: now)
        } else {
            shareFreshSince = nil
        }
        reconsider()
    }

    /// What plays and what shows, worked out afresh from what's true now (`CameraPlan`): the Mac's picture alone on a
    /// tile while it's fresh, Google's stream when it isn't; in the big view Google's at once, the Mac's until it's up.
    private func reconsider() {
        guard wanted, !reconsidering else { return }
        reconsidering = true
        defer { reconsidering = false }
        let now = Date()
        let streams = CameraStreams.shared
        let open = isOpen
        noteOpen(open, now)
        if !CameraPlan.isFresh(shareShot, now: now) { shareFreshSince = nil }
        let rtc = rtcPicture(now)
        var f = CameraPlan.Facts()
        f.open = open
        f.mayStartGoogle = camera.online && streams.mayStartGoogle(camera.id)
        f.shareConfigured = ShareFeed.configured
        // (A stopped feed's last word isn't counted: it asks afresh when it starts again.)
        f.shareDown = (madeShare.map { $0.isRunning && $0.down } ?? false) || ShareFeed.isDown
        f.shareShot = shareShot
        f.shareFreshSince = shareFreshSince
        f.lastFreshArrival = lastFreshArrival
        f.shareTryingSince = shareTryingSince
        f.googleActive = usesGoogle
        f.rtcUp = rtc.up
        f.rtcShot = rtc.shot
        let plan = CameraPlan.decide(f, now: now)
        if plan.share {
            if madeShare?.isRunning == true { share.checkRate() } else { shareTryingSince = now; share.start() }
        } else if madeShare?.isRunning == true {
            share.stop()
        }
        // (Not while Google refuses the sign-in: each start would fail at once. A new sign-in lets it start again.)
        if plan.google, !usesGoogle, !NestCameras.shared.signInRefused { beginGoogle() } else if !plan.google, usesGoogle { stopGoogle() }
        surface.shareShown = plan.showShare
        // The picture's view is where it belongs (the big view's frame while that's up), looked at each time: one that
        // isn't is back within a quarter of a second.
        StageHost.settle(self)
        noteFirstPicture(plan, rtc.up, now)
        noteDrawing(plan, rtc.up)
        publish(now)
    }

    /// Whether Google's picture is on screen and still coming (the native player's frames as its view put them on
    /// screen; the web page says only whether it's connected), and when its latest came.
    private func rtcPicture(_ now: Date) -> (up: Bool, shot: Date?) {
        guard running else { return (false, rtcLastShot) }
        if usingNative {
            let at = native.lastPictureAt
            guard let started = startedAt, at > started else { return (false, rtcLastShot) }
            rtcLastShot = at
            if rtcFirstSeen == nil { rtcFirstSeen = now }
            // (Its first frame is drawn a moment after it comes.)
            let drawn = rtcFirstSeen.map { now.timeIntervalSince($0) >= 0.2 } ?? false
            return (live && drawn && now.timeIntervalSince(at) < 2, at)
        }
        guard live else { return (false, rtcLastShot) }
        if rtcFirstSeen == nil { rtcFirstSeen = now }
        rtcLastShot = now
        return (rtcFirstSeen.map { now.timeIntervalSince($0) >= 0.8 } ?? false, now)
    }

    /// What the tile and the big view say (only a change is passed on).
    private func publish(_ now: Date) {
        // (Google's stream waiting for a sign-in says so whenever the Mac's picture isn't the live one.)
        let google: String? = usesGoogle ? googleSaid : (NestCameras.shared.signInRefused ? "Connect the cameras again." : nil)
        let s = CameraPlan.status(shareFresh: CameraPlan.isFresh(shareShot, now: now), google: google,
                                  shareRunning: madeShare?.isRunning == true, hadFresh: lastFreshArrival != nil)
        guard s != said else { return }
        said = s
        onStatus?(s)
    }

    /// The Mac's picture kept as the camera's still (its tile next time, and the TVs & Cameras widget), a few seconds in
    /// and then every two minutes, as Google's is (`keepStills`, which keeps it instead while Google's is live).
    private func keepShareStill(_ p: ShareFeed.Picture, now: Date) {
        guard !live, let since = shareTryingSince, now.timeIntervalSince(since) >= 4 else { return }
        if let k = shareKeptAt, now.timeIntervalSince(k) < 120 { return }
        shareKeptAt = now
        let cam = camera, jpeg = p.jpeg
        CameraStreams.shared.keepStill(cam, jpeg, image: UIImage(cgImage: p.image))
        // The widgets' copy is written off the main thread (`saveStill`).
        Task.detached(priority: .utility) {
            let now = PhoneWidgetShare.saveCamera(id: cam.id, name: cam.name, doorbell: cam.doorbell, jpeg: jpeg)
            await MainActor.run { if now { PhoneWidgetSync.reloadCameras() } else { PhoneWidgetSync.camerasChanged() } }
        }
    }

    // The big view's lines in the diagnostics.

    private func noteOpen(_ open: Bool, _ now: Date) {
        if open {
            guard openedAt == nil else { return }
            openedAt = now
            firstPicture = nil
            googleUpAfter = nil
            lastStats = nil
            statsAt = now
            saidDrawing = false
            saidUndrawn = false
            saidAstray = false
            return
        }
        openEnded(now)
    }

    /// The first picture the big view showed (the Mac's or Google's), and when Google's came up.
    private func noteFirstPicture(_ plan: CameraPlan, _ rtcUp: Bool, _ now: Date) {
        guard let at = openedAt else { return }
        if rtcUp, googleUpAfter == nil { googleUpAfter = now.timeIntervalSince(at) }
        guard firstPicture == nil else { return }
        let from: String
        if plan.showShare, CameraPlan.isFresh(shareShot, now: now) { from = "Mac" }
        else if rtcUp, !plan.showShare { from = "Google" }
        else { return }
        let seconds = max(0, now.timeIntervalSince(at))
        firstPicture = (seconds, from)
        Diagnostics.shared.noteTiming("\(camera.name): opened, first picture " + String(format: "%.1f", seconds) + " s (\(from))")
    }

    /// How Google's frames have been drawn, the first time its picture is the one on screen while it's open, and once
    /// if they come and none gets there: said by the iPhone itself, so a black view isn't found out from a photo of it.
    private func noteDrawing(_ plan: CameraPlan, _ rtcUp: Bool) {
        guard let at = openedAt else { return }
        // Open a second and the picture's view isn't in the big view (only a tapped alert's camera, still on its way
        // up, should ever be): whatever is drawn isn't seen.
        if !saidAstray, CameraStreams.shared.expanded == camera.id, Date().timeIntervalSince(at) >= 1, !stageInBigView {
            saidAstray = true
            Diagnostics.shared.noteTiming("\(camera.name): open, and its picture’s view isn’t in the big view: \(stageWords)")
        }
        guard running, usingNative else { return }
        let d = native.drawing
        if rtcUp, !plan.showShare, !saidDrawing {
            saidDrawing = true
            Diagnostics.shared.noteTiming("\(camera.name): Google’s picture on screen, \(d.words), \(stageWords)")
        } else if !saidUndrawn, d.came >= 45, d.shown == 0 {
            saidUndrawn = true
            Diagnostics.shared.noteTiming("\(camera.name): Google’s frames come and none is on screen: \(d.words)")
        }
    }

    /// Closed: how it played, for one open ten seconds or more.
    private func openEnded(_ now: Date) {
        guard let at = openedAt else { return }
        openedAt = nil
        // (Counted from here for the next time it's open: a tile can ask before the big view says it's up.)
        let reached = stageReached
        stageReached = 0
        let seconds = now.timeIntervalSince(at)
        if firstPicture == nil {
            Diagnostics.shared.noteTiming("\(camera.name): opened, no picture in " + String(format: "%.1f", seconds) + " s")
        }
        guard seconds >= 10 else { return }
        var line = "\(camera.name): open \(Int(seconds)) s"
        if let f = firstPicture { line += ", first picture " + String(format: "%.1f", f.seconds) + " s (\(f.from))" }
        line += googleUpAfter.map { ", live " + String(format: "%.1f", $0) + " s (Google)" } ?? ", not live (Google)"
        if let st = lastStats {
            line += ", freezes \(st.freezes) (" + String(format: "%.1f", st.frozen) + " s), fps " + String(format: "%.1f", st.fps)
        }
        // (Of the connection it ended on: one that started over counts from there.)
        if running, usingNative { line += ", " + native.drawing.words }
        if reached > 0 { line += ", its view kept from a tile \(reached)×" }
        Diagnostics.shared.noteTiming(line)
    }

    /// While open: WebRTC's own figures for the video every five seconds (the last are in the line when it closes).
    private func sampleStats() {
        guard openedAt != nil, running, usingNative, Date().timeIntervalSince(statsAt) >= 5 else { return }
        statsAt = Date()
        let n = native
        Task { [weak self] in
            guard let st = await n.videoStats() else { return }
            self?.lastStats = st
        }
    }
    #endif

    static let page = """
    <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
    <style>html,body{margin:0;height:100%;background:#000}video{width:100%;height:100%;object-fit:cover;background:#000}</style></head>
    <body><video id="v" autoplay playsinline muted></video><script>
    const v = document.getElementById('v');
    const say = s => window.webkit.messageHandlers.state.postMessage(s);
    let pc = null;
    // Live once connected and the video plays (connected alone, the picture was still black).
    let playing = false;
    v.addEventListener('playing', () => { playing = true; if (pc && pc.connectionState === 'connected') say('Live'); });
    function connect() {
      const me = new RTCPeerConnection({ iceServers: [{ urls: 'stun:stun.l.google.com:19302' }] });
      me.addTransceiver('audio', { direction: 'recvonly' });
      me.addTransceiver('video', { direction: 'recvonly' });
      me.createDataChannel('data');
      const stream = new MediaStream();
      me.ontrack = e => { if (pc !== me) return; stream.addTrack(e.track); playing = false; v.srcObject = stream; v.play().catch(() => {}); };
      me.onconnectionstatechange = () => {
        if (pc !== me) return;
        const s = me.connectionState;
        if (s === 'connected') { if (playing) say('Live'); return; }
        say(s === 'failed' ? 'failed' : s === 'disconnected' ? 'Reconnecting…' : 'Starting…');
      };
      pc = me;
    }
    async function start() {
      stop();
      playing = false;
      let me = null;
      try {
        connect();
        me = pc;
        const offer = await me.createOffer();
        await me.setLocalDescription(offer);
        if (pc === me) window.webkit.messageHandlers.offer.postMessage(offer.sdp);
      } catch (e) { if (pc === me) say('failed'); }
    }
    function answer(sdp) { if (pc) pc.setRemoteDescription({ type: 'answer', sdp }).catch(() => say('failed')); }
    function setMuted(m) { v.muted = m; }
    function stop() { const old = pc; pc = null; try { if (old) old.close(); } catch (e) {} }
    start();
    </script></body></html>
    """
}

/// Passes the page's messages to the player without the page keeping the player alive.
final class ScriptProxy: NSObject, WKScriptMessageHandler {
    weak var player: LivePlayer?
    init(_ p: LivePlayer) { player = p }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        let name = message.name, body = message.body as? String ?? ""
        Task { @MainActor [weak self] in self?.player?.fromPage(name, body) }
    }
}

#endif

#if os(iOS) || os(tvOS)
struct LiveWebView: UIViewRepresentable {
    var player: LivePlayer
    /// The big view's frame (its card, or full screen), not a tile's: the picture is its while it's on screen.
    var big = false

    #if os(iOS)
    /// The stream's one picture, held in a frame of its own. A view is in one place at a time, and every frame the
    /// camera has (each tile, the big view's card, full screen) holds the same one: `StageHost.settle` says which
    /// has it, the same way whichever of them asks.
    func makeUIView(context: Context) -> UIView {
        let host = StageHost(player: player, big: big)
        StageHost.settle(player, askedBy: host)
        return host
    }
    func updateUIView(_ v: UIView, context: Context) {
        guard let host = v as? StageHost else { return }
        if host.player !== player {
            // Another camera's frame now: the one it held finds its place again.
            let old = host.player
            if old.surface.superview === host { old.surface.removeFromSuperview() }
            host.player = player
            StageHost.settle(old)
        }
        host.big = big
        StageHost.settle(player, askedBy: host)
    }
    /// Gone (a tile scrolled away, the big view closed): the picture goes to the frame that should have it now.
    static func dismantleUIView(_ v: UIView, coordinator: ()) {
        (v as? StageHost)?.gone()
    }
    #else
    /// The stream's one web view, held in a frame of its own: it can move to full screen and come back.
    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .black
        host.clipsToBounds = true
        Self.attach(player.surface, to: host)
        return host
    }
    func updateUIView(_ host: UIView, context: Context) {
        if player.surface.superview !== host { Self.attach(player.surface, to: host) }
    }
    static func attach(_ web: UIView, to host: UIView) {
        web.removeFromSuperview()
        web.frame = host.bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(web)
    }
    #endif
}

#if os(iOS)
/// iPhone and iPad: a frame a camera's picture can sit in: a tile's, the big view's card, full screen. A camera has
/// one picture view (`LivePlayer.surface`), in one frame at a time. Which one is worked out here, the same way
/// whoever asks:
/// - the big view's frame, while one is in a window (the newest: full screen over the card);
/// - with no big view up, it stays where it is while that's in a window;
/// - otherwise the newest frame in a window takes it, and with none in a window it stays, or goes to the newest.
///
/// Each frame used to take the picture whenever SwiftUI made it or drew it again, and every tile is drawn again each
/// time any camera's status changes. So a tile could take the picture back from the big view open over it, then let
/// go of its frame a moment later (a tile has none while its camera is open), and nothing gave the picture back: the
/// big view stayed black over a camera that was live, with "Live" written on it (up to build 1036). The Mac's frames
/// have had a rule of their own for the same trouble (`LiveWebView.Host`). The player looks again each time it
/// ticks (`LivePlayer.reconsider`), so a picture that's somewhere it shouldn't be is back within a quarter of a second.
final class StageHost: UIView {
    var player: LivePlayer
    var big: Bool
    /// The order the frames were made in, and when this one was.
    private let made: Int
    private let madeAt = Date()
    /// SwiftUI has let go of it.
    private var left = false
    private static var count = 0
    private static let all = NSHashTable<StageHost>.weakObjects()

    init(player: LivePlayer, big: Bool) {
        self.player = player
        self.big = big
        Self.count += 1
        made = Self.count
        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        Self.all.add(self)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Into a window or out of one: the frame on screen is the one that has the picture.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !left else { return }
        Self.settle(player)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let s = player.surface
        if s.superview === self, s.frame != bounds { s.frame = bounds }
    }

    /// SwiftUI has let go of it (its tile scrolled away or its camera opened, the big view closed).
    func gone() {
        guard !left else { return }
        left = true
        Self.all.remove(self)
        let s = player.surface
        if s.superview === self { s.removeFromSuperview() }
        Self.settle(player)
    }

    /// Puts [player]'s picture in the frame that should have it now, filling it. [askedBy]: the frame SwiftUI just
    /// made or drew again; a tile's asking while the big view has the picture is counted (`LivePlayer.stageReached`),
    /// since that was the black big view. (While the camera is open or its big view is new, not as it closes: the
    /// tile asks for the picture back then, and gets it once the big view has left the screen.) True when the picture
    /// moved.
    @discardableResult
    static func settle(_ player: LivePlayer, askedBy: StageHost? = nil) -> Bool {
        let stage = player.surface
        let mine = all.allObjects.filter { $0.player === player && !$0.left }
        let onScreen = mine.filter { $0.window != nil }
        let now = (stage.superview as? StageHost).flatMap { $0.left ? nil : $0 }
        let want: StageHost?
        if let b = onScreen.filter({ $0.big }).max(by: { $0.made < $1.made }) {
            want = b
            if let askedBy, !askedBy.big, now === b,
               CameraStreams.shared.expanded == player.camera.id || Date().timeIntervalSince(b.madeAt) < 1.5 {
                player.stageReached += 1
            }
        } else if let now, now.window != nil {
            want = now
        } else if let newest = onScreen.max(by: { $0.made < $1.made }) {
            want = newest
        } else {
            want = now ?? mine.max(by: { $0.made < $1.made })
        }
        guard let host = want else { return false }
        var moved = false
        if stage.superview !== host {
            stage.removeFromSuperview()
            stage.frame = host.bounds
            stage.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(stage)
            moved = true
        } else if stage.frame != host.bounds {
            stage.frame = host.bounds
        }
        if stage.isHidden { stage.isHidden = false }
        if stage.alpha != 1 { stage.alpha = 1 }
        return moved
    }
}
#endif

/// A camera's live view filling the screen (turn the phone sideways for the widest picture). The arrows in the corner
/// come back out.
struct CameraFullScreen: View {
    let camera: NestCameras.Camera
    let player: LivePlayer
    @Binding var muted: Bool
    @Environment(\.dismiss) private var dismiss

    private var status: String {
        let listed = NestCameras.shared.cameras.first(where: { $0.id == camera.id })?.online ?? camera.online
        let s = CameraStreams.shared.status[camera.id]
        return listed && s != "Offline" ? (s ?? "Starting…") : "Offline"
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            LiveWebView(player: player, big: true)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(camera.name).font(.headline)
                // How it stands, when it isn't simply live ("Reconnecting…" over a picture that's stopped).
                if status != "Live" { Text(status).font(.caption.weight(.medium)) }
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 6)
            .padding(20)
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                // No sound on Apple TV's cameras (see the card's controls).
                #if !os(tvOS)
                GlassCircle(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 40) {
                    muted.toggle(); player.setMuted(muted)
                }
                .accessibilityLabel(muted ? "Turn Sound On" : "Turn Sound Off")
                #endif
                GlassCircle(symbol: "arrow.down.right.and.arrow.up.left", size: 40) { dismiss() }
                    .accessibilityLabel("Exit Full Screen")
            }
            .environment(\.colorScheme, .dark)
            .padding(16)
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        // The screen stays on while it's up (as under the camera's own view).
        .onAppear { CameraAwake.hold() }
        .onDisappear { CameraAwake.release() }
    }
}
#else
struct LiveWebView: NSViewRepresentable {
    var player: LivePlayer
    /// The stream's one picture, held in a frame of its own. A view is in one place at a time, and the Mac's off-screen
    /// window (the doorbell and driveway kept live) takes it whenever it's in no window, as it is while Home is still
    /// putting its tiles in: so the frame takes it back as it comes into a window, or its tile stays black over a
    /// camera that's live off screen.
    func makeNSView(context: Context) -> NSView {
        let host = Host(player: player)
        host.take()
        return host
    }
    func updateNSView(_ v: NSView, context: Context) {
        guard let host = v as? Host else { return }
        host.player = player
        host.takeIfFree()
    }
    /// Gone (a tile scrolled away, the big view closed): a camera kept live goes back to the off-screen window.
    static func dismantleNSView(_ v: NSView, coordinator: ()) {
        guard let host = v as? Host, host.player.surface.superview === host else { return }
        host.player.surface.removeFromSuperview()
        let cam = host.player.camera
        if CameraStreams.shared.pinned.contains(cam.id) { CameraStreams.shared.keepPlaying(cam) }
    }

    final class Host: NSView {
        var player: LivePlayer
        init(player: LivePlayer) {
            self.player = player
            super.init(frame: .zero)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
        }
        required init?(coder: NSCoder) { fatalError() }

        /// The picture comes here, from wherever it is.
        func take() {
            let s = player.surface
            guard s.superview !== self else { return }
            s.removeFromSuperview()
            s.frame = bounds
            s.autoresizingMask = [.width, .height]
            addSubview(s)
        }

        /// Only from nowhere or the off-screen window: never from the big view or another tile on screen.
        func takeIfFree() {
            let s = player.surface
            guard window != nil, s.superview !== self, s.window == nil || s.window is OffscreenCameraWindow else { return }
            take()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            takeIfFree()
        }

        override func layout() {
            super.layout()
            if player.surface.superview === self { player.surface.frame = bounds }
        }
    }
}

/// The far-off window the Mac's cameras play in while no window shows them.
/// It is never to be seen. macOS brings a window it finds off every screen back onto one when the screens change (a
/// display woken or plugged in, its resolution changed, Screen Sharing): a camera's picture then sat on the desktop,
/// stale, with nothing to close it by. So it's put back whenever anything moves it, and it lies under the desktop's
/// picture, where it can't be seen even on a screen.
final class OffscreenCameraWindow: NSWindow {
    /// Where it stays.
    static let away = NSPoint(x: -20000, y: -20000)

    private var watching: [NSObjectProtocol] = []
    private var putting = false
    private var puts: [Date] = []

    func keepAway() {
        guard watching.isEmpty else { return }
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        let center = NotificationCenter.default
        watching = [
            center.addObserver(forName: NSWindow.didMoveNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.goAway() }
            },
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: self, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.goAway() }
            },
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.goAway() }
            },
        ]
    }

    private func goAway() {
        guard !putting, frame.origin != Self.away else { return }
        // Never a tug of war with macOS, should it insist: a few tries, then left (it's under the desktop's picture).
        let now = Date()
        puts.removeAll { now.timeIntervalSince($0) > 5 }
        guard puts.count < 4 else { return }
        puts.append(now)
        putting = true
        setFrameOrigin(Self.away)
        putting = false
    }

    /// macOS doesn't get to bring it onto a screen.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func orderBack(_ sender: Any?) {
        goAway()
        super.orderBack(sender)
    }
}
#endif

// MARK: - Settings

/// Settings → Smart Home → Cameras: connect this device to the Nest cameras and list them.
struct CamerasPhoneView: View {
    @Environment(Fleet.self) private var fleet
    /// The TVs' settings as Settings already has them (the Device Access project and Google app this device signs in
    /// with), so opening the page asks the TVs nothing. Without them it reads its own, once.
    var hub: HubSettings? = nil
    private let nest = NestCameras.shared
    @State private var own = HubSettings()
    @State private var secret = ""
    @State private var open: NestCameras.Camera?
    /// What this device last signed in with (the Keychain's), read once: the form starts from it.
    @State private var kept: (project: String, client: String, secret: String) = ("", "", "")
    @State private var keptRead = false
    @State private var confirmDisconnect = false

    private var settings: HubSettings { hub ?? own }
    private var project: String {
        let p = settings.s?.nest?.project ?? ""
        return p.isEmpty ? kept.project : p
    }
    private var clientID: String {
        let c = settings.s?.google?.clientId ?? ""
        return c.isEmpty ? kept.client : c
    }

    /// Signs in with Google again in place: a new sign-in replaces the one Google turned down, on every device, without
    /// signing any of them out first.
    private func connect() {
        #if os(tvOS)
        guard !nest.busy else { return }
        #endif
        Task { await nest.signIn(project: project, clientID: clientID, secret: secret) }
    }

    private func connectButton(_ title: String) -> some View {
        Button { connect() } label: {
            HStack { Text(title); if nest.busy { Spacer(); ProgressView() } }
        }
        #if os(tvOS)
        // Apple TV: not switched off while it connects. A button the remote is on that's switched off loses
        // the focus, which jumped somewhere else on the page (a press meanwhile does nothing).
        .disabled(project.isEmpty || clientID.isEmpty || secret.isEmpty)
        #else
        .disabled(nest.busy || project.isEmpty || clientID.isEmpty || secret.isEmpty)
        #endif
    }

    /// Said under Connect Again while Google refuses the sign-in.
    private var refusedNote: String {
        #if os(tvOS)
        var note = "Google ended the cameras’ sign-in. Connect again on the iPhone or Mac."
        #else
        var note = "Google ended the cameras’ sign-in. Connect again to see them."
        #endif
        // About seven days after it was made: a Google app still in testing (its sign-ins last a week).
        if let age = nest.signInAge, age > 6.5 * 86_400 {
            note += " Google ends test sign-ins after 7 days; publish the app in Google Cloud to stop that."
        }
        return note
    }

    var body: some View {
        Form {
            if nest.connected {
                Section {
                    if nest.cameras.isEmpty { Text("No cameras found yet.").foregroundStyle(.secondary) }
                    ForEach(nest.cameras) { cam in
                        Button { open = cam } label: {
                            IconRow(symbol: "", color: .clear, title: cam.name, subtitle: !cam.online ? "Offline" : cam.webRTC ? (cam.doorbell ? "Doorbell · Live" : "Live") : "Live view not supported", value: cam.room)
                                // (The whole row opens it: the gap between its name and its room took no tap.)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!cam.webRTC || !cam.online)
                    }
                } footer: {
                    #if os(tvOS)
                    // Apple TV: the remote selects, and its Settings have no Notifications page to point at.
                    Text("Select a camera to watch it live.")
                    #elseif os(macOS)
                    // (On the Mac, Camera Alerts is in Settings' own list, not inside Notifications.)
                    Text("Click a camera to watch it live. Their alerts are in Camera Alerts.")
                    #else
                    Text("Tap a camera to watch it live. Their alerts are in Notifications → Camera Alerts.")
                    #endif
                }
                // An older sign-in without alerts: signed in again here, in place (signing out to do it signed out
                // every device). (Not on Apple TV, which can't sign in itself: the iPhone or Mac does it.)
                #if !os(tvOS)
                if !nest.canAlert && !nest.signInRefused {
                    Section {
                        if keptRead && kept.secret.isEmpty { SecureField("Google Client Secret", text: $secret) }
                        connectButton("Connect Again to Turn On Alerts")
                    }
                }
                #endif
                Section {
                    // Google turned the sign-in down: the Connect flow, ready (its keys as this device last had them).
                    #if !os(tvOS)
                    if nest.signInRefused {
                        SecureField("Google Client Secret", text: $secret)
                        connectButton("Connect Again")
                    }
                    #endif
                    Button("Refresh") { Task { await nest.load() } }
                    Button("Disconnect", role: .destructive) { confirmDisconnect = true }
                } footer: {
                    if nest.signInRefused { Text(refusedNote) }
                }
            } else {
                Section {
                    LabeledContent("Device Access Project", value: project.isEmpty ? "Not set on the TV" : String(project.prefix(13)) + "…")
                    LabeledContent("Google Client ID", value: clientID.isEmpty ? "Not set on the TV" : String(clientID.prefix(13)) + "…")
                    SecureField("Google Client Secret", text: $secret)
                    connectButton("Connect Cameras")
                } footer: {
                    Text("Uses the same Google project as your TVs (Settings → Accounts → Nest Cameras). Paste the Client Secret from Google Cloud → Credentials (the one you gave the TVs), then sign in with Google and allow the cameras. Do this on the same Wi‑Fi as your TVs.")
                }
            }
            if let e = nest.error { Section { Text(e).foregroundStyle(Palette.attention) } }
            if let hub, hub.s != nil {
                #if os(tvOS)
                // Apple TV: how the TVs' own camera keys stand, as a plain line. Their page is one of Accounts' (keys to
                // type, a sign-in that opens a browser), and an Apple TV has no Accounts pages.
                Section {
                    LabeledContent("Camera Keys on the TVs", value: hub.s?.nest?.statusText ?? "")
                } footer: {
                    Text("Managed from the iPhone or Mac.")
                }
                #else
                // The TVs' own camera keys and alerts (the same page as Accounts → Nest Cameras), right from here. Only
                // once their settings are read, as on Accounts: that page's fields would be blank before.
                Section {
                    PageLink("Nest Cameras") { CamerasView(hub: hub) } label: {
                        IconRow(symbol: "", color: .clear, title: "Camera Keys on the TVs", value: hub.s?.nest?.statusText)
                    }
                }
                #endif
            }
        }
        .familyFormStyle()
        // Disconnecting here disconnects every device (the sign-in is the family's): asked first.
        .confirmationDialog("Disconnect the cameras on every device?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { nest.signOut() }
            Button("Cancel", role: .cancel) {}
        }
        .navigationTitle("Cameras")
        .inlineTitle()
        // Settings hadn't read the TVs' settings yet (or this page was opened from somewhere else): read them once.
        .task {
            // The keys this device signed in with, so connecting again needs nothing typed (the Client Secret was
            // asked for again though the Keychain still had it).
            kept = nest.keptSignIn
            keptRead = true
            if secret.isEmpty { secret = kept.secret }
            await settings.loadIfNeeded(fleet)
        }
        .cameraPresenter($open)
    }
}

extension View {
    /// Opens a camera: on iPhone in a sheet; on the Mac filling the whole app window.
    func cameraPresenter(_ camera: Binding<NestCameras.Camera?>) -> some View { modifier(CameraPresenter(camera: camera)) }
}

struct CameraPresenter: ViewModifier {
    @Binding var camera: NestCameras.Camera?
    /// iPhone: the camera shown, set without the cover's slide (the card floats in by itself).
    @State private var shown: NestCameras.Camera?

    private func show(_ cam: NestCameras.Camera?) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { shown = cam }
    }

    #if os(iOS) || os(tvOS)
    /// A cover asked for while the app is still starting (a tapped alert opening it) can be dropped by the system: if
    /// the camera's view isn't up a moment later, it's asked for again (twice at most).
    private func confirm(_ id: String?, tries: Int = 2) {
        guard let id, tries > 0 else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let cam = shown, cam.id == id, CameraStreams.shared.expanded != id else { return }
            show(nil)
            try? await Task.sleep(nanoseconds: 60_000_000)
            guard camera?.id == id else { return }
            show(cam)
            confirm(id, tries: tries - 1)
        }
    }
    #endif

    func body(content: Content) -> some View {
        #if os(macOS)
        content.onChange(of: camera?.id, initial: true) { _, id in
            guard let id else { return }
            withAnimation(.smooth(duration: 0.3)) { CameraStreams.shared.full = id }
            camera = nil
        }
        #else
        // Over the whole screen, without the cover's slide: the camera floats in by itself.
        content
            .onChange(of: camera?.id, initial: true) { _, _ in show(camera); confirm(camera?.id) }
            #if os(iOS)
            // A camera asked for from elsewhere (a tapped alert) opens over everything (`CameraRequest`): one open
            // from this page closes for it, unless it's that same camera, which is then open already.
            .onChange(of: CameraStreams.shared.requested) { _, id in
                guard let id, let open = shown else { return }
                if open.id == id { CameraStreams.shared.requested = nil } else { show(nil); camera = nil }
            }
            #endif
            .fullScreenCover(item: Binding(get: { shown }, set: { v in show(v); if v == nil { camera = nil } })) { cam in
                CameraLiveView(camera: cam, onClose: { show(nil); camera = nil })
            }
        #endif
    }
}

#if os(iOS)
/// iPhone and iPad: a camera asked for from outside the page it's on (a tapped alert, the widget) opens from the
/// topmost screen, as the film player does (`NativePlayer.show`), so it comes up over a sheet or the film player too.
/// As a cover of the window's root it opened nothing while anything else was presented.
@MainActor
enum CameraRequest {
    /// The camera's view, on screen or on its way there.
    private static var cover: UIHostingController<CameraLiveView>?
    /// Times it has been put on screen for this request (put up again if one didn't take).
    private static var attempts = 0

    /// The camera asked for changed (nil: none is asked for any more).
    static func changed(_ cam: NestCameras.Camera?) {
        // Another camera's view put up from here goes first (with its full-screen picture, if that's up).
        if let old = cover, old.rootView.camera.id != cam?.id {
            cover = nil
            old.presentingViewController?.dismiss(animated: false)
        }
        guard let cam, cover == nil else { return }
        let id = cam.id
        let c = UIHostingController(rootView: CameraLiveView(camera: cam, onClose: { closed(id) }))
        // Over the whole screen, with what's under it still showing behind: the camera floats in by itself.
        c.modalPresentationStyle = .overFullScreen
        cover = c
        attempts = 0
        show(c, tries: 0)
    }

    /// Shows it once the screen it goes over is there and still (the app still opening, a sheet closing), and a camera
    /// open on the page has closed for it (`CameraPresenter`).
    private static func show(_ c: UIHostingController<CameraLiveView>, tries: Int) {
        guard cover === c, c.presentingViewController == nil else { return }
        // An event's clip open in the system player over another camera: it goes, so the camera asked for (a tapped
        // alert) can come up (SwiftUI closing that camera left the player UIKit had put over it).
        if let clip = NativePlayer.top() as? ReplayClipController, !clip.isBeingDismissed {
            clip.dismiss(animated: false)
        }
        let top = NativePlayer.top()
        let busy = top.map { $0.transitionCoordinator != nil || $0.presentedViewController != nil || $0.isBeingPresented || $0.isBeingDismissed || $0.viewIfLoaded?.window == nil } ?? true
        if (busy || CameraStreams.shared.expanded != nil) && tries < 40 {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 50_000_000)
                show(c, tries: tries + 1)
            }
            return
        }
        // Nowhere to show it: its alert, tapped again, asks again.
        guard let top else { gone(c); return }
        attempts += 1
        let attempt = attempts
        // A keyboard that's up (the remote's keyboard sheet) goes down: it would stay up over the camera.
        top.viewIfLoaded?.endEditing(true)
        c.view.backgroundColor = .clear
        top.present(c, animated: false)
        let took = c.presentingViewController != nil
        // Looked at each second while it's wanted. UIKit refuses a presentation silently (the screen under it still
        // changing, the app still opening): one that didn't take is put up again over whatever is on top then (a few
        // times at most). One that was up and went without its own ✕ (the sheet it was over closed) is no longer
        // asked for, so its alert, tapped again, opens it again.
        Task { @MainActor in
            var wasUp = took
            while cover === c, attempts == attempt {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard cover === c, attempts == attempt else { return }
                if c.presentingViewController != nil { wasUp = true; continue }
                if !wasUp && attempt < 4 { show(c, tries: 40) } else { gone(c) }
                return
            }
        }
    }

    /// Closed from its own view (its ✕, a tap beside it, a swipe down).
    private static func closed(_ id: String) {
        guard let c = cover, c.rootView.camera.id == id else { return }
        c.presentingViewController?.dismiss(animated: false)
        gone(c)
    }

    /// It has gone: no camera is asked for any more.
    private static func gone(_ c: UIHostingController<CameraLiveView>) {
        guard cover === c else { return }
        cover = nil
        let id = c.rootView.camera.id
        let streams = CameraStreams.shared
        if streams.requested == id { streams.requested = nil }
        // Its view never came up (it takes the alert's replay away as it goes): the replay goes now, or it showed the
        // next time the camera was opened from Home.
        if streams.expanded != id, streams.replay?.camera == id { streams.replay = nil }
    }
}
#endif


#if os(macOS)
/// What an alert saw, over its camera's live picture on the Mac: in the bottom corner with what it was and when, in
/// words; clicked, it fills the window, and a click there puts it back in the corner.
private struct AlertMoment: View {
    let image: NSImage
    let caption: String
    @Binding var whole: Bool

    var body: some View {
        Button {
            withAnimation(.smooth(duration: 0.25)) { whole.toggle() }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: whole ? 0 : 10, style: .continuous))
                Text(whole ? caption + " · Click for Live" : caption)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.55), in: Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: whole ? .infinity : 300)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: whole ? .center : .bottomLeading)
        .background(whole ? Color.black : Color.clear)
        .accessibilityLabel(whole ? "Show Live" : "Show What the Alert Saw")
    }
}
#endif

/// An alert's moment, replayed above the camera's live view when the alert is tapped.
struct CameraReplay: Equatable {
    var camera: String
    var key: String
    var event: String?
    var clip: String?
    var title: String
    var at: Date
    /// What the alert itself showed (its attachment), when it had one.
    var media: URL? = nil
    /// The Mac's small picture of the moment, from the push.
    var thumb: String? = nil
    /// Opened with the alert's Live button: the live picture shows first, the moment a tap away.
    var live = false
}

#if os(iOS) || os(tvOS)
/// The alert's moment filling the camera's picture box: its clip looping (muted) or its picture. Shows at once what's
/// already on this device (the clip or picture the notification extension kept, what the alert itself showed, else the
/// Mac's small picture from the push), then Google's clip when that comes: played straight from Google while it's
/// still downloading, and from the file once it's here. With none of them it hands over to live ([none]); a clip that
/// doesn't come leaves the picture up with Retry. iPhone and iPad: the clip is a player (`ReplayClipView`), and one
/// that won't play (a broken or partial file) goes, the event's picture in its place.
struct EventReplayView: View {
    let replay: CameraReplay
    var none: () -> Void
    #if os(iOS)
    /// Its clip is up and playing (true), or has gone (false): the card's Full Screen button is for it meanwhile.
    var clipShown: (ReplayClip, Bool) -> Void = { _, _ in }
    #endif
    @State private var file: URL?
    @State private var image: UIImage?
    /// Google's clip, playing from Google while the file downloads.
    @State private var remote: AVURLAsset?
    /// The clip's first frame is on screen (the picture under it can go).
    @State private var clipReady = false
    /// Google's clip (or snapshot) didn't come in time: the picture stays, with Retry.
    @State private var failed = false
    @State private var attempt = 0
    #if os(iOS)
    /// The clips that turned out not to play, by path (Google's, streamed, as `streamed`): passed over from then on.
    @State private var broken: Set<String> = []
    private static let streamed = "streamed"
    #endif

    /// How long Google's clip is waited for before Retry shows (a picture stays up meanwhile).
    private static let wait: Double = 8

    var body: some View {
        ZStack {
            Color.black
            // The picture stays under the clip until the clip's first frame is up (no black flash between them).
            if let image, !clipReady {
                Image(uiImage: image).resizable().scaledToFit()
            }
            #if os(iOS)
            // The clip as a player: a tap pauses it, a drag across moves through it, and a swipe down is still the
            // card's. One that won't play goes, and the event's picture takes its place (`clipBroke`).
            if let file, file.pathExtension == "mp4" {
                ReplayClipView(asset: AVURLAsset(url: file), ready: { clipReady = true },
                               broke: { clipBroke(file.path) }, shown: clipShown)
                    .id(file)
            } else if let remote {
                ReplayClipView(asset: remote, ready: { clipReady = true }, broke: { clipBroke(Self.streamed) },
                               shown: clipShown)
                    .id(ObjectIdentifier(remote))
            } else if image == nil {
                ProgressView().tint(.white)
            }
            #else
            // (No touches for the clip: a swipe down on it closes the camera, as anywhere on the card.)
            if let file, file.pathExtension == "mp4" {
                LoopingClip(asset: AVURLAsset(url: file)) { clipReady = true }.id(file).allowsHitTesting(false)
            } else if let remote {
                LoopingClip(asset: remote) { clipReady = true }.id(ObjectIdentifier(remote)).allowsHitTesting(false)
            } else if image == nil {
                ProgressView().tint(.white)
            }
            #endif
        }
        #if !os(tvOS)
        // (Apple TV's camera has no buttons over its picture: Play/Pause goes to the live picture, and going back to
        // the alert's moment from there asks for it again.)
        .overlay(alignment: .bottomLeading) {
            if failed {
                Button("Retry") { failed = false; attempt += 1 }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.glass)
                    .padding(10)
            }
        }
        #endif
        .task(id: "\(replay.key)#\(attempt)#\(replay.media?.path ?? "")") { await load() }
    }

    private func load() async {
        failed = false
        // Nothing waits before the first picture: no sign-in, no network. A clip kept here is the best there is.
        var near = [CameraEventMedia.cached(replay.key)]
        #if os(iOS)
        // The event's whole picture kept on this device, ahead of what the alert showed (its close-up, or the push's
        // small picture): a tapped alert opened on that one, stretched, with the whole picture beside it unread.
        near.append(CameraHistoryStore.has(replay.key, "jpg"))
        #endif
        near.append(replay.media)
        #if os(iOS)
        // After a clip that wouldn't play: the event's own picture as this device keeps it, too (an event opened
        // from the list has only its clip here otherwise).
        if !broken.isEmpty {
            near += [CameraHistoryStore.has(replay.key, "jpg"), CameraHistoryStore.has(replay.key, "alert.jpg")]
        }
        #endif
        let here = near.compactMap { $0 }
            .filter { FileManager.default.fileExists(atPath: $0.path) && usable($0) }
        let kept = here.first { $0.pathExtension == "mp4" } ?? here.first
        if let kept, kept.pathExtension == "mp4" { file = kept; return }
        // A picture kept here first; the push's small one only when there's none (decoded first, it held the kept
        // picture up).
        if let kept { await show(kept) }
        if image == nil, let t = replay.thumb, let d = Data(base64Encoded: t) { image = await Self.decode(d) }
        guard !Task.isCancelled else { return }
        func playing() -> Bool { remote != nil || file?.pathExtension == "mp4" }
        // Google's clip while it downloads (it plays as it comes in), and the whole file at the same time: whichever
        // shows first. A picture kept is replaced only by the clip.
        let clipURL = replay.clip.flatMap { $0.isEmpty ? nil : URL(string: $0) }
        let streaming: Task<Void, Never>? = clipURL.map { u in Task { await stream(u) } }
        #if os(iOS) || os(tvOS)
        // And the Mac Studio's copy of the event's clip (it keeps each camera's last events), alongside: whichever
        // comes first plays. Without it, an alert opened before its clip was on this phone (and Google's not made, or
        // out of reach) showed only its picture; and the Apple TV, which never asked, only ever a still.
        let fromMac = Task { () -> Bool in
            guard let f = await macClip(), !Task.isCancelled else { return false }
            if !playing(), usable(f) { file = f }
            return true
        }
        #endif
        let waited = file == nil && image == nil ? 5 : Self.wait
        #if os(tvOS)
        // The Apple TV's picture of an event is the Mac Studio's (its alert keeps it where `cached` looks). Google is
        // asked only for a clip, never for a snapshot: these cameras make none, and each ask was one of the ten
        // camera commands the family has a minute, spent as the camera's live picture was starting.
        let eventID: String? = nil
        #else
        let eventID = replay.event
        #endif
        let got = await CameraEventMedia.fetch(camera: replay.camera, eventID: eventID, clipURL: replay.clip,
                                               key: replay.key, timeout: waited)
        streaming?.cancel()
        guard !Task.isCancelled else {
            #if os(iOS) || os(tvOS)
            fromMac.cancel()
            #endif
            return
        }
        if let got, got != kept {
            // Already playing (from Google, or the Mac's): kept on this device for next time, the clip on screen isn't
            // started over.
            if got.pathExtension == "mp4" { if !playing(), usable(got) { file = got } } else { await show(got) }
        }
        #if os(iOS) || os(tvOS)
        if playing() {
            fromMac.cancel()
        } else {
            // No clip from Google: the Mac's, if it has one (its own waits are short).
            _ = await withTaskCancellationHandler { await fromMac.value } onCancel: { fromMac.cancel() }
            guard !Task.isCancelled else { return }
        }
        #endif
        #if os(iOS)
        // The whole picture, when it has come meanwhile (asked of the Mac Studio above, or fetched by the alert's
        // own wake of the app): in the small one's place.
        if !playing(), let whole = CameraHistoryStore.has(replay.key, "jpg"), whole != kept { await show(whole) }
        #endif
        if playing() { return }
        // Nothing at all to show (Google's picture wouldn't decode, say): live, rather than a spinner for good.
        if file == nil && image == nil { none(); return }
        // Google's snapshot is what there is.
        if let got, got != kept, got.pathExtension != "mp4" { return }
        // Only a picture: if a clip (or Google's snapshot) was to come, it can be asked for again.
        failed = clipURL != nil || (file == nil && replay.event != nil)
    }

    /// Not a clip that has turned out not to play here.
    private func usable(_ f: URL) -> Bool {
        #if os(iOS)
        return !broken.contains(f.path)
        #else
        return true
        #endif
    }

    #if os(iOS)
    /// A clip that won't play (a broken or partial file: its item failed). It goes, the picture under it stays (or
    /// comes), and the replay goes on as for an event without a clip, passing over what wouldn't play: the event's
    /// picture, else live. Nothing more is said.
    private func clipBroke(_ which: String) {
        broken.insert(which)
        clipReady = false
        if which == Self.streamed { remote = nil } else if file?.path == which { file = nil }
        failed = false
        attempt += 1
    }
    #endif

    #if os(iOS)
    /// The Mac Studio's copy of the event's clip (its camera's history), fetched to this device: nil when it has none,
    /// or can't be reached. Its list says whether it has the clip yet. The Mac makes an event's clip about fourteen
    /// seconds after it: asked every three seconds until eighteen after the event while a picture is up (three times at
    /// least; with nothing to show, three times and no more, then live). It was asked three times in all, so an alert
    /// opened at once stopped asking before its clip was made, and never had its video.
    /// The event's whole picture comes the same way, when this device hasn't it: asked of the Mac once the event is
    /// in its list, kept, and shown in the small one's place unless a clip is playing.
    private func macClip() async -> URL? {
        if let f = CameraHistoryStore.has(replay.key, "mp4") { return f }
        let until = min(replay.at, Date()).addingTimeInterval(18)
        var round = 0, missed = 0, asks = 0, pause = 3.0
        while round < 3 || (image != nil && Date() < until) {
            if round > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
            round += 1
            pause = 3
            guard !Task.isCancelled else { return nil }
            // (The alert's own wake of the app fetches it too.)
            if let f = CameraHistoryStore.has(replay.key, "mp4") { return f }
            let list = await CameraHistoryClient.events(camera: replay.camera, timeout: 3)
            guard !Task.isCancelled else { return nil }
            // Out of its reach (away from home without Tailscale): nothing to wait for. Not on the first miss: an
            // iPhone opened by the alert may have no network for its first second.
            if !CameraHistoryClient.reached {
                missed += 1
                if missed >= 2 { return nil }
                pause = 1
                continue
            }
            // (Whether or not the event is still in the Mac's list: an alert tapped hours later isn't, and its whole
            // picture is still kept there. Asked twice at most.)
            if asks < 2, CameraHistoryStore.has(replay.key, "jpg") == nil {
                asks += 1
                if let whole = await CameraHistoryClient.wholePicture(replay.key) {
                    asks = 2
                    if !Task.isCancelled, remote == nil, file?.pathExtension != "mp4" { await show(whole) }
                }
            }
            guard let e = list.first(where: { $0.key == replay.key }) else { continue }
            if e.clip { return await CameraHistoryClient.keepClip(e) }
        }
        return nil
    }
    #endif

    #if os(tvOS)
    /// The Mac Studio's clip of the event, kept where the replay looks (`CameraEventMedia.folder`) and let go ten
    /// minutes on. The Mac makes it about fourteen seconds after the event, and a pill is selected within a few: its
    /// list is asked every three seconds until twenty-two after the event while the picture is up (once at least),
    /// and the clip takes the picture's place when it comes. With nothing to show, once and no more, then live.
    private func macClip() async -> URL? {
        let until = min(replay.at, Date()).addingTimeInterval(22)
        var round = 0, missed = 0
        while round < 1 || (image != nil && Date() < until) {
            if round > 0 { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            round += 1
            guard !Task.isCancelled else { return nil }
            let list = await CameraHistoryClient.events(camera: replay.camera, timeout: 3)
            guard !Task.isCancelled else { return nil }
            // Out of its reach: nothing to wait for.
            if !CameraHistoryClient.reached {
                missed += 1
                if missed >= 2 { return nil }
                continue
            }
            if let e = list.first(where: { $0.key == replay.key }), e.clip { return await CameraHistoryClient.tvClip(e) }
        }
        return nil
    }
    #endif

    /// Google's clip played from Google, as soon as it's there (it's made a few seconds after the event), with the
    /// sign-in the download uses. Asked again every second or so until the file download ends.
    private func stream(_ u: URL) async {
        let tokenJob: @Sendable () async -> String? = { await CameraEventMedia.token() }
        guard let token = await FirstOf<String>(1).run([tokenJob], deadline: Date().addingTimeInterval(3)) else { return }
        while !Task.isCancelled, remote == nil {
            let asset = AVURLAsset(url: u, options: ["AVURLAssetHTTPHeaderFieldsKey": ["Authorization": "Bearer \(token)"]])
            let check: @Sendable () async -> Bool? = { ((try? await asset.load(.isPlayable)) ?? false) ? true : nil }
            if await FirstOf<Bool>(1).run([check], deadline: Date().addingTimeInterval(3)) == true {
                guard !Task.isCancelled, file?.pathExtension != "mp4" else { return }
                #if os(iOS)
                // (Not again once it has failed to play: the file, when it comes, is tried instead.)
                guard !broken.contains(Self.streamed) else { return }
                #endif
                remote = asset
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    private func show(_ f: URL) async {
        if f.pathExtension == "mp4" { if usable(f) { file = f }; return }
        let path = f.path
        let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let i = UIImage(contentsOfFile: path) else { return nil }
            return i.preparingForDisplay() ?? i
        }.value
        if let img { file = f; image = img }
    }

    /// The push's small picture, decoded off the main thread.
    private static func decode(_ d: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { () -> UIImage? in
            guard let i = UIImage(data: d) else { return nil }
            return i.preparingForDisplay() ?? i
        }.value
    }
}

#if os(iOS)
/// An event's clip as the camera's picture plays it (iPhone and iPad): from the start and on a loop, muted (the clips
/// have no sound); paused and played on by a tap, moved through by a drag across the picture, and opened full screen
/// in the system's player from where it is. What the clip is gets read before it plays, by AVFoundation off the main
/// thread; one that won't play (a broken or partial file) says so once (`onFail`), and the event's picture takes its
/// place. It pauses while the app is away and plays on as it comes back, unless it was paused here.
@Observable @MainActor
final class ReplayClip {
    /// Where it is in the clip, from 0 to 1 (the line along the bottom of the picture).
    private(set) var progress: Double = 0
    /// Paused by a tap (or in the system's player): the play symbol shows meanwhile.
    private(set) var paused = false
    /// A finger is moving through it.
    private(set) var scrubbing = false
    /// Let go: its picture has gone, or it won't play.
    @ObservationIgnored private(set) var stopped = false
    /// It won't play (said once).
    @ObservationIgnored var onFail: (() -> Void)?

    let player = AVQueuePlayer()
    private let asset: AVAsset
    @ObservationIgnored private var looper: AVPlayerLooper?
    /// What makes the clip clear as it plays, the way its picture was (`ClipTone`; nil: it's clear as it is), and
    /// whether it's playing through that now.
    @ObservationIgnored private var tone: AVVideoComposition?
    @ObservationIgnored private var toned = false
    /// The clip's length, as it was read.
    @ObservationIgnored private var length: Double = 0
    @ObservationIgnored private var ticker: Any?
    @ObservationIgnored private var watches: [NSKeyValueObservation] = []
    @ObservationIgnored private var notes: [NSObjectProtocol] = []
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Where the drag began in the clip, and whether it was playing then (it plays on when the finger lifts).
    @ObservationIgnored private var scrubFrom: Double = 0
    @ObservationIgnored private var playAfterScrub = false
    /// The newest place the drag asks for while a seek is under way: one seek at a time, each to the newest place
    /// once the one before is done, so the picture keeps up with the finger.
    @ObservationIgnored private var chase: Double?
    @ObservationIgnored private var seeking = false
    /// The system's player while it's open; whether it was playing as it began to close, and as the app went away.
    @ObservationIgnored private var big: ReplayClipController?
    @ObservationIgnored private var bigPlaying = false
    @ObservationIgnored private var bigResume = false

    init(asset: AVAsset) {
        self.asset = asset
        player.isMuted = true
        // Plays as soon as there's a frame, rather than waiting to buffer more (a few seconds of clip).
        player.automaticallyWaitsToMinimizeStalling = false
        let center = NotificationCenter.default
        notes = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.resigning() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.wentAway() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cameBack() }
            },
            // A file cut short stops partway.
            center.addObserver(forName: Notification.Name.AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { [weak self] note in
                let item = note.object as? AVPlayerItem
                MainActor.assumeIsolated { self?.stoppedPartway(item) }
            },
        ]
        loading = Task { [weak self] in await self?.load() }
    }

    /// Reads what the clip is (whether it plays, how long it is, its picture) without holding up the main thread, then
    /// plays it on a loop from the start.
    private func load() async {
        // (One property at a time: the two-at-once form needs a newer compiler than some, for nothing.)
        let playable = (try? await asset.load(.isPlayable)) ?? false
        let duration = try? await asset.load(.duration)
        let video = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard !stopped, !Task.isCancelled else { return }
        guard playable, let duration, !video.isEmpty else { fail(); return }
        let seconds = duration.seconds
        length = seconds.isFinite && seconds > 0 ? seconds : 0
        // A clip on this device is made clear as it plays, the way its picture was. (Google's clip still streaming
        // in plays as it comes: its frames can't be read ahead without holding it up. Its file follows in a moment.)
        if (asset as? AVURLAsset)?.url.isFileURL == true {
            tone = await ClipTone.composition(for: asset)
            guard !stopped, !Task.isCancelled else { return }
        }
        begin(toned: tone != nil)
    }

    /// Plays it on a loop from the start, through its curve when [toned].
    private func begin(toned: Bool) {
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 1
        if toned { item.videoComposition = tone }
        self.toned = toned
        let looper = AVPlayerLooper(player: player, templateItem: item)
        self.looper = looper
        // (Heard on whatever thread AVFoundation changes them on; looked at on the main one.)
        watches = [
            looper.observe(\.status, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.check() }
            },
            player.observe(\.currentItem?.status, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.check() }
            },
        ]
        if ticker == nil {
            ticker = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
                MainActor.assumeIsolated { self?.ticked(time) }
            }
        }
        if !paused, UIApplication.shared.applicationState != .background { player.play() }
    }

    /// It wouldn't play through its curve: once more as it came (the curve is all that was added to it).
    private func plain() {
        watches.forEach { $0.invalidate() }
        watches = []
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
        tone = nil
        begin(toned: false)
    }

    /// The length of the time round playing now (as read, until its item says).
    private var itemLength: Double {
        let d = player.currentItem?.duration.seconds ?? 0
        return d.isFinite && d > 0 ? d : length
    }

    private func ticked(_ time: CMTime) {
        guard !scrubbing, !seeking, time.isNumeric else { return }
        let whole = itemLength
        guard whole > 0 else { return }
        progress = min(1, max(0, time.seconds / whole))
    }

    private func check() {
        guard !stopped else { return }
        guard looper?.status == .failed || player.status == .failed || player.currentItem?.status == .failed else { return }
        if toned, player.status != .failed { plain() } else { fail() }
    }

    private func stoppedPartway(_ item: AVPlayerItem?) {
        guard !stopped, let item, player.items().contains(where: { $0 === item }) else { return }
        if toned, player.status != .failed { plain() } else { fail() }
    }

    private func fail() {
        guard !stopped else { return }
        let told = onFail
        stop()
        told?()
    }

    /// A tap on the picture: paused, or playing on.
    func toggle() {
        guard !stopped, big == nil else { return }
        paused.toggle()
        if paused { player.pause() } else { player.play() }
    }

    /// A finger has begun across the picture: the clip holds still under it.
    func beginScrub() {
        guard !stopped, looper != nil, big == nil else { return }
        if !scrubbing { playAfterScrub = !paused }
        scrubbing = true
        scrubFrom = progress
        player.pause()
    }

    /// The finger is [share] of the picture's width from where it began (below 0: back).
    func scrub(by share: Double) {
        guard scrubbing, !stopped else { return }
        let to = min(1, max(0, scrubFrom + share))
        progress = to
        let whole = itemLength
        guard whole > 0 else { return }
        // Short of the very end, where the looper would go on to the next time round.
        chase = min(to * whole, max(0, whole - 0.05))
        if !seeking { seekToChase() }
    }

    /// The finger has lifted: it plays on from there if it was playing.
    func endScrub() {
        guard scrubbing else { return }
        scrubbing = false
        if playAfterScrub, !paused, !stopped, big == nil { player.play() }
    }

    private func seekToChase() {
        guard let to = chase, !stopped else { seeking = false; return }
        chase = nil
        seeking = true
        player.seek(to: CMTime(seconds: to, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.seekToChase() }
        }
    }

    /// The card's Full Screen button: the clip in the system's player (its own play and pause, scrubber and AirPlay),
    /// from where it is, over everything. Its close brings the card back with the clip where the player left it.
    func openFullScreen() {
        guard !stopped, big == nil, looper != nil, let top = NativePlayer.top(), top.presentedViewController == nil,
              !top.isBeingPresented, !top.isBeingDismissed else { return }
        if scrubbing { endScrub() }
        let at = player.currentTime()
        let playing = !paused
        player.pause()
        let item = AVPlayerItem(asset: asset)
        // (Clear there too, when it's clear here.)
        if toned { item.videoComposition = tone }
        let p = AVPlayer(playerItem: item)
        p.isMuted = true
        p.seek(to: at, toleranceBefore: .zero, toleranceAfter: .zero)
        let c = ReplayClipController()
        c.player = p
        c.allowsPictureInPicturePlayback = false
        // (A camera's clip, not something playing: nothing on the Lock Screen for it.)
        c.updatesNowPlayingInfoCenter = false
        // Over the card, which stays as it is underneath: the camera isn't taken for closed meanwhile.
        c.modalPresentationStyle = .overFullScreen
        c.onLeaving = { [weak self, weak p] in
            self?.bigPlaying = (p?.timeControlStatus ?? .paused) != .paused
        }
        c.onGone = { [weak self] in self?.bigClosed() }
        big = c
        bigPlaying = playing
        top.present(c, animated: true)
        if playing { p.play() }
        // UIKit can refuse a presentation without a word: then it's as if it had closed at once.
        Task { @MainActor [weak self, weak c] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self, let c, self.big === c, c.presentingViewController == nil else { return }
            self.bigClosed()
        }
    }

    /// The system's player has closed: the card's clip goes on from where it left it, playing if it was (from the
    /// start if it had played to its end), else paused there.
    private func bigClosed() {
        guard let c = big else { return }
        big = nil
        c.onLeaving = nil
        c.onGone = nil
        let p = c.player
        let at = p?.currentTime() ?? player.currentTime()
        p?.pause()
        c.player = nil
        guard !stopped else { return }
        let whole = itemLength
        let ended = whole > 0 && at.isNumeric && at.seconds >= whole - 0.1
        let playOn = bigPlaying || ended
        let to = ended || !at.isNumeric ? CMTime.zero : at
        paused = !playOn
        if whole > 0 { progress = min(1, max(0, to.seconds / whole)) }
        player.seek(to: to, toleranceBefore: .zero, toleranceAfter: .zero)
        if playOn, UIApplication.shared.applicationState != .background { player.play() }
    }

    /// What the system's player was doing as the app began to go away (before iOS pauses it).
    private func resigning() {
        if let p = big?.player { bigResume = p.timeControlStatus != .paused } else { bigResume = false }
    }

    /// Away from the app: paused (iOS stops a picture that can't be seen anyway).
    private func wentAway() {
        if let p = big?.player { p.pause() } else { player.pause() }
    }

    /// Back in the app: playing on as it was (a clip paused here stays paused).
    private func cameBack() {
        guard !stopped else { return }
        if let p = big?.player {
            if bigResume { p.play() }
        } else if !paused, !scrubbing, looper != nil {
            player.play()
        }
    }

    /// Its picture has gone (or it won't play): it stops, and everything that watched it goes, the looper with them.
    func stop() {
        guard !stopped else { return }
        stopped = true
        onFail = nil
        loading?.cancel()
        loading = nil
        if let t = ticker { player.removeTimeObserver(t) }
        ticker = nil
        watches.forEach { $0.invalidate() }
        watches = []
        notes.forEach { NotificationCenter.default.removeObserver($0) }
        notes = []
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
        // The system's player over it, if it's open, goes with it.
        if let c = big {
            big = nil
            c.onLeaving = nil
            c.onGone = nil
            c.player?.pause()
            c.player = nil
            Task { @MainActor in
                if c.presentingViewController != nil, !c.isBeingDismissed { c.dismiss(animated: false) }
            }
        }
    }
}

/// The system's player for an event's clip, saying when it begins to close (what it was doing then is what the
/// card's clip does next) and when it has gone (its close button, or a swipe down).
final class ReplayClipController: AVPlayerViewController {
    var onLeaving: (() -> Void)?
    var onGone: (() -> Void)?
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onLeaving?()
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil { onGone?() }
    }
}

/// An event's clip filling the camera's picture as a player: it plays from the start and loops (muted). A tap pauses
/// it, with a play symbol in the middle meanwhile, and another plays on; the thin line along the bottom is where it
/// is, and a drag across the picture moves through it (playing on when the finger lifts, if it was playing). A drag
/// that begins mostly up or down is the card's: a swipe down still closes it.
private struct ReplayClipView: View {
    let asset: AVAsset
    /// Its first frame is on screen (the picture under it can go).
    var ready: () -> Void
    /// It won't play.
    var broke: () -> Void
    /// It's up and playing (true), or gone (false).
    var shown: (ReplayClip, Bool) -> Void
    @State private var clip: ReplayClip?
    /// Its first frame has been on screen.
    @State private var up = false
    @State private var width: CGFloat = 1
    /// The drag under way, as it began: across (the clip's) or not (the card's).
    @State private var drag: (start: CGPoint, across: Bool)?
    /// A finger is dragging on the picture (false again however the drag ends, cancelled too).
    @GestureState private var dragging = false

    var body: some View {
        ZStack {
            if let clip {
                ReplayClipSurface(clip: clip, ready: {
                    guard !clip.stopped else { return }
                    up = true
                    ready()
                    shown(clip, true)
                }, gone: {
                    // (Said after this update: it goes as the view does.)
                    Task { @MainActor in shown(clip, false) }
                    clip.stop()
                })
                // (Only a picture: the touches are the gestures below, over the whole of it.)
                .allowsHitTesting(false)
                if up {
                    ReplayClipMarks(clip: clip)
                    ReplayClipLine(clip: clip)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if up { clip?.toggle() } }
        .simultaneousGesture(scrub)
        .onChange(of: dragging) { _, now in if !now { endDrag() } }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
        .onAppear {
            guard clip == nil else { return }
            let c = ReplayClip(asset: asset)
            c.onFail = broke
            clip = c
        }
    }

    /// Across the picture, through the clip: the whole width is the whole clip, from where it was. Decided as the drag
    /// begins, as the card decides it (`CameraLiveView.cardSwipe`), on the same measure.
    private var scrub: some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .updating($dragging) { _, on, _ in on = true }
            .onChanged { v in
                // Decided once, as the drag begins: a drag begun before the clip's first frame is the card's for good
                // (decided later, with the card already moving, it could be both).
                if drag?.start != v.startLocation {
                    let across = up && clip != nil && abs(v.translation.width) > abs(v.translation.height)
                    drag = (start: v.startLocation, across: across)
                    if across { clip?.beginScrub() }
                }
                guard drag?.across == true, let clip else { return }
                clip.scrub(by: Double(v.translation.width / width))
            }
            .onEnded { _ in endDrag() }
    }

    private func endDrag() {
        if drag?.across == true { clip?.endScrub() }
        drag = nil
    }
}

/// The play symbol in the middle while the clip is paused (a tap on it, or anywhere on the picture, plays it on).
private struct ReplayClipMarks: View {
    let clip: ReplayClip

    var body: some View {
        ZStack {
            if clip.paused && !clip.scrubbing {
                GlassCircle(symbol: "play.fill", size: 52) { clip.toggle() }
                    .accessibilityLabel("Play")
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.15), value: clip.paused && !clip.scrubbing)
    }
}

/// Where the clip is: a thin line along the bottom edge of the picture, between the card's rounded corners, a little
/// thicker while a finger moves through it.
private struct ReplayClipLine: View {
    let clip: ReplayClip

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.25))
            Capsule().fill(.white).scaleEffect(x: CGFloat(clip.progress), y: 1, anchor: .leading)
        }
        .frame(height: clip.scrubbing ? 5 : 3)
        .shadow(color: .black.opacity(0.35), radius: 1.5)
        // (Clear of the card's corners, whose curve runs a little past their 28 points.)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.easeOut(duration: 0.15), value: clip.scrubbing)
        .allowsHitTesting(false)
    }
}

/// The clip's picture: the player's layer, the whole picture in its frame.
private struct ReplayClipSurface: UIViewRepresentable {
    let clip: ReplayClip
    /// Its first frame is on screen.
    var ready: () -> Void
    /// It has gone from the screen.
    var gone: () -> Void

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var readyWatch: NSKeyValueObservation?
        var gone: (() -> Void)?
    }

    func makeUIView(context: Context) -> Surface {
        let v = Surface()
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = clip.player
        let ready = self.ready
        v.readyWatch = v.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { ready() }
        }
        v.gone = gone
        return v
    }

    func updateUIView(_ v: Surface, context: Context) {}

    static func dismantleUIView(_ v: Surface, coordinator: ()) {
        v.readyWatch?.invalidate()
        v.readyWatch = nil
        v.playerLayer.player = nil
        let gone = v.gone
        v.gone = nil
        gone?()
    }
}
#endif

#if os(tvOS)
/// Apple TV: a short clip playing on a loop, muted, filling its frame: a file on this device, or Google's clip as it
/// streams in.
private struct LoopingClip: UIViewRepresentable {
    let asset: AVAsset
    /// Its first frame is on screen.
    var onReady: () -> Void = {}

    final class ClipView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var looper: AVPlayerLooper?
        var ready: NSKeyValueObservation?
        var active: NSObjectProtocol?
        /// The clip's curve being worked out, and the watch for a clip that won't play through it.
        var loading: Task<Void, Never>?
        var broke: [NSKeyValueObservation] = []
        /// Back in the app: the clip plays on (paused in the background, it stayed on one frame).
        func resume() { playerLayer.player?.play() }

        /// Plays [asset] on a loop: through [tone] when it has one (made clear the way its picture was: `ClipTone`),
        /// and as it came if it won't play that way.
        func begin(_ asset: AVAsset, tone: AVVideoComposition?) {
            guard let player = playerLayer.player as? AVQueuePlayer else { return }
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 1
            if let tone { item.videoComposition = tone }
            let looper = AVPlayerLooper(player: player, templateItem: item)
            self.looper = looper
            broke.forEach { $0.invalidate() }
            broke = []
            if tone != nil {
                let again: () -> Void = { [weak self, weak looper] in
                    DispatchQueue.main.async {
                        guard let self, let looper, self.looper === looper,
                              looper.status == .failed || player.currentItem?.status == .failed else { return }
                        looper.disableLooping()
                        player.removeAllItems()
                        self.begin(asset, tone: nil)
                    }
                }
                broke = [looper.observe(\.status, options: [.new]) { _, _ in again() },
                         player.observe(\.currentItem?.status, options: [.new]) { _, _ in again() }]
            }
            player.play()
        }
    }

    func makeUIView(context: Context) -> ClipView {
        let v = ClipView()
        let player = AVQueuePlayer()
        player.isMuted = true
        // Plays as soon as there's a frame, rather than waiting to buffer more (a few seconds of clip).
        player.automaticallyWaitsToMinimizeStalling = false
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspect
        let ready = onReady
        v.ready = v.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async { ready() }
        }
        v.active = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                          queue: .main) { [weak v] _ in
            MainActor.assumeIsolated { v?.resume() }
        }
        // A clip on this Apple TV is made clear as it plays. (Google's clip still streaming in plays as it comes: its
        // frames can't be read ahead without holding it up. Its file follows in a moment.)
        let clip = asset
        if (clip as? AVURLAsset)?.url.isFileURL == true {
            v.loading = Task { @MainActor [weak v] in
                let tone = await ClipTone.composition(for: clip)
                guard !Task.isCancelled, let v else { return }
                v.begin(clip, tone: tone)
            }
        } else {
            v.begin(clip, tone: nil)
        }
        return v
    }

    func updateUIView(_ v: ClipView, context: Context) {}

    static func dismantleUIView(_ v: ClipView, coordinator: ()) {
        if let a = v.active { NotificationCenter.default.removeObserver(a) }
        v.active = nil
        v.ready?.invalidate(); v.ready = nil
        v.loading?.cancel(); v.loading = nil
        v.broke.forEach { $0.invalidate() }
        v.broke = []
        v.playerLayer.player?.pause()
        v.looper = nil
    }
}
#endif
#endif


/// A camera tile's glow after an alert: the app icon's cyan, breathing round its edge, gone a minute after the alert.
private struct AlertGlow: View {
    let since: Date
    @State private var bright = false
    @State private var over = false
    /// Faded away and taken off the tile: its breathing repeats for as long as it's there, seen or not.
    @State private var gone = false

    var body: some View {
        if !gone {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(IconPalette.cyan.opacity(bright ? 0.95 : 0.35), lineWidth: bright ? 2.5 : 1.5)
                .shadow(color: IconPalette.cyan.opacity(bright ? 0.7 : 0.2), radius: bright ? 12 : 4)
                .opacity(over ? 0 : 1)
                .allowsHitTesting(false)
                .onAppear { withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { bright = true } }
                .task {
                    let left = max(0, 60 - Date().timeIntervalSince(since))
                    try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000))
                    // (Taken off the tile meanwhile: nothing to fade.)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.6)) { over = true }
                    // Gone once it has faded, rather than breathing unseen (every frame, beside Home's scrolling)
                    // until something else about the tile changes.
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    if !Task.isCancelled { gone = true }
                }
        }
    }
}
