import SwiftUI
import UIKit
import ImageIO
import AVKit
import WoodruffKit

// The cameras' alerts on Apple TV, at the top right ("Person seen", "Front Driveway · now"): a card with the event's
// picture where nothing plays under it (about nine seconds, a ring of the doorbell eighteen, with a chime: `TVChime`), and over a film a small
// Liquid Glass pill with a round picture of who or what was seen (about five seconds). The Mac Studio (the hub) hears Google's
// camera events and keeps its last few alerts for the Apple TVs (CameraShare's GET /events); the Apple TV asks it
// twice a second, at home or through Tailscale, and never listens to Google itself for these. Selecting the pill
// opens that camera with the event's picture; Back puts it away. It never takes the remote's focus by itself, and
// over a video or an open camera it only shows (nothing there can move to it). While its card is up in the app, the
// remote's Play/Pause opens the camera from wherever the remote is (`takePlayPause`; the card says so).

@MainActor
@Observable
final class TVAlerts {
    static let shared = TVAlerts()

    struct Item: Identifiable, Equatable {
        /// The event's short id.
        let id: String
        let camera: String
        let name: String
        let title: String
        /// When it happened, by this Apple TV's clock.
        let at: Date
        var thumb: UIImage?
        /// The event's picture, kept for the replay when the camera is opened.
        var picture: URL?
        var event: String?
        var clip: String?
        /// When it came on screen.
        var shownAt = Date()
        /// For its line in the family's log: when the event happened (by this Apple TV's clock), what its picture is,
        /// and whether the round picture is cut close on who or what was seen.
        var happened: Date? = nil
        var source = "none yet"
        var cut = false
        /// The Mac Studio's word for it: person, door, motion, vehicle or event.
        var kind = "event"
        /// The event's picture at the card's size, on who or what was seen (nil: the small pill everywhere).
        var card: UIImage?

        /// The doorbell rang: it stays longer, and goes ahead of what's waiting.
        var ring: Bool { kind == "door" }

        static func == (a: Item, b: Item) -> Bool { a.id == b.id && a.thumb === b.thumb && a.card === b.card }
    }

    /// The alert on screen.
    private(set) var current: Item?
    /// Something covers the app (a video playing, a camera open, a sheet): the pill shows in its own window above it,
    /// where the remote can't reach it, instead of in the app.
    private(set) var covered = false
    /// The remote is on the pill: it stays until the remote moves off or it's selected.
    @ObservationIgnored var holding = false

    @ObservationIgnored private var queue: [Item] = []
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// The Mac's time of the newest alert seen: only newer ones are asked for.
    @ObservationIgnored private var cursor: Int64?
    @ObservationIgnored private var seen: [String: Date] = [:]
    /// When the Mac Studio last answered for alerts. The TV this Apple TV is plugged into is told Woodruff is on its
    /// screen only while that's recent: told so with the Mac Studio out of reach, it held its own alerts for a pill
    /// that could never come.
    @ObservationIgnored private var answeredAt = Date.distantPast
    private var reachable: Bool { Date().timeIntervalSince(answeredAt) < 12 }
    /// The alerts whose first picture is still being fetched, and a better picture that came for one meanwhile.
    @ObservationIgnored private var preparing: Set<String> = []
    @ObservationIgnored private var better: [String: Shot] = [:]
    /// The address that answered last, tried first next time.
    @ObservationIgnored private var good: String?
    @ObservationIgnored private var window: UIWindow?
    /// The screen saver (or Control Center) is over the app: alerts wait for it to go, newest few, as one shown under
    /// it was over before anybody saw it.
    @ObservationIgnored private var held = false
    /// The ring whose chime has played.
    @ObservationIgnored private var chimed: String?

    private static let shownFor: TimeInterval = 5
    /// Where nothing plays under it: long enough to move up to it and press Select (five seconds wasn't).
    private static let shownForOpen: TimeInterval = 9
    /// A ring of the doorbell.
    private static let shownForRing: TimeInterval = 18
    /// What each picture is, for the family's log.
    private static let eventSource = "the Mac Studio’s picture of it"
    private static let nowSource = "the camera’s picture now"
    /// How long one stays at least when another is waiting.
    private static let shownAtLeast: TimeInterval = 2.5
    /// What happened while Woodruff wasn't on screen (another app, or the screen saver) is shown when it is again,
    /// back this far, the newest `missedAtMost` of it. (Only the last minute was, and anything under the screen saver
    /// went by unseen.)
    private static let missedFor: TimeInterval = 600
    private static let missedAtMost = 3
    private static let slide = Animation.spring(response: 0.5, dampingFraction: 0.86)

    // MARK: Asking the Mac Studio

    func start() {
        guard loop == nil, !Demo.isOn else { return }
        // Back from another app: the connections to the Mac Studio kept from before are dead, and the first alert's
        // picture asked down one waited out its three seconds (the alert came up without it). Each starts afresh.
        URLSession.shared.flush {}
        // (An earlier build's alert pictures, in the temporary folder: let go.)
        Task.detached(priority: .utility) { Self.tidy() }
        // Not counted as in reach until the Mac Studio has answered.
        answeredAt = .distantPast
        // Twice a second (a few bytes each time, from a Mac in the same house). It was every three seconds, then
        // every one, and an alert reached the Apple TV that long after the phones had it.
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                if let self {
                    self.tellScreen(!self.held && self.reachable)
                    self.forgetFilmMode()
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    // MARK: The TV this Apple TV is plugged into

    /// The TV last told that Woodruff is on its screen here (Settings → Watch → This Apple TV's Screen, or the question
    /// asked once: `TVScreenQuestion`), and when. Told every few seconds while it is: the TV's own Woodruff then leaves
    /// the cameras' alerts to this pill. Both showed, the TV's card over the Apple TV's pill.
    @ObservationIgnored private var toldScreenID: String?
    @ObservationIgnored private var toldScreenAt = Date.distantPast
    /// What's said to the TVs, one after another, so a word never overtakes one said before it (an "off" that got
    /// there first was undone by the "on" before it).
    @ObservationIgnored private var saying: Task<Void, Never>?
    private static let tellEvery: TimeInterval = 10
    /// How long the TV takes it for (it's told again well before).
    private static let tellFor = 25

    /// Tells the TV Woodruff is on its screen here ([on]), at most every few seconds; or, once, that it isn't any more
    /// (the app put away, the screen saver over it). Another TV chosen meanwhile, or none: the one told before hears at
    /// once that it isn't (it went on holding its own alerts for the rest of its 25 seconds).
    private func tellScreen(_ on: Bool) {
        guard !Demo.isOn else { return }
        let chosen = on ? (UserDefaults.standard.string(forKey: TVHandOff.screenKey) ?? "") : ""
        if let told = toldScreenID, told != chosen {
            toldScreenID = nil
            toldScreenAt = .distantPast
            say(false, to: told)
        }
        guard !chosen.isEmpty else { return }
        if chosen == toldScreenID, Date().timeIntervalSince(toldScreenAt) < Self.tellEvery { return }
        // (No way to it yet, its hub not heard from: tried again next time round.)
        guard say(true, to: chosen) else { return }
        toldScreenID = chosen
        toldScreenAt = Date()
    }

    /// Says [on] to TV [id] once everything said before it has gone (`saying`): straight to it when it's paired here,
    /// else through the hub it's linked to (`TVScreen.client`). False when there's no way to it.
    @discardableResult
    private func say(_ on: Bool, to id: String) -> Bool {
        guard let client = TVScreen.client(id) else { return false }
        let before = saying
        let from = DeviceID.value, name = UIDevice.current.name, seconds = Self.tellFor
        saying = Task.detached(priority: .utility) {
            await before?.value
            // A TV (or hub) from before this answers 404: nothing more to do.
            try? await client.appleTvSays(on, for: seconds, from: from, name: name)
        }
        return true
    }

    /// The alerts' pictures an earlier build kept in the temporary folder, deleted (they're kept where the camera's
    /// replay looks now, `CameraEventMedia.folder`, and let go from there ten minutes on).
    nonisolated private static func tidy() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("tv-alert-") { try? fm.removeItem(at: f) }
    }

    /// In the background: no asking, and nothing left on screen. What was waiting its turn waits on: it's shown on
    /// the way back while it's still recent (`onScreen`). It was thrown away.
    func pause() {
        tellScreen(false)
        loop?.cancel(); loop = nil
        timer?.cancel(); timer = nil
        holding = false
        current = nil
        covered = false
        hideWindow()
    }

    /// The Mac Studio's addresses to ask, the one that answered last first. Its home address only on the home
    /// network (`CameraShareHosts`): the family's key isn't sent to whatever has that address on another one.
    private var hosts: [String] {
        let all = CameraShareHosts.usable()
        return (good.flatMap { all.contains($0) ? [$0] : nil } ?? []) + all.filter { $0 != good }
    }

    private func url(_ host: String, _ path: String, _ items: [String: String], token: String) -> URL? {
        var c = URLComponents()
        c.scheme = "http"; c.host = host; c.port = Int(CameraShareKey.port); c.path = path
        c.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) } + [URLQueryItem(name: "k", value: token)]
        return c.url
    }

    private func poll() async {
        guard let token = CameraShareKey.token() else { return }
        for h in hosts {
            guard let u = url(h, "/events", ["since": String(cursor ?? 0)], token: token) else { continue }
            var r = URLRequest(url: u, timeoutInterval: 2)
            r.cachePolicy = .reloadIgnoringLocalCacheData
            guard let (d, resp) = try? await URLSession.shared.data(for: r), (resp as? HTTPURLResponse)?.statusCode == 200,
                  let feed = try? JSONDecoder().decode(CameraShareFeed.self, from: d) else { continue }
            if Task.isCancelled { return }
            good = h
            answeredAt = Date()
            take(feed, host: h, token: token)
            return
        }
    }

    private func take(_ feed: CameraShareFeed, host: String, token: String) {
        let first = cursor == nil
        // The Mac's clock went back (or the cursor is from before a change of Mac): from now on.
        if let c = cursor, feed.now + 60_000 < c { cursor = feed.now }
        let newest = feed.events.map(\.at).max() ?? 0
        cursor = max(cursor ?? 0, newest, first ? feed.now : 0)
        // What just happened, and what came while Woodruff was in the background (another app on screen) in the last
        // ten minutes, the newest few; none from before the app opened, beyond a few seconds.
        let back: Int64 = first ? 20_000 : Int64(Self.missedFor * 1000)
        let fresh = Array(feed.events.filter { feed.now - $0.at <= back && seen[$0.key] == nil }.sorted { $0.at < $1.at }
            .suffix(Self.missedAtMost)) + feed.events.filter { seen[$0.key] != nil }
        seen = seen.filter { $0.value.timeIntervalSinceNow > -3600 }
        for e in fresh {
            // The same alert again: the Mac Studio found a better picture for it after it went. Put in its place while
            // it's still on screen or waiting.
            if seen[e.key] != nil {
                if current?.id == e.key || preparing.contains(e.key) || queue.contains(where: { $0.id == e.key }) {
                    Task { if let shot = await self.shot(e, host: host, token: token) { self.update(e.key, shot) } }
                }
                continue
            }
            seen[e.key] = Date()
            let at = Date().addingTimeInterval(-Double(max(0, feed.now - e.at)) / 1000)
            let happened = e.happened.map { Date().addingTimeInterval(-Double(max(0, feed.now - $0)) / 1000) }
            Task { await self.prepare(e, at: at, happened: happened, host: host, token: token) }
        }
    }

    /// An alert's picture, kept for the replay, and its round thumbnail: which picture it is, and whether the round
    /// one is cut close on who or what was seen.
    private struct Shot {
        var file: URL?
        var thumb: UIImage?
        var card: UIImage?
        var source: String
        var cut: Bool
    }

    /// The alert, shown with its picture and round thumbnail when they've come within two seconds; else shown at once
    /// without them, and they're put in when they come. (It waited for them, three seconds and more for each address
    /// that didn't answer.)
    private func prepare(_ e: CameraShareEvent, at: Date, happened: Date?, host: String, token: String) async {
        preparing.insert(e.key)
        let getting = Task { await self.shot(e, host: host, token: token) }
        var soon = await FirstOf<Shot>(1).run([{ await getting.value }], deadline: Date().addingTimeInterval(2))
        preparing.remove(e.key)
        // The Mac Studio's own picture of the event came meanwhile (it says each alert as soon as it has decided on
        // it, and again once its picture is kept): that one.
        if let b = better.removeValue(forKey: e.key), soon == nil || b.source == Self.eventSource { soon = b }
        let item = Item(id: e.key, camera: e.camera, name: e.name, title: e.title, at: at, thumb: soon?.thumb,
                        picture: soon?.file, event: e.event, clip: e.clip, happened: happened,
                        source: soon?.source ?? "none yet", cut: soon?.cut ?? false, kind: e.kind, card: soon?.card)
        // The app went to the background meanwhile: it waits with the others for the way back.
        guard loop != nil else {
            queue.removeAll { $0.id == item.id }
            queue.append(item)
            if queue.count > Self.missedAtMost { queue.removeFirst(queue.count - Self.missedAtMost) }
            return
        }
        enqueue(item)
        if soon == nil {
            if let late = await getting.value { update(e.key, late); return }
            // No picture at all (the camera's stream on the Mac Studio had stopped): asked once more in a moment, as
            // the first ask starts it again.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard loop != nil, current?.id == e.key || queue.contains(where: { $0.id == e.key }) else { return }
            if let again = await shot(e, host: host, token: token) { update(e.key, again) }
        }
    }

    /// The picture of an alert on screen or waiting, put in its place. (The camera's picture now never takes the
    /// place of the Mac Studio's picture of the event.)
    private func update(_ id: String, _ shot: Shot) {
        if preparing.contains(id) {
            if shot.source == Self.eventSource || better[id] == nil { better[id] = shot }
            return
        }
        if let c = current, c.id == id, !(c.source == Self.eventSource && shot.source != Self.eventSource) {
            withAnimation(.smooth(duration: 0.25)) {
                if let t = shot.thumb { current?.thumb = t }
                if let f = shot.file { current?.picture = f }
                if shot.card != nil || shot.thumb != nil { current?.card = shot.card }
                current?.source = shot.source
                current?.cut = shot.cut
            }
            // In the family's log (its first line said what it came up with: "none yet", or the camera's picture now).
            if shot.thumb != nil {
                let after = String(format: "%.1f", Date().timeIntervalSince(c.shownAt))
                let what = c.thumb == nil ? "its picture" : "a better one"
                Diagnostics.shared.noteAlert("\(c.name): \(what) put in \(after) s after its alert came up: \(shot.source), \(shot.cut ? "close on its subject" : "whole")")
            }
        }
        for i in queue.indices where queue[i].id == id && !(queue[i].source == Self.eventSource && shot.source != Self.eventSource) {
            if let t = shot.thumb { queue[i].thumb = t }
            if let f = shot.file { queue[i].picture = f }
            if shot.card != nil || shot.thumb != nil { queue[i].card = shot.card }
            queue[i].source = shot.source
            queue[i].cut = shot.cut
        }
    }

    /// The alert's line in the family's log, as it comes on screen (it reaches the Mac Studio's log from here).
    private func noteShown(_ a: Item) {
        Diagnostics.shared.noteAlert(CameraEventMedia.alertLine(camera: a.name, title: a.title, happened: a.happened,
                                                                picture: a.source, cut: a.cut))
    }

    /// The event's picture (else the camera's picture now) and its round thumbnail on who or what was seen; nil when
    /// neither picture could be had.
    private func shot(_ e: CameraShareEvent, host: String, token: String) async -> Shot? {
        var data: Data?
        var source = ""
        let order = [host] + hosts.filter { $0 != host }
        for (path, id) in [("/event", e.key), ("/still", e.camera)] where data == nil {
            for h in order {
                guard let u = url(h, path, ["id": id], token: token) else { continue }
                var r = URLRequest(url: u, timeoutInterval: 3)
                r.cachePolicy = .reloadIgnoringLocalCacheData
                // No answer from this address: the next one.
                guard let (d, resp) = try? await URLSession.shared.data(for: r),
                      let http = resp as? HTTPURLResponse else { continue }
                let code = http.statusCode
                // The camera's picture now, only when it is: the Mac Studio says how old the one it has is, and one
                // from before the event (its stream stopped a while) showed a drive nobody was on yet.
                let age = path == "/still" ? http.value(forHTTPHeaderField: "X-Frame-Age").flatMap(Double.init) ?? 0 : 0
                if code == 200, d.count > 500, age <= 30 {
                    data = d
                    source = path == "/event" ? Self.eventSource : Self.nowSource
                }
                // An answer, picture or not: the Mac's other addresses would say the same (they're the same Mac), and
                // away from home its home address only times out, holding the alert up three seconds or more.
                break
            }
        }
        guard let data else { return nil }
        // Kept where the camera's replay looks for the event's picture (`CameraEventMedia.cached`): the camera opened
        // from the alert shows this one at once and asks nobody. Kept in the temporary folder under another name,
        // the replay asked Google for a snapshot these cameras never make, each ask one of the ten camera commands
        // the family has a minute.
        let folder = CameraEventMedia.folder ?? FileManager.default.temporaryDirectory
        let u = folder.appendingPathComponent("\(e.key).jpg")
        let focus = CameraEventMedia.focus(e.focus)
        let kind = SubjectCrop.kind(e.title)
        // Kept, made round and cut for the card, all off the main thread.
        let made = await Task.detached(priority: .userInitiated) { () -> (file: URL?, round: (image: UIImage, cut: Bool)?, card: UIImage?) in
            let kept = (try? data.write(to: u, options: .atomic)) != nil
            return (file: kept ? u : nil, round: Self.roundThumb(data, focus: focus, kind: kind), card: Self.card(data, focus: focus))
        }.value
        return Shot(file: made.file, thumb: made.round?.image, card: made.card, source: source, cut: made.round?.cut ?? false)
    }

    /// The event's picture for the card: a 16:9 window of it on who or what was seen (the Mac's framing), never under
    /// 960 pixels across in the picture, so it's never enlarged (a person across a yard, cut tight and stretched, is a
    /// fog); the whole picture when nobody was picked out. Nil when the picture is too small for a card.
    nonisolated private static func card(_ data: Data, focus: CGRect?) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: CameraEventMedia.fullSide,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        guard let window = SubjectCrop.cardWindow(focus: focus, width: image.width, height: image.height),
              let cut = image.cropping(to: window.integral) else { return nil }
        // Twice the card's 480 by 270 points: its size on a 4K screen.
        let out = CGSize(width: 960, height: 540)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let made = UIGraphicsImageRenderer(size: out, format: format).image { _ in UIImage(cgImage: cut).draw(in: CGRect(origin: .zero, size: out)) }
        return made.preparingForDisplay() ?? made
    }

    /// A square of the picture on its subject (the Mac's framing, else found here), small enough for the pill. Cut
    /// from the picture at its full size when the Mac says where the subject is (somebody across a room is a small
    /// part of it); looked for here in a smaller copy. [cut]: it's on a subject (else the picture's middle).
    nonisolated private static func roundThumb(_ data: Data, focus: CGRect?, kind: SubjectCrop.Kind) -> (image: UIImage, cut: Bool)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: focus != nil ? CameraEventMedia.fullSide : 1280,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary)
        else { return nil }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 0, h > 0 else { return nil }
        let unit = focus ?? (kind == .whole ? nil : SubjectCrop.unitFocus(in: image, kind: kind))
        var square: CGRect
        if let unit {
            let f = CGRect(x: unit.minX * w, y: unit.minY * h, width: unit.width * w, height: unit.height * h)
            let side = min(max(f.width, f.height), min(w, h))
            square = CGRect(x: f.midX - side / 2, y: f.midY - side / 2, width: side, height: side)
        } else {
            let side = min(w, h)
            square = CGRect(x: (w - side) / 2, y: (h - side) / 2, width: side, height: side)
        }
        // Kept inside the picture.
        square.origin.x = min(max(0, square.minX), w - square.width)
        square.origin.y = min(max(0, square.minY), h - square.height)
        guard let cropped = image.cropping(to: square.integral) else { return nil }
        // Clear on its own tones, as the iPhones' close-up is (a car across the street from the porch came out milky).
        let cut = PictureTone.clarified(cropped) ?? cropped
        let out = CGSize(width: 192, height: 192)
        let made = UIGraphicsImageRenderer(size: out).image { _ in UIImage(cgImage: cut).draw(in: CGRect(origin: .zero, size: out)) }
        return (image: made.preparingForDisplay() ?? made, cut: unit != nil)
    }

    // MARK: On screen

    private func enqueue(_ a: Item) {
        // Under the screen saver: kept for when it goes (newest few).
        if held {
            queue.removeAll { $0.id == a.id }
            queue.append(a)
            if queue.count > Self.missedAtMost { queue.removeFirst(queue.count - Self.missedAtMost) }
            return
        }
        if let c = current, c.camera == a.camera, !holding {
            // The same camera again: the newer one takes its place.
            noteShown(a)
            withAnimation(.smooth(duration: 0.25)) { current = a }
            return
        }
        if current == nil, timer == nil { show(a); return }
        // The doorbell: now, ahead of what's waiting. What it takes the place of comes back after it when it had
        // hardly been up.
        if a.ring {
            if let c = current, Date().timeIntervalSince(c.shownAt) < Self.shownAtLeast { queue.insert(c, at: 0) }
            show(a)
            return
        }
        // Waiting: each is shown in turn, a few seconds each (none more than a minute after it came: `next`). Only the
        // newest two were kept, and a third alert in the same moment was never shown.
        queue.append(a)
        if queue.count > 8 { queue.removeFirst(queue.count - 8) }
    }

    private func show(_ a: Item) {
        var a = a
        a.shownAt = Date()
        noteShown(a)
        covered = Self.appCovered(except: window)
        if covered { showWindow() }
        // Its camera's tile glows for a minute, as on the iPhone: easy to find once the card has gone.
        CameraStreams.shared.noteAlert(a.camera)
        // The doorbell just rang, and nothing plays or is open here: its chime, once. Never over a film or a camera,
        // and not for a ring caught up on later.
        if a.ring, !covered, chimed != a.id, Date().timeIntervalSince(a.at) < 45 {
            chimed = a.id
            TVChime.ring()
        }
        withAnimation(Self.slide) { current = a }
        timer?.cancel()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, let c = self.current else { return }
                // A video started (or ended) under it: it moves to where it can be seen. (Nothing over the app any more:
                // its window asks for no film's picture mode, unless Woodruff's own player is between two films.)
                let now = Self.appCovered(except: self.window)
                if now != self.covered {
                    if now { self.showWindow() } else { self.window?.avDisplayManager.preferredDisplayCriteria = FilmScreen.filmCriteria }
                    withAnimation(Self.slide) { self.covered = now }
                }
                let up = Date().timeIntervalSince(c.shownAt)
                if self.holding && !self.covered && up < 60 { continue }
                // A ring stays; over a film, five seconds; with nothing playing under it, long enough to reach it.
                let stay = c.ring ? Self.shownForRing : !self.queue.isEmpty ? Self.shownAtLeast
                    : self.covered ? Self.shownFor : Self.shownForOpen
                if up >= stay { self.next(); return }
            }
        }
    }

    /// The one on screen slides away; the next waiting (if it's still recent) slides in after it.
    private func next() {
        withAnimation(Self.slide) { current = nil }
        holding = false
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard let self, !Task.isCancelled else { return }
            self.timer = nil
            self.queue.removeAll { $0.at.timeIntervalSinceNow < -Self.missedFor }
            // (Under the screen saver the rest wait for it to go: `onScreen`.)
            if !self.queue.isEmpty, !self.held { self.show(self.queue.removeFirst()); return }
            if self.current == nil { self.hideWindow() }
        }
    }

    /// Whether Woodruff is what's on screen (not under the screen saver or Control Center): the alerts that waited
    /// under it come up when it's gone, one after another.
    func onScreen(_ on: Bool) {
        guard held == on else { return }
        held = !on
        // The TV it's plugged into: told at once (its own alerts show again under the screen saver).
        if loop != nil { tellScreen(on && reachable) }
        guard on, loop != nil, current == nil, timer == nil else { return }
        queue.removeAll { $0.at.timeIntervalSinceNow < -Self.missedFor }
        if !queue.isEmpty { show(queue.removeFirst()) }
    }

    /// Back on the remote while it's on the pill: away, with any waiting.
    func dismiss() {
        queue.removeAll()
        timer?.cancel(); timer = nil
        next()
    }

    /// Selected: that camera opens with the event's picture (the same view a tapped alert opens on the iPhone).
    func open() {
        guard let a = current else { return }
        let streams = CameraStreams.shared
        // With no picture of the event there's no moment to show: straight to live (it opened on a spinner first).
        if a.picture != nil {
            streams.replay = CameraReplay(camera: a.camera, key: a.id, event: a.event, clip: a.clip, title: a.title, at: a.at,
                                          media: a.picture)
        }
        streams.requested = a.camera
        streams.openFromAlert(a.camera)
        // What was waiting behind it still shows, over the open camera (it was thrown away with this one).
        timer?.cancel(); timer = nil
        next()
    }

    /// Whether the remote's Play/Pause opens the alert on screen now: its card is up in the app, with nothing playing
    /// or open over it (over a film, a camera or a sheet the pill only shows, and the button is theirs). An alert with
    /// no card (its picture late, or too small for one) is the small pill in the app too, which says nothing of the
    /// button: a film's tile still plays its film.
    var takesPlayPause: Bool { current?.card != nil && !covered }

    /// Play/Pause on the remote while an alert's card is up: its camera opens from wherever the remote is, with no
    /// move up to the card in the seconds it's there. Whether the press was taken (else it's the caller's: a film's
    /// tile plays its film, as always).
    func takePlayPause() -> Bool {
        guard takesPlayPause else { return false }
        open()
        return true
    }

    // MARK: Over everything

    /// Whether the app has something presented over it (a video, an open camera, a sheet or an alert).
    private static func appCovered(except own: UIWindow?) -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let s = scene as? UIWindowScene else { continue }
            for w in s.windows where w !== own && !w.isHidden {
                if w.rootViewController?.presentedViewController != nil { return true }
            }
        }
        return false
    }

    /// A window of its own above the app's (and anything it presents), which never takes the remote.
    private func showWindow() {
        if window == nil {
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            let w = UIWindow(windowScene: scene)
            w.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 50)
            w.backgroundColor = .clear
            w.isUserInteractionEnabled = false
            let host = UIHostingController(rootView: TVAlertLayer(windowed: true).preferredColorScheme(.dark))
            host.view.backgroundColor = .clear
            w.rootViewController = host
            window = w
        }
        // Over a film the TV is in the film's picture mode: this window asks for the same, so a pill coming up (or
        // going) never sends the TV back to the menus' mode (it went to 60 pictures a second under a 24-frame film).
        window?.avDisplayManager.preferredDisplayCriteria = filmCriteria()
        window?.isHidden = false
    }

    /// The picture mode the film on screen asks the TV for, nil with none: Woodruff's own player's
    /// (`FilmScreen.filmCriteria`), else what Apple's player asked for. AVKit asks on the app's own window only, so over
    /// a film in Apple's player this window asked for nothing, and the TV's picture went dark as each pill came and went.
    private func filmCriteria() -> AVDisplayCriteria? {
        if let c = FilmScreen.filmCriteria { return c }
        for scene in UIApplication.shared.connectedScenes {
            guard let s = scene as? UIWindowScene else { continue }
            for w in s.windows where w !== window && !w.isHidden {
                if let c = w.avDisplayManager.preferredDisplayCriteria { return c }
            }
        }
        return nil
    }

    /// The window away. (What picture mode it asks for is the film's while one shows, and nothing once it's over:
    /// `FilmScreen` sees to both for Woodruff's own player, `forgetFilmMode` for Apple's.)
    private func hideWindow() {
        window?.isHidden = true
    }

    /// The window put away asks for no picture mode once no film does: the one Apple's player asked for, taken while a
    /// pill was over its film, goes once that film has closed.
    private func forgetFilmMode() {
        guard let w = window, w.isHidden, w.avDisplayManager.preferredDisplayCriteria != nil, filmCriteria() == nil else { return }
        w.avDisplayManager.preferredDisplayCriteria = nil
    }
}

/// Where the pill goes, at the top right of the screen: in the app (where the remote can move up to it), or in its
/// own window over a video ([windowed]).
struct TVAlertLayer: View {
    var windowed = false
    private let alerts = TVAlerts.shared
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
            if let a = alerts.current, alerts.covered == windowed {
                Group {
                    if windowed {
                        // Over a film or an open camera: the small pill, a ring's a little larger.
                        TVAlertPill(alert: a)
                            .scaleEffect(a.ring ? 1.2 : 1, anchor: .topTrailing)
                    } else {
                        // On the remote it gets tvOS's own highlight, in its own shape: it lifts and catches the light
                        // while the remote is on it (nothing drawn by hand, and no white platter).
                        Button { alerts.open() } label: {
                            if let card = a.card {
                                // Nothing plays under it: the event's picture large enough to see who it is.
                                TVAlertCard(alert: a, picture: card, hint: true)
                                    .contentShape(.hoverEffect, RoundedRectangle(cornerRadius: TVAlertCard.corner, style: .continuous))
                                    .hoverEffect(.highlight)
                            } else {
                                TVAlertPill(alert: a)
                                    .contentShape(.hoverEffect, Capsule())
                                    .hoverEffect(.highlight)
                            }
                        }
                            .buttonStyle(.borderless)
                            .buttonBorderShape(a.card != nil ? .roundedRectangle(radius: TVAlertCard.corner) : .capsule)
                            .focused($focused)
                            .onExitCommand { alerts.dismiss() }
                            .focusSection()
                    }
                }
                .padding(.top, 60)
                .padding(.trailing, 70)
                .transition(AnyTransition.offset(x: 160, y: -240).combined(with: .opacity))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(!windowed)
        .onChange(of: focused) { _, f in alerts.holding = f }
    }
}

/// On the app's pages: while an alert's card is up, the remote's Play/Pause opens its camera. Heard here only then
/// (no action otherwise: the button is left to whoever else wants it), and only where the remote is on nothing that
/// uses the button itself; a film's tile, which does, asks `TVAlerts.takePlayPause` first. (Its own view, so the
/// pages under it aren't made again as each alert comes and goes.)
struct TVAlertPlayPause: ViewModifier {
    private let alerts = TVAlerts.shared

    func body(content: Content) -> some View {
        content.onPlayPauseCommand(perform: alerts.takesPlayPause ? { _ = alerts.takePlayPause() } : nil)
    }
}

/// The card, where nothing plays under it: the event's picture (480 by 270 points) over the same two lines, and a
/// third that says what Play/Pause does.
struct TVAlertCard: View {
    let alert: TVAlerts.Item
    let picture: UIImage
    /// Says that Play/Pause opens the camera (`TVAlerts.takePlayPause`): the card in the app, never over a film.
    var hint = false
    static let corner: CGFloat = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(uiImage: picture)
                .resizable()
                .scaledToFill()
                .frame(width: 480, height: 270)
                .clipped()
            VStack(alignment: .leading, spacing: 3) {
                Text(alert.title)
                    .font(.system(size: 29, weight: .bold))
                    .foregroundStyle(.white)
                TimelineView(.periodic(from: .now, by: 15)) { ctx in
                    Text("\(alert.name) · \(TVAlertPill.ago(alert.at, now: ctx.date))")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
                if hint {
                    Text("Play/Pause opens the camera")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .lineLimit(1)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(width: 480, alignment: .leading)
        }
        .clipShape(RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Self.corner, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// The pill: the round picture, the title, and the camera with how long ago. Its words are read from across the
/// room: 29 and 23 points (nothing on Apple TV is smaller than 23), in the same shape as before, half as large again.
struct TVAlertPill: View {
    let alert: TVAlerts.Item

    var body: some View {
        HStack(spacing: 16) {
            Group {
                if let t = alert.thumb {
                    Image(uiImage: t).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.15)
                }
            }
            .frame(width: 72, height: 72)
            .clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(alert.title)
                    .font(.system(size: 29, weight: .bold))
                    .foregroundStyle(.white)
                TimelineView(.periodic(from: .now, by: 15)) { ctx in
                    Text("\(alert.name) · \(Self.ago(alert.at, now: ctx.date))")
                        .font(.system(size: 23, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 12)
        .padding(.trailing, 27)
        .frame(width: 480, height: 96)
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .combine)
    }

    static func ago(_ at: Date, now: Date) -> String {
        let s = Int(now.timeIntervalSince(at))
        if s < 60 { return "now" }
        if s < 3600 { return "\(s / 60) min ago" }
        return at.formatted(date: .omitted, time: .shortened)
    }
}

/// The Apple TV's own diagnostics lines (how each film played, freezes), sent to the Mac Studio's camera share: its
/// settings don't reach the Macs from where it is, so they're read there (appletv.log) instead.
@MainActor
enum TVDiagnosticsRelay {
    static func send(kind: String, detail: String, build: String) {
        guard let token = CameraShareKey.token() else { return }
        // (Its home address only on the home network, as everything else asked of it: `CameraShareHosts`.)
        let hosts = CameraShareHosts.usable()
        guard !hosts.isEmpty else { return }
        let name = UIDevice.current.name
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        let query = [("n", name), ("b", build), ("t", kind), ("d", detail), ("k", token)].map { URLQueryItem(name: $0.0, value: enc($0.1)) }
        Task.detached(priority: .utility) {
            for h in hosts {
                var c = URLComponents()
                c.scheme = "http"; c.host = h; c.port = Int(CameraShareKey.port); c.path = "/diag"
                c.percentEncodedQueryItems = query
                guard let u = c.url else { continue }
                var r = URLRequest(url: u, timeoutInterval: 4)
                r.cachePolicy = .reloadIgnoringLocalCacheData
                if let (_, resp) = try? await URLSession.shared.data(for: r), let code = (resp as? HTTPURLResponse)?.statusCode, code < 300 { return }
            }
        }
    }
}
