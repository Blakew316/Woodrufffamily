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
    /// The ones ended at once for a newer ring's (they're not ended again at their minute).
    private var replaced: Set<String> = []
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
        // A newer ring's activity: the older ones go at once (each was seen out to its own minute, one over the other).
        var showing = Activity<DoorbellAttributes>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        if !showing.contains(where: { $0.id == id }) { showing.append(a) }
        let older = Self.older(showing.map { (id: $0.id, at: $0.content.state.at) })
        for o in showing where older.contains(o.id) && !replaced.contains(o.id) {
            replaced.insert(o.id)
            release(o.id)
            Task { await o.end(nil, dismissalPolicy: .immediate) }
        }
        guard !older.contains(id) else { return }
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
        // The doorbell's kept picture as it is now (the push's small one, which the alert's step saves at once).
        let camera = a.attributes.camera, rang = a.content.state.at
        let first = PhoneWidgetShare.loadCameras().first { $0.id == camera }?.at
        Task { @MainActor in
            let me = DoorbellActivitySync.shared
            var seen = first, redrawn = 0
            // A second at a time: while the app is in front there's time enough; in the background, iOS gives about
            // half a minute.
            while Date() < until, me.holds[id] != nil, UIApplication.shared.backgroundTimeRemaining > 10 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                // A better picture of the ring has been kept since (the alert's full one about two seconds in, the
                // Mac Studio's better one after it): the activity is drawn again with it, up to three times, with no
                // sound and its end as the push set it. It kept the push's small picture for its whole minute.
                if redrawn < 3, !me.replaced.contains(id),
                   let at = PhoneWidgetShare.loadCameras().first(where: { $0.id == camera })?.at, at != seen,
                   at >= rang.addingTimeInterval(-5) {
                    seen = at
                    redrawn += 1
                    await a.update(ActivityContent(state: DoorbellAttributes.ContentState(at: rang, thumb: nil, rev: redrawn),
                                                   staleDate: a.content.staleDate))
                }
            }
            if !me.replaced.contains(id) { await a.end(nil, dismissalPolicy: until > Date() ? .after(until) : .immediate) }
            me.finishing.remove(id)
            me.replaced.remove(id)
            me.release(id)
        }
    }

    /// Of the activities showing ([all], each with when it rang), the ones a newer ring's replaces: all but the newest
    /// (of two for the same moment, one stays).
    static func older(_ all: [(id: String, at: Date)]) -> Set<String> {
        guard let newest = all.max(by: { $0.at < $1.at || ($0.at == $1.at && $0.id < $1.id) }) else { return [] }
        return Set(all.map(\.id).filter { $0 != newest.id })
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
