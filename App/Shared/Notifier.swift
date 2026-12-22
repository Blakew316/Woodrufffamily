import Foundation
import UserNotifications
import WoodruffKit
#if os(macOS)
import AppKit
#endif

/// Local notifications: announcements sent to this device, and TVs that go off or need attention, each with
/// actions (open the TV, hide the alert, open the remote).
@MainActor
enum Notifier {
    static let handler = NotificationHandler()
    /// The category of a camera's alert: it rides the Mac's push to the iPhones, whose alert then has the Live button.
    nonisolated static let cameraCategory = "camera.alert"

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func attach(to fleet: Fleet) {
        let center = UNUserNotificationCenter.current()
        center.delegate = handler
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "tv.alert", actions: [
                UNNotificationAction(identifier: "open", title: "View TV", options: [.foreground]),
                UNNotificationAction(identifier: "hide", title: "Hide Alert", options: []),
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: "tv.state", actions: [
                UNNotificationAction(identifier: "remote", title: "Open Remote", options: [.foreground]),
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: "message", actions: [
                UNNotificationAction(identifier: "open", title: "Open", options: [.foreground]),
            ], intentIdentifiers: []),
            // A camera's alert (`NestAlerts.post`): Live opens the camera on its live picture, without the alert's
            // moment first (a tap on the alert itself shows the moment, then live).
            UNNotificationCategory(identifier: cameraCategory, actions: [
                UNNotificationAction(identifier: "live", title: "Live", options: [.foreground]),
            ], intentIdentifiers: []),
        ])
        requestPermission()
        fleet.onChange = { event in
            let fleetAlerts = UserDefaults.standard.object(forKey: "notifyFleet") as? Bool ?? true
            switch event {
            case .message(let m, let from):
                post(m.title, m.body?.isEmpty == false ? m.body! : "From \(m.from ?? from)", id: m.id, category: "message", tv: nil, relay: false)
            case .wentOffline(let tv) where fleetAlerts:
                post("Can’t Reach \(tv.name)", "It’s on the network, but Woodruff on it isn’t answering.", id: "off-\(tv.id)", category: "tv.state", tv: tv.id)
            case .needsAttention(let tv) where fleetAlerts:
                post("\(tv.name) Needs Attention", tv.health?.first ?? (tv.link == "refused" ? "Its link stopped working." : ""),
                     id: "att-\(tv.id)", category: "tv.alert", tv: tv.id)
            case .cameOnline(let tv):
                // It answers again: its "Can't Reach" alert no longer holds, so it doesn't stay standing.
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["off-\(tv.id)"])
            default: break
            }
        }
    }

    static func post(_ title: String, _ body: String, id: String, category: String, tv: String?, relay: Bool = true) {
        let c = UNMutableNotificationContent()
        c.title = title
        // A TV's words, pointing at Settings as it is now (a TV not yet updated names older pages).
        c.body = currentSettingsPaths(body)
        c.sound = .default
        c.categoryIdentifier = category
        c.threadIdentifier = tv ?? "messages"
        if let tv { c.userInfo = ["tv": tv] }
        deliver(c, id: id, relay: relay)
    }

    /// Shows an alert here and, on the Mac that sends for the family, pushes the same alert (same ID) to every
    /// iPhone, so it arrives even when Woodruff is closed there. Returns that push, done once it has gone (its retries
    /// included): false when it reached no iPhone though it could have (`PushRelay.send`); nil when none goes.
    @discardableResult
    static func deliver(_ c: UNMutableNotificationContent, id: String, relay: Bool = true) -> Task<Bool, Never>? {
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
        #if os(macOS)
        if relay {
            let info = c.userInfo.reduce(into: [String: String]()) { out, kv in if let k = kv.key as? String, let v = kv.value as? String { out[k] = v } }
            return PushRelay.shared.relay(id: id, title: c.title, body: c.body, category: c.categoryIdentifier.isEmpty ? nil : c.categoryIdentifier, userInfo: info, sound: c.sound != nil,
                                          passive: c.interruptionLevel == .passive)
        }
        #endif
        return nil
    }
}

/// What a tap on a notification (or one of its actions) does.
final class NotificationHandler: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    // The completion-handler forms, each answered on the main thread: with the async forms the system's completion ran
    // on a background thread when the method returned, and UIKit (updating the app's snapshot after a tapped alert)
    // aborted the app.
    /// The camera events whose alert this device has shown while open (the iPhone doesn't show its own copy of one).
    @MainActor static var presentedKeys: Set<String> = []

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Kept in Notification Center too: an alert that arrives while Woodruff is open was only a passing banner.
        let key = notification.request.content.userInfo["key"] as? String
        let camera = (notification.request.content.userInfo["camera"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // An update of an alert already shown (its better picture): into the list only, not a second banner.
        let update = notification.request.content.interruptionLevel == .passive
        // A first alert, as it happens: not an update, nor one that came late or was caught up on (those have no sound).
        let fresh = !update && notification.request.content.sound != nil
        DispatchQueue.main.async {
            if let key { MainActor.assumeIsolated { _ = Self.presentedKeys.insert(key) } }
            completionHandler(update ? [.list] : [.banner, .list, .sound])
            #if os(iOS)
            // A camera alert while Woodruff is open: its camera starts connecting now, so a tap on the banner opens it
            // already live (let go again in a minute if it isn't tapped). Only for a first alert, as it happens.
            if let camera, fresh { MainActor.assumeIsolated { CameraStreams.shared.warm(camera) } }
            #endif
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.handle(response) }
            completionHandler()
        }
    }

    /// The picture or clip the alert itself carried (what the notification extension attached), copied out of the
    /// notification's store so the camera view can show the very same moment. (The copy made for the last one is let
    /// go: they were left in the temporary folder, one for every alert opened.)
    @MainActor private static func attachedMedia(_ content: UNNotificationContent) -> URL? {
        // The clip when it carried one (its still is for Apple Watch).
        guard let a = content.attachments.first(where: { $0.url.pathExtension == "mp4" }) ?? content.attachments.first else { return nil }
        let url = a.url
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + url.pathExtension)
        guard (try? FileManager.default.copyItem(at: url, to: copy)) != nil else { return nil }
        if let old = lastCopy { try? FileManager.default.removeItem(at: old) }
        lastCopy = copy
        return copy
    }

    /// The copy `attachedMedia` made last.
    @MainActor private static var lastCopy: URL?

    /// What a camera's replay shows the moment it opens, kept on this device for the event [key]: its clip in the
    /// camera's history (the Mac's, or Google's), else the clip or snapshot the notification step kept (ten minutes),
    /// else the event's whole picture in the history, else the alert's own attachment ([content]).
    @MainActor static func replayMedia(key: String, content: UNNotificationContent?) -> URL? {
        let kept = CameraEventMedia.cached(key)
        #if os(iOS)
        // (What the notification step keeps lasts ten minutes; the history keeps the Mac's clip and whole picture longer.)
        if let clip = CameraHistoryStore.has(key, "mp4") { return clip }
        if kept == nil, let whole = CameraHistoryStore.has(key, "jpg") { return whole }
        #endif
        if kept?.pathExtension == "mp4" { return kept }
        return content.flatMap { attachedMedia($0) } ?? kept
    }

    /// The doorbell's Live Activity was tapped (its link names the ring, [key]): that camera opens with the ring replayed
    /// above it, as when its alert is tapped. The alert itself, while it's still in Notification Center, gives the rest
    /// (Google's clip, the Mac's small picture).
    @MainActor static func replayRing(camera: String, key: String, at: Date?) {
        UserDefaults.standard.set("home", forKey: "section")
        CameraStreams.shared.replay = CameraReplay(camera: camera, key: key, event: nil, clip: nil, title: "Someone’s at the door",
                                                   at: at ?? Date(), media: replayMedia(key: key, content: nil), thumb: nil)
        CameraStreams.shared.requested = camera
        CameraStreams.shared.openFromAlert(camera)
        Task { @MainActor in
            let delivered = await UNUserNotificationCenter.current().deliveredNotifications()
            guard let n = delivered.first(where: { ($0.request.content.userInfo["key"] as? String) == key }),
                  CameraStreams.shared.replay?.key == key else { return }
            CameraStreams.shared.replay = Self.replay(n.request.content, camera: camera, key: key, delivered: n.date)
        }
    }

    /// The replay of the camera alert [content] (its event [key], on [camera]): dated when the event happened (the push's
    /// "h"), else when it was [delivered] (which, after its quiet update, is the update's time).
    @MainActor private static func replay(_ content: UNNotificationContent, camera: String, key: String, delivered: Date) -> CameraReplay {
        let info = content.userInfo
        func text(_ k: String) -> String? { (info[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let happened = text("h").flatMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
        return CameraReplay(camera: camera, key: key, event: text("event"), clip: text("clip"), title: content.title,
                            at: happened ?? delivered, media: replayMedia(key: key, content: content), thumb: text("thumb"))
    }

    @MainActor private func handle(_ response: UNNotificationResponse) {
        let tvID = response.notification.request.content.userInfo["tv"] as? String
        let cameraID = response.notification.request.content.userInfo["camera"] as? String
        let action = response.actionIdentifier
        do {
            let fleet = Fleet.shared
            // A camera or doorbell alert: straight to that camera's live view. (Its Live button too: until it was
            // heard here, an action on a camera's alert did nothing.)
            if let cameraID, action == UNNotificationDefaultActionIdentifier || action == "live" {
                UserDefaults.standard.set("home", forKey: "section")
                // What it saw, replayed above the live view: the clip or picture already on this device for this event
                // (`replayMedia`), shown the moment the camera opens, never fetched again.
                let content = response.notification.request.content
                let key = (content.userInfo["key"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? response.notification.request.identifier
                var replay = Self.replay(content, camera: cameraID, key: key, delivered: response.notification.date)
                // The Live button: the live picture first, the moment a tap away (Replay).
                replay.live = action == "live"
                CameraStreams.shared.replay = replay
                CameraStreams.shared.requested = cameraID
                // Its live picture starts connecting now, before the camera's view is up and ahead of anything else
                // the app is starting.
                CameraStreams.shared.openFromAlert(cameraID)
                #if os(iOS)
                // After the camera's asked for: a sheet it opens over closes once the camera has (`PageAsked`).
                PageAsked.shared.ask()
                #endif
                #if os(macOS)
                // The camera opens in Woodruff's window: bring it forward if it's tucked away in the Dock or hidden
                // with the app. (Closed, the menu bar's icon opens a new one for it: `MenuBarIcon`.)
                MainWindowOpener.front()
                #endif
                return
            }
            switch action {
            case "hide":
                if let tvID, let tv = fleet.tv(tvID) { fleet.hideAlerts(tv) }
            case "remote":
                // Only a TV that's still here (the alert may be old, or pushed from another Mac).
                if let tvID, fleet.tv(tvID) != nil { fleet.remoteAll = false; fleet.selectedID = tvID }
                #if os(macOS)
                // The Mac has no Remote page: its remote slides out beside the window (opened again if it was
                // closed, or brought out of the Dock: the remote showed nowhere otherwise).
                fleet.remotePanel = true
                MainWindowOpener.show()
                #else
                PageAsked.shared.ask()
                UserDefaults.standard.set("remote", forKey: "section")
                #endif
            default:
                if tvID != nil {
                    #if os(iOS)
                    PageAsked.shared.ask()
                    #endif
                    // iPhone and iPad: Settings opens that TV's page (`SettingsView`). The Mac: Settings shows TVs,
                    // whichever of its pages was picked last (`MacSettingsView`).
                    UserDefaults.standard.set(tvID, forKey: "settingsTV")
                    UserDefaults.standard.set("settings", forKey: "section")
                }
                #if os(macOS)
                // View TV, Open, or a click on the alert itself: Woodruff's window shows it, opened again if it was
                // closed (nothing showed otherwise).
                MainWindowOpener.show()
                #endif
            }
        }
    }
}
