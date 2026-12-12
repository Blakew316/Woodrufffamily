import UserNotifications
import CoreGraphics
import WidgetKit

/// Runs the moment a camera or doorbell push arrives (Woodruff can be closed): puts the picture of the event in the
/// notification, as Google Home does. The small picture the Mac sent in the push goes in at once, so the alert always
/// has one; then, at the same time, Google's clip or snapshot and the Mac Studio's full-size picture of the event are
/// asked for, and the first to come replaces it; the Mac Studio's own close-up of who or what was seen, when it comes,
/// is the alert's picture. Two seconds at most for that: the alert never waits longer (a better picture the Mac Studio
/// finds after comes in its own push, which replaces this alert quietly).
final class NotificationService: UNNotificationServiceExtension, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    /// What the alert's picture is now (for Camera Alerts' "Last alert from the Mac").
    private var what = "No picture came in time"
    /// The same for the alert's line in the family's log: what the picture is, and whether it's cut close on who or
    /// what was seen.
    private var source = "none"
    private var cut = false
    /// The alert, for that line (none for an alert already shown, which this one only replaces).
    private var entry: (camera: String, title: String, happened: Date?)?
    /// The same alert coming again (the Mac Studio's update of it with a better picture), for its own two lines in the
    /// family's log: one as it arrives, one saying what picture it went out with. An update used to leave no line at
    /// all, so when alerts were seen to lose their picture as the update came (12 December 2026), nothing said whether
    /// the update had gone out with one. These lines change nothing about how an alert is shown.
    /// [first]: when this iPhone's first alert went out, nil when it hasn't yet.
    private var update: (camera: String, first: Date?, arrived: Date)?
    /// The camera's line on the TVs & Cameras and doorbell widgets: they reload as the alert is shown.
    private var widget: WidgetLine?
    /// The alert's picture as a still for the widgets, once a better one than the push's has come.
    private var betterStill: Data?
    /// When that was taken, when it's the Mac's kept picture of the camera rather than the moment (the push's "pt").
    private var betterStillAt: Date?

    private struct WidgetLine {
        var camera: String
        var name: String
        var doorbell: Bool
    }

    /// How long the full picture is waited for when the alert has no picture yet (iOS allows about 30 seconds in all,
    /// and every alert without the Mac's small picture was held twenty for it). The Mac Studio's push for a picture it
    /// finds later replaces the alert quietly.
    private static let budget: TimeInterval = 2
    /// And when it already has the Mac's small picture. (Away from home the Mac Studio's full picture can't be reached
    /// at all, and every alert was held four seconds for it.)
    private static let quick: TimeInterval = 2
    /// And when it has that small picture and the Mac Studio's sharp one has been coming on this iPhone (the last
    /// alert that waited for it to the end got it: `CameraEventMedia.macMisses`). An iPhone asleep in a pocket has no
    /// network for its first second or two, so in two seconds its first try hung and its second had half a second:
    /// the alert went out with the push's small picture, a blur when opened, and the sharp one took its place a
    /// second later. With the Mac out of reach (away from home with Tailscale off) the first alert Google has no
    /// picture for either still waits this long, about 3.6 seconds; the ones after it wait the two seconds, until
    /// the Mac's picture comes again. (An alert that Google's picture lets go, a second and a half in, isn't counted
    /// either way.)
    private static let patient: TimeInterval = 3.6
    /// And for the same alert again (the Mac Studio's quiet update of it with a better picture): the first one stays
    /// on screen meanwhile, so nobody waits, and in two seconds the update often went out with the push's small
    /// picture in a sharp one's place.
    private static let again: TimeInterval = 6
    /// The alert's id, for the note of what picture it went out with.
    private var noteKey: String?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let c = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        lock.lock(); handler = contentHandler; content = c; lock.unlock()
        // A camera command sent Google from here (an alert's snapshot) is noted for Woodruff to tell the TVs.
        if CameraEventMedia.commandSent == nil { CameraEventMedia.commandSent = { CameraEventMedia.noteAddOnCommand() } }
        let info = request.content.userInfo
        guard let camera = info["camera"] as? String, !camera.isEmpty else { finish(noting: false); return }
        func text(_ k: String) -> String? { (info[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let event = text("event"), clip = text("clip"), thumb = text("thumb")
        let key = text("key") ?? request.identifier
        // The same alert again (the Mac's update of it with a better picture, a second Mac sending it too, or this
        // iPhone's own copy shown first): in its place, quietly, not a second sound and banner. An update whose alert
        // never reached this iPhone (it was off the network then, and Apple keeps only the newest push for it) is that
        // alert, sound and all. (Send Test Camera Alert sends the latest event again under its own id: never a repeat.)
        let test = request.content.title.hasPrefix("Test: ")
        let repeated = !test && (CameraEventMedia.pushArrived(key) || CameraEventMedia.shownHere(key))
        // When it happened (the Mac says): for the alert's line in the family's log, and for how old it is.
        let happened = text("h").flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
        // More than two minutes after its event: the Mac makes such an alert quiet (it went stale while it was made), and
        // one that reaches this iPhone that late is old news too (it was off the network, and Apple kept the push for it):
        // into the list quietly, never a sound or a Time Sensitive banner for something long over.
        let stale = happened.map { Date().timeIntervalSince($0) > 120 } ?? false
        // The Mac's picture is the camera's kept one, not the moment (nothing newer came): when it was taken. The widgets
        // say that time, and never put it over a newer picture (it can be ten minutes old).
        let keptAt = text("pt").flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
        if repeated || stale {
            c.sound = nil
            c.interruptionLevel = .passive
        } else if request.content.interruptionLevel == .passive, CameraEventMedia.notesPushes {
            // That alert, as the Mac's first alerts are: Time Sensitive, through Sleep and the other Focuses.
            c.sound = .default
            c.interruptionLevel = .timeSensitive
        }
        // Any other first alert keeps the level its push asked for: Time Sensitive from the Mac (as Google Home's
        // camera alerts are), passive for one the Mac made quiet.
        // The app doesn't show its own copy of this alert now, whatever happens to this one.
        CameraEventMedia.notePushKey(key)
        lock.lock(); noteKey = key; lock.unlock()
        let macFocus = CameraEventMedia.focus(text("f"))
        // How far into Google's clip the Mac's picture of the event is from, when it's a frame of the clip.
        let clipTime = text("t").flatMap { Double($0) }
        let title = request.content.title
        // The alert's line in the family's log, with when it happened.
        if !repeated {
            lock.lock(); entry = (camera: request.content.body, title: title, happened: happened); lock.unlock()
        }

        // The Mac's small picture first: whatever happens next, the alert has it.
        let thumbFile = thumb.flatMap { CameraEventMedia.thumbnailFile($0) }
        let thumbStill = thumbFile.flatMap { try? Data(contentsOf: $0) }
        if let thumbFile {
            if let a = CameraEventMedia.attachment(thumbFile) {
                set([a], "The Mac’s small picture attached", source: "the Mac’s small picture", cut: macFocus != nil)
            }
            // The attachment is a copy of it: this one isn't needed after.
            try? FileManager.default.removeItem(at: thumbFile)
        } else if thumb != nil {
            what = "No picture: the Mac’s small picture couldn’t be read"
        }
        // The hard stop: the alert goes with what it has. Set before anything is written to the shared container, so a
        // write held up there can't hold the alert back.
        let wait = repeated ? Self.again : hasPicture ? (CameraEventMedia.macMisses < 1 ? Self.patient : Self.quick) : Self.budget
        let deadline = Date().addingTimeInterval(wait)
        DispatchQueue.global().asyncAfter(deadline: .now() + wait + 1) { [weak self] in self?.finish() }
        // An update says it has arrived (after the hard stop is set, as every write to the shared container is): when
        // no second line follows it, this step never got to hand its alert back, and iOS showed the push as it came,
        // which has no picture.
        if repeated {
            let first = CameraEventMedia.alertWentOutAt(key)
            lock.lock(); update = (camera: request.content.body, first: first, arrived: Date()); lock.unlock()
            let after = first.map { String(format: "%.1f s after the alert went out here", Date().timeIntervalSince($0)) }
                ?? "before the alert itself has gone out here"
            CameraEventMedia.noteAlertLine("\(request.content.body): the alert’s update arrived \(after)"
                                           + (thumb == nil ? ", no picture in its push" : ""))
        }
        // The widgets' line has the event at once, dated when it happened (they reload when the alert is shown), and the
        // push's picture when it's the whole scene: a small picture cut close on who was seen isn't the camera's picture
        // (the alert's whole one goes in when it comes). The doorbell's Live Activity, which the Mac starts a moment after
        // this push, has the ring's own small picture meanwhile. The same alert again (its quiet update) changes neither:
        // its event is the one already there, and its time stays the event's.
        let line = Self.widgetLine(camera: camera, name: request.content.body, ring: text("ring") != nil)
        PhoneWidgetShare.saveCamera(id: line.camera, name: line.name, doorbell: line.doorbell,
                                    jpeg: macFocus == nil && !repeated ? thumbStill : nil, event: repeated ? nil : Self.tag(title),
                                    takenAt: keptAt, eventAt: happened)
        lock.lock(); widget = line; lock.unlock()

        Task {
            // Noted for the camera's page on this device: its list has the event whatever becomes of this alert.
            CameraEventMedia.noteAlert(key: key, camera: camera, title: title, at: happened ?? Date())
            // The Mac Studio's own close-up of who or what was seen, asked for at the same time as its whole picture:
            // cut there from the camera's full-size frame, and a small file, so it comes quickly even far from home
            // and nothing large is decoded here (this step has little memory).
            let closeUp = Slot<URL>(), whole = Slot<(file: URL, fromMac: Bool, takenAt: Date?)>()
            let closeTask: Task<Void, Never>? = thumb != nil && macFocus != nil ? Task {
                closeUp.set(await CameraEventMedia.fromMac(key: key, deadline: deadline, close: true)?.file)
            } : nil
            if closeTask == nil { closeUp.set(nil) }
            // The Mac Studio's full picture of the event (the moment it picked, with where its subject is), else
            // Google's clip or snapshot. With no picture from the Mac in the push, whichever comes first.
            let wholeTask = Task {
                whole.set(await CameraEventMedia.firstPicture(camera: camera, eventID: event, clipURL: clip, key: key, deadline: deadline,
                                                              prefersMac: thumb != nil))
            }
            // Both are waited for until the deadline, with these ways out sooner: both have come (or said they
            // won't); the whole picture came from Google, or not at all (the Mac can't be reached: its close-up
            // isn't waited for either); one of the Mac's two came, and the other hasn't eight tenths of a second on.
            var grace: Date?
            while Date() < deadline {
                let c = closeUp.state, w = whole.state
                if c.done && w.done { break }
                if w.done, w.value?.fromMac != true { break }
                if (c.value != nil || w.value != nil) && grace == nil { grace = Date().addingTimeInterval(0.8) }
                if let g = grace, Date() >= g { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            closeTask?.cancel(); wholeTask.cancel()
            let macClose = closeUp.state.value, got = whole.state.value
            // Whether the Mac Studio's picture came, for how long the next alert waits for it (`patient`). It counts
            // as not coming only when it was waited for to the end and nothing came at all. When Google's picture
            // ends the wait, a second and a half in, nothing is said either way: an iPhone still waking its Wi‑Fi
            // hasn't asked the Mac by then. (That counted against the Mac, and the next alert, on a camera Google
            // has no picture for, waited the two seconds and went out with the push's small picture.)
            let reached = macClose != nil || got?.fromMac == true
            if thumb != nil, reached || got == nil { CameraEventMedia.noteMac(reached: reached) }
            // No picture yet (the push had none): what came goes in now as it is, before anything is decoded, looked
            // at or cut from it below. That can take the second left before the hard stop, and the alert went out with
            // no picture at all, though one had come. Its close-up takes its place when it's ready in time. Nothing
            // came: the camera's latest picture, now.
            if !self.hasPicture {
                if let got {
                    let isClip = got.file.pathExtension == "mp4"
                    let named = got.fromMac ? "the Mac’s full picture" : isClip ? "Google’s clip" : "Google’s snapshot"
                    if let a = CameraEventMedia.attachment(got.file, at: isClip ? clipTime : nil) {
                        self.set([a], (got.fromMac ? "The Mac’s full picture" : named) + " attached", source: named)
                    }
                }
                if !self.hasPicture, let latest = Self.latestPicture(camera: camera), let a = CameraEventMedia.attachment(latest) {
                    self.set([a], "The camera’s latest picture attached", source: "the camera’s latest picture")
                }
            }
            // The whole picture (the Mac Studio's full-size one, or Google's snapshot or clip) is kept for the
            // camera's page as well: an event there opens full size, with the Mac Studio out of reach. And the
            // picture this alert shows, for when the whole one didn't come. The same alert again (the Mac Studio's
            // quiet update of it, with a better picture) puts its pictures in the first ones' place: the page kept
            // the first.
            if let file = got?.file { CameraEventMedia.keepAlertFile(file, key: key, replacing: repeated && got?.fromMac == true) }
            var alertPicture: URL? = macClose
            if let macClose, let a = CameraEventMedia.attachment(macClose) {
                // The Mac's close-up is the alert's picture. The widgets' still is the whole picture when it came
                // too (it's also what opening the alert replays), else the close-up itself: either is far better
                // than the push's small picture, which is what they showed when the whole picture didn't come.
                let size = CameraEventMedia.pixelSize(macClose).map { " (\($0.width)x\($0.height))" } ?? ""
                self.set([a], "The Mac’s close-up of its subject attached\(size)", source: "the Mac’s close-up", cut: true)
                // (The Mac's picture dated as the Mac said with it, else as its push says.)
                if let file = got?.file, let still = await CameraEventMedia.still(file, at: clipTime) {
                    self.keep(still: still, takenAt: got?.fromMac == true ? (got?.takenAt ?? keptAt) : nil)
                } else if let still = await CameraEventMedia.still(macClose) {
                    self.keep(still: still, takenAt: (got?.fromMac == true ? got?.takenAt : nil) ?? keptAt)
                }
            } else if let got {
                let file = got.file
                let isClip = file.pathExtension == "mp4"
                // Where who or what was seen is (the Mac says for its own picture, and for the frame of Google's clip
                // it picked; otherwise Vision finds it here), and the widget's still, from one decode. Motion: the
                // whole picture.
                var look: (still: Data?, focus: CGRect?) = (nil, nil)
                var at: Double?
                if got.fromMac {
                    look = (await CameraEventMedia.still(file), macFocus)
                } else if isClip, let clipTime {
                    look = (await CameraEventMedia.still(file, at: clipTime), macFocus)
                    at = clipTime
                } else {
                    look = await CameraEventMedia.stillAndFocus(file, title: title)
                }
                // The alert's picture: close on who or what was seen, cut from the full picture (as Google Home's
                // is); with nothing to close in on, the picture or the clip as it is.
                var shown = file
                if let focus = look.focus, let close = await CameraEventMedia.closeUp(file, focus: focus, at: at) { shown = close }
                let showsClip = shown.pathExtension == "mp4"
                if !showsClip { alertPicture = shown }
                let source = got.fromMac ? "The Mac’s full picture" : isClip ? "Google’s clip" : "Google’s snapshot"
                if let a = CameraEventMedia.attachment(shown, at: at) {
                    var all = [a]
                    // A clip also carries a still: Apple Watch shows a picture with the alert, never a video. Its own
                    // frame, else the Mac's small picture of the moment (a clip never takes the alert's picture away).
                    if showsClip, let s = Self.stillAttachment(look.still ?? thumbStill) { all.append(s) }
                    self.set(all, shown == file ? "\(source) attached" : "\(source), close on its subject, attached",
                             source: got.fromMac ? "the Mac’s full picture" : isClip ? "Google’s clip" : "Google’s snapshot", cut: shown != file)
                    if let still = look.still { self.keep(still: still, takenAt: got.fromMac ? (got.takenAt ?? keptAt) : nil) }
                } else if isClip, let still = look.still, let s = Self.stillAttachment(still) {
                    // The clip itself couldn't go in: its picture does.
                    self.set([s], "The clip’s picture attached", source: "Google’s clip, its picture")
                    self.keep(still: still)
                }
            }
            // Nothing of the moment came, and the push had no picture (the Mac had none): the camera's latest picture
            // on this iPhone when it's recent, as the Mac itself does when nothing better comes.
            if !self.hasPicture, let latest = Self.latestPicture(camera: camera), let a = CameraEventMedia.attachment(latest) {
                self.set([a], "The camera’s latest picture attached", source: "the camera’s latest picture")
            }
            // The same alert again and nothing better came for it (the Mac Studio out of reach these seconds): the
            // picture the first one had stays, not the push's small one in its place.
            if repeated, macClose == nil, got == nil, let first = CameraEventMedia.firstAlertPicture(key),
               let a = CameraEventMedia.attachment(first) {
                self.set([a], "The first alert’s picture kept", source: "the first alert’s picture",
                         cut: first.lastPathComponent != "\(key).jpg")
            }
            CameraEventMedia.keepAlertPicture(alertPicture, jpeg: thumbStill, key: key, replacing: repeated)
            self.finish()
        }
    }

    /// What one of the alert's fetches came back with, once it has: read by the wait above while the other still runs.
    private final class Slot<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private var value: T?
        func set(_ v: T?) { lock.lock(); value = v; done = true; lock.unlock() }
        var state: (done: Bool, value: T?) { lock.lock(); defer { lock.unlock() }; return (done, value) }
    }

    /// The alert's picture, unless it has already gone: what it is ([source]), and whether it's cut close on its subject.
    /// The copy made for an attachment that isn't the alert's (the one it replaces, or one that came too late) is let go:
    /// the system takes only the ones the alert goes with.
    private func set(_ attachments: [UNNotificationAttachment], _ note: String, source: String, cut: Bool = false) {
        var unused: [URL] = []
        lock.lock()
        // (Not once it's being finished: what it goes out with is what its notes say.)
        if handler != nil, !finishing, let c = content {
            let now = Set(attachments.map(\.url))
            unused = c.attachments.map(\.url).filter { !now.contains($0) }
            c.attachments = attachments
            what = note
            self.source = source
            self.cut = cut
        } else {
            unused = attachments.map(\.url)
        }
        lock.unlock()
        for u in unused { try? FileManager.default.removeItem(at: u) }
    }

    /// Whether the alert has a picture yet.
    private var hasPicture: Bool {
        lock.lock(); defer { lock.unlock() }
        return !(content?.attachments.isEmpty ?? true)
    }

    /// A better still for the widgets than the push's, unless the alert has already gone. [takenAt]: when it was taken,
    /// when that wasn't the moment (the Mac's kept picture).
    private func keep(still: Data, takenAt: Date? = nil) {
        lock.lock()
        if handler != nil { betterStill = still; betterStillAt = takenAt }
        lock.unlock()
    }

    /// [jpeg] as the alert's still, the picture Apple Watch shows (nil without one).
    private static func stillAttachment(_ jpeg: Data?) -> UNNotificationAttachment? {
        guard let jpeg else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        guard (try? jpeg.write(to: file)) != nil else { return nil }
        defer { try? FileManager.default.removeItem(at: file) }
        return CameraEventMedia.attachment(file, identifier: "still")
    }

    /// The camera's latest picture the widgets have (kept by the app and by earlier alerts), when it's at most a minute
    /// old: it goes with the alert as the event's picture. An older one isn't the camera now (alerts at a quarter to ten
    /// at night went with the drive in daylight), nor the moment: the alert goes with no picture then.
    private static func latestPicture(camera: String) -> URL? {
        guard let line = PhoneWidgetShare.loadCameras().first(where: { $0.id == camera }), let name = line.file,
              let at = line.at, Date().timeIntervalSince(at) < 60,
              let url = PhoneWidgetShare.artURL(name), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// The camera as the widgets show it: a ring always means the doorbell; otherwise the app's own doorbell flag when
    /// it has written one (a camera named "Back Door" isn't taken for the doorbell, nor a doorbell without "door" in
    /// its name lost), else what the push's name says.
    private static func widgetLine(camera: String, name: String, ring: Bool) -> WidgetLine {
        let known = PhoneWidgetShare.loadCameras().first { $0.id == camera }
        return WidgetLine(camera: camera, name: name.isEmpty ? (known?.name ?? "Camera") : name,
                          doorbell: ring || (known?.doorbell ?? name.localizedCaseInsensitiveContains("door")))
    }

    /// The camera's red tag on the widgets.
    private static func tag(_ title: String) -> String {
        let plain = title.replacingOccurrences(of: "Test: ", with: "")
        return plain.localizedCaseInsensitiveContains("person") ? "Person"
            : plain.localizedCaseInsensitiveContains("motion") ? "Motion"
            : plain.localizedCaseInsensitiveContains("door") ? "Ring" : "Event"
    }

    /// The TVs & Cameras and doorbell widgets, even with Woodruff closed: the alert's picture as the camera's latest
    /// still when a better one than the push's came (the push's, and the red tag, went in when it arrived), and only
    /// the widgets showing this camera reload (the Mac Studio's push reloads them again shortly, in case iOS put this
    /// reload off).
    private static func updateWidgets(_ line: WidgetLine, still: Data?, takenAt: Date?) {
        if let still { PhoneWidgetShare.saveCamera(id: line.camera, name: line.name, doorbell: line.doorbell, jpeg: still, takenAt: takenAt) }
        PhoneWidgetShare.reloadWidgets(showing: line.camera)
    }

    /// Out of time: shown with the picture it has (the Mac's small one at least, when the push had it). If the widgets
    /// and notes are still being written (`finish` began), the alert is handed back now and that work is left.
    override func serviceExtensionTimeWillExpire() {
        lock.lock()
        let busy = finishing
        lock.unlock()
        if busy { deliver() } else { finish() }
    }

    /// The widgets and notes are being brought up to date, the alert not handed back yet.
    private var finishing = false

    /// The alert handed back, exactly once (whoever comes first: `finish` once its work is done, or the end of time).
    private func deliver() {
        lock.lock()
        let h = handler, c = content
        handler = nil
        lock.unlock()
        if let h, let c { h(c) }
    }

    /// [noting]: a camera's alert (Camera Alerts says what picture it had). Once, however it ends (picture, hard stop or
    /// out of time): the widgets are brought up to date and its notes written, then the alert is handed back (iOS may
    /// end this step the moment it has the alert, and what came after was lost). Should that work be held up in the
    /// shared container, the end of the step's time hands the alert back without waiting for it.
    private func finish(noting: Bool = true) {
        lock.lock()
        guard handler != nil, content != nil, !finishing else { lock.unlock(); return }
        finishing = true
        let c = content, note = what, line = widget, still = betterStill, stillAt = betterStillAt
        let alert = entry, picture = source, close = cut, key = noteKey, again = update
        lock.unlock()
        let pictured = !(c?.attachments.isEmpty ?? true)
        // An update's second line: what it goes out with, and how (quietly, in the first alert's place).
        if noting, let again {
            let took = String(format: "%.1f s", Date().timeIntervalSince(again.arrived))
            let since = again.first.map { String(format: ", %.1f s after the alert", Date().timeIntervalSince($0)) } ?? ""
            let level = c?.interruptionLevel == .passive ? "quietly" : "as an alert"
            CameraEventMedia.noteAlertLine("\(again.camera): the alert’s update went out \(level) after \(took)\(since); picture: "
                                           + "\(pictured ? picture : "NONE"), \(close ? "close on its subject" : "whole"), "
                                           + "\(c?.attachments.count ?? 0) attached")
        }
        if noting, let key { CameraEventMedia.noteAlertPicture(key, small: !pictured || picture.hasSuffix("small picture")) }
        if let line { Self.updateWidgets(line, still: still, takenAt: stillAt) }
        if noting { CameraEventMedia.noteLastPush(note) }
        // Its line in the family's log, which the app passes on.
        if noting, let alert {
            // Why the Mac Studio's own picture didn't come, when the alert goes with the push's small one or none.
            let trouble = !pictured || picture.hasSuffix("small picture") ? CameraEventMedia.takeMacTrouble() : ""
            let named = (pictured ? picture : "none") + (trouble.isEmpty ? "" : " (the Mac Studio’s: \(trouble))")
            CameraEventMedia.noteAlertLine(CameraEventMedia.alertLine(camera: alert.camera, title: alert.title, happened: alert.happened,
                                                                      picture: named, cut: close))
        }
        deliver()
    }
}
