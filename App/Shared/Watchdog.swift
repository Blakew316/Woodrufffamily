import SwiftUI
import UserNotifications
import WoodruffKit

#if os(macOS)
/// The Mac keeps listening for camera alerts: every 15 minutes it checks that a listen has worked, and Google has
/// answered, lately, and when not for ten minutes it starts listening again from scratch. If that doesn't bring it back
/// within a quarter of an hour, Settings’ Needs Attention says so, and the sending Mac tells the family. It also sends the weekly health note.
@Observable @MainActor
final class AlertWatchdog {
    static let shared = AlertWatchdog()
    /// Said in Needs Attention while listening hasn't come back.
    private(set) var problem: String?
    private var loop: Task<Void, Never>?
    private var warm: Task<Void, Never>?
    private var firstMiss: Date?

    func start() {
        guard loop == nil, !Demo.isOn else { return }
        // The sending Mac's cameras looked at every minute (not every 15): one that dropped is live again before the
        // next alert needs its picture.
        warm = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                if PushRelay.shared.isSender { CameraStreams.shared.keepWarm(true) }
            }
        }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                guard let self else { return }
                self.check()
                WeeklyNote.sendIfDue()
                // The sending Mac's cameras all kept live (one that dropped, or this Mac becoming the sender).
                if PushRelay.shared.isSender { CameraStreams.shared.keepWarm(true) }
            }
        }
    }

    private func check() {
        let nest = NestCameras.shared
        guard nest.connected, nest.canAlert else { problem = nil; firstMiss = nil; return }
        let alerts = NestAlerts.shared
        let heard = alerts.lastHeard
        // A listen that timed out counts as heard (a long listen without news ends that way), and so does every listen
        // down a connection that died: listening works only while Google has answered lately too (the listener asks it
        // every few minutes when nothing else does). With the listens alone, a Mac left on a stalled connection after a
        // network change would hear nothing and say "On", and this wouldn't notice.
        let answered = alerts.answered(within: 600)
        if let heard, Date().timeIntervalSince(heard) < 600, answered {
            if firstMiss != nil { PushRelay.log.notice("camera listener: watchdog: listening again") }
            if problem != nil { tellFamily(stopped: false) }
            problem = nil
            firstMiss = nil
            return
        }
        let since = firstMiss ?? Date()
        firstMiss = since
        PushRelay.log.notice("camera listener: watchdog: \(answered ? "no listen" : "no answer from Google", privacy: .public) for 10 minutes or more, starting again")
        alerts.restartListening()
        // (Said after a quarter of an hour, not half an hour; and to the family, once: only this Mac's own Settings
        // said so, and nobody looks there while alerts simply don't come.)
        if Date().timeIntervalSince(since) >= 14 * 60 {
            if problem == nil { tellFamily(stopped: true) }
            let last = min(heard ?? since, alerts.lastAnswer ?? since)
            let when = last.formatted(date: .omitted, time: .shortened)
            problem = "This Mac hasn’t been able to listen for camera alerts since \(when). It keeps trying by itself. "
                + "Status: \(alerts.status)"
        }
    }
}

extension AlertWatchdog {
    /// The Mac that sends the family's alerts tells every iPhone (and says here) that it can't hear the cameras, once
    /// for each time it stops; and, in that alert's place and without a sound, that it hears them again. (Apple's
    /// push host isn't Google's: the one usually still answers when the other doesn't.)
    fileprivate func tellFamily(stopped: Bool) {
        guard PushRelay.shared.isSender else { return }
        let name = Host.current().localizedName ?? "The Mac"
        let c = UNMutableNotificationContent()
        c.title = stopped ? "Camera alerts stopped" : "Camera alerts are back"
        c.body = stopped ? "\(name) can’t hear the cameras. It keeps trying by itself." : "\(name) hears the cameras again."
        if stopped { c.sound = .default }
        Notifier.deliver(c, id: "camera-listening")
    }
}

/// Once a week (Sunday from 10 in the morning), the Mac that sends the family's alerts sends a short note to the
/// iPhones and itself: how many camera alerts came in, anything that's dropped off, and anything to fix.
enum WeeklyNote {
    private static let countsKey = "weekly.alertCounts"
    private static let sentKey = "weekly.lastNote"

    @MainActor static func countAlert(camera: String) {
        var c = UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
        let name = camera.replacingOccurrences(of: " camera", with: "", options: .caseInsensitive)
        c[name, default: 0] += 1
        UserDefaults.standard.set(c, forKey: countsKey)
    }

    @MainActor static func sendIfDue(now: Date = Date()) {
        // Only the Mac that normally sends writes it: one sending in the Mac Studio's place has counted every alert
        // since it was set up, and the Mac Studio sends its own for the week.
        guard PushRelay.shared.isSender, !PushRelay.shared.standingIn else { return }
        let fleet = Fleet.shared
        let cal = Calendar.current
        guard cal.component(.weekday, from: now) == 1, cal.component(.hour, from: now) >= 10 else { return }
        let last = UserDefaults.standard.double(forKey: sentKey)
        guard now.timeIntervalSince1970 - last > 6 * 86_400 else { return }
        UserDefaults.standard.set(now.timeIntervalSince1970, forKey: sentKey)

        let counts = UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]
        UserDefaults.standard.set([String: Int](), forKey: countsKey)
        var lines: [String] = []
        let total = counts.values.reduce(0, +)
        if total == 0 {
            lines.append("No camera alerts this week.")
        } else {
            let top = counts.sorted { $0.value > $1.value }.prefix(3).map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            lines.append("\(total) camera alert\(total == 1 ? "" : "s") (\(top)).")
        }
        let store = AccessoryStore.shared
        let gone = store.all.filter { store.longGone($0) }.map(\.name)
        if !gone.isEmpty { lines.append("Not responding: " + gone.prefix(4).joined(separator: ", ") + (gone.count > 4 ? " and more." : ".")) }
        let offTVs = fleet.tvs.filter { !$0.isUnpaired && !$0.online }.map(\.name)
        if !offTVs.isEmpty && offTVs.count < fleet.tvs.count { lines.append("Off now: " + offTVs.joined(separator: ", ") + ".") }
        // (Not this Mac's own notification switches: they're its own business, said on it.)
        let issues = NeedsAttentionSection.issues(fleet).filter { $0.id != "notify" }.map(\.title)
        lines.append(issues.isEmpty ? "Nothing needs fixing." : "Needs attention: " + issues.joined(separator: ", ") + ".")

        let c = UNMutableNotificationContent()
        c.title = "Woodruff This Week"
        c.body = lines.joined(separator: " ")
        Notifier.deliver(c, id: "weekly-\(Int(now.timeIntervalSince1970))")
    }
}
#endif
