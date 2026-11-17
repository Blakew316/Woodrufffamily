import Foundation
import ActivityKit
import UIKit

/// The doorbell's Live Activity on this iPhone: its push-to-start address handed to the Macs (with the alerts'
/// address, through the synced settings), and each one the Mac's push starts seen out to a minute after the ring, then
/// ended, so it leaves by itself.
@MainActor
final class DoorbellActivitySync {
    static let shared = DoorbellActivitySync()
    private var started = false
    private var watching = false
    /// The ones being seen out to their minute, by id.
    private var finishing: Set<String> = []
    /// The time asked of iOS to keep running in the background meanwhile, by activity.
    private var holds: [String: UIBackgroundTaskIdentifier] = [:]
    /// How long it stays after the ring.
    static let shows: TimeInterval = 60

    /// Hears each one the Mac's push starts, and sees out any already showing. Called as the app starts
    /// (`WoodruffApp.init`): iOS starts Woodruff in the background with no window (the ring's own alert wakes it, so
    /// do the widgets and the Lock Screen's buttons), where the window's start never runs, and the activity then
    /// stayed on the Lock Screen, greyed, for hours.
    func watch() {
        guard !watching else { return }
        watching = true
        // After the app's start (UIKit is up by then).
        Task {
            tidy()
            for await activity in Activity<DoorbellAttributes>.activityUpdates { finish(activity) }
        }
    }

    /// The above, and the push-to-start address for the Macs (from the window's start: it's a setting that travels,
    /// written only once the settings sync has taken its starting point).
    func start() {
        watch()
        guard !started else { return }
        started = true
        Task {
            for await data in Activity<DoorbellAttributes>.pushToStartTokenUpdates {
                PushRelay.shared.setStartToken(data.map { String(format: "%02x", $0) }.joined())
            }
        }
    }

    /// Kept on the Lock Screen and in the Dynamic Island until a minute after the ring, then ended. (It was ended at
    /// once, to leave the Lock Screen at that minute, and an ended Live Activity leaves the Dynamic Island at once.)
    /// Time is asked of iOS to keep running that long in the background; when it's about to run out first, it's ended
    /// there and then, still leaving the Lock Screen at that minute.
    private func finish(_ a: Activity<DoorbellAttributes>) {
        let id = a.id
        guard !finishing.contains(id) else { return }
        let until = a.content.state.at.addingTimeInterval(Self.shows)
        guard until > Date() else {
            Task { await a.end(nil, dismissalPolicy: .immediate) }
            return
        }
        finishing.insert(id)
        let hold = UIApplication.shared.beginBackgroundTask(withName: "Woodruff doorbell") {
            MainActor.assumeIsolated { DoorbellActivitySync.shared.release(id) }
        }
        if hold != .invalid { holds[id] = hold }
        Task { @MainActor in
            let me = DoorbellActivitySync.shared
            // A second at a time: while the app is in front there's time enough; in the background, iOS gives about
            // half a minute.
            while Date() < until, me.holds[id] != nil, UIApplication.shared.backgroundTimeRemaining > 10 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            await a.end(nil, dismissalPolicy: until > Date() ? .after(until) : .immediate)
            me.finishing.remove(id)
            me.release(id)
        }
    }

    /// The background time asked for [id] is given back.
    private func release(_ id: String) {
        guard let hold = holds.removeValue(forKey: id) else { return }
        UIApplication.shared.endBackgroundTask(hold)
    }

    /// Any left from before (the app wasn't woken in time): seen out, or gone now when its minute is over.
    func tidy() {
        for a in Activity<DoorbellAttributes>.activities where a.activityState == .active || a.activityState == .stale { finish(a) }
    }
}
