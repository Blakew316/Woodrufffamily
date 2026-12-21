import Foundation
import ActivityKit
import Observation
import WoodruffKit

/// Keeps the Lock Screen / Dynamic Island in step with what the remote's TV is playing now (`FleetTV.nowPlaying`):
/// starts the Live Activity when something plays, updates it when the title or play state changes (the progress bar
/// runs by itself in between), and ends it when the TV stops, goes off, or is left paused. Settings → Notifications →
/// Now Playing on Lock Screen turns it off.
@MainActor
final class LiveActivitySync {
    static let shared = LiveActivitySync()
    private var last: NowPlayingAttributes.ContentState?
    /// Following the fleet by itself (see `watch`).
    private var watching = false
    /// The last update (or ending) sent to the Live Activity, for `syncAndWait`.
    private var pending: Task<Void, Never>?
    /// Nothing to show for the activity's TV just now: it ends in a moment unless something plays again by then.
    private var ending: Task<Void, Never>?
    /// The title whose picture was last asked for, and when (asked again after a while: the library may only then
    /// have found it).
    private var askedPicture: (title: String, at: Date)?
    /// A paused title, on its TV, whose card had a button pressed once the pause had gone on too long to count as
    /// playing: the card is kept for it while it's still live (see `sync`).
    private var held: (tvID: String, title: String)?

    /// The Live Activity this app started and hasn't ended itself, with its TV and title. One that's gone though it
    /// wasn't ended here was swiped off the Lock Screen (or ended by the system). Both kept on this device (they don't
    /// travel with the family's settings): iOS often closes the app in the background.
    private struct Shown: Codable, Equatable {
        var id: String
        var tvID: String
        var title: String
    }
    /// A title swiped off the Lock Screen, on its TV, and when.
    private struct Swiped: Codable, Equatable {
        var tvID: String
        var title: String
        var at: Date
    }
    private var shown: Shown? = LiveActivitySync.load("liveActivity.shown") {
        didSet { if shown != oldValue { LiveActivitySync.keep(shown, "liveActivity.shown") } }
    }
    /// Not put back for that title: only once something else plays on that TV, or a film's length on.
    private var swiped: Swiped? = LiveActivitySync.load("liveActivity.swiped") {
        didSet { if swiped != oldValue { LiveActivitySync.keep(swiped, "liveActivity.swiped") } }
    }
    private static let swipeLasts: TimeInterval = 3 * 3600

    nonisolated private static func load<T: Decodable>(_ key: String) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    nonisolated private static func keep<T: Encodable>(_ value: T?, _ key: String) {
        if let value, let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Made as the app starts (`WoodruffApp.init`), also when a button starts it in the background with no window.
    private init() {
        // Lock Screen buttons (shared with the widgets extension) bring the Live Activity up to date through this.
        TVIntentActions.updateActivity = { fleet in await LiveActivitySync.shared.syncAndWait(fleet) }
    }

    var enabled: Bool { UserDefaults.standard.object(forKey: "liveActivity") as? Bool ?? true }

    /// `sync`, then waits until the Live Activity has the update (a Lock Screen button runs while the app is in the
    /// background, and the app may sleep again as soon as it returns). The TVs have just been asked, so nothing to show
    /// ends it at once. (A title left paused whose card is still up with its buttons isn't nothing to show: `sync`.)
    func syncAndWait(_ fleet: Fleet) async {
        sync(fleet, endAtOnce: true, pressed: true)
        await pending?.value
        // A button the family pressed: the widgets show what it changed at once, even with Woodruff in the background.
        await PhoneWidgetSync.write(fleet, now: true)
    }

    /// [endAtOnce]: when the remote's TV has nothing to show, end now instead of in a moment. Otherwise a TV that only
    /// seems to have stopped (the app just woke, and drops what its old answers said until the TVs answer again a
    /// moment later) never ends the Live Activity only to start a new one.
    /// [pressed]: one of the card's buttons was just pressed (`syncAndWait`).
    func sync(_ fleet: Fleet, endAtOnce: Bool = false, pressed: Bool = false) {
        watch(fleet)
        guard enabled, ActivityAuthorizationInfo().areActivitiesEnabled, !fleet.remoteAll, let tv = fleet.selected else {
            end()
            return
        }
        // One the system ended or the family swiped away can't be updated: a new one is started instead (not for the
        // title that was swiped away, below).
        let current = Activity<NowPlayingAttributes>.activities.first { $0.activityState == .active || $0.activityState == .stale }
        // A title left paused stops counting as playing after a minute, but its card keeps its buttons until it goes
        // stale, minutes later. A button pressed in between (Back 10 Seconds) ended the whole card, and Play went with
        // it. From that press the card stays for that title, paused where the TV now is, until it goes stale; another
        // title, a stop or the TV off end it as ever.
        // (A press counts from when it starts, for a quarter of a minute: every TV is asked before anything is sent
        // to one, the first answer comes here as nothing to show, and with one TV slow to answer the card was ended
        // in a moment, before the press's own update got here.)
        let justPressed = pressed || (TVIntentActions.pressedAt.map { Date().timeIntervalSince($0) < 15 } ?? false)
        var playing = tv.nowPlaying
        if playing == nil, tv.online, !tv.isUnpaired, let paused = tv.playing, !paused.isPlaying, !paused.isInput,
           let current, current.attributes.tvID == tv.id, current.activityState == .active,
           let s = shown, s.tvID == tv.id, s.title == paused.title,
           justPressed || (held?.tvID == tv.id && held?.title == paused.title) {
            held = (tv.id, paused.title)
            playing = paused
        } else {
            held = nil
        }
        guard let p = playing else {
            // Nothing to show: it ends in a moment (at once when told to, or when the activity is another TV's).
            if endAtOnce || current?.attributes.tvID != tv.id { end() } else { endSoon(fleet) }
            return
        }
        ending?.cancel()
        ending = nil
        var state = NowPlayingAttributes.ContentState(tv: tv, playing: p)
        // The same title keeps the picture it has.
        if let l = last, l.title == state.title { state.art = l.art }
        if let current, current.attributes.tvID == tv.id {
            if needsUpdate(state) {
                last = state
                pending = Task { await current.update(ActivityContent(state: state, staleDate: state.staleDate)) }
            }
            shown = Shown(id: current.id, tvID: tv.id, title: state.title)
        } else {
            // The one started for this title is gone, though it wasn't ended here: the family swiped it off the Lock
            // Screen. It isn't put back for the same title (it came back the next time Woodruff was opened).
            if let s = shown, s.tvID == tv.id, s.title == state.title,
               !Activity<NowPlayingAttributes>.activities.contains(where: { $0.id == s.id && ($0.activityState == .active || $0.activityState == .stale) }) {
                swiped = Swiped(tvID: tv.id, title: state.title, at: Date())
                shown = nil
            }
            if let w = swiped, w.tvID == tv.id, w.title == state.title, Date().timeIntervalSince(w.at) < Self.swipeLasts { return }
            swiped = nil
            end()
            if let started = try? Activity.request(attributes: NowPlayingAttributes(tvID: tv.id),
                                                   content: ActivityContent(state: state, staleDate: state.staleDate)) {
                last = state
                shown = Shown(id: started.id, tvID: tv.id, title: state.title)
            }
        }
        if state.art == nil { addPicture(fleet, p, tvID: tv.id, title: state.title) }
    }

    /// The picture of what's playing, as the system's own player shows one: saved small in the app group (once per
    /// title, with the widgets' pictures) and named in the Live Activity once it's there.
    private func addPicture(_ fleet: Fleet, _ p: NowPlaying, tvID: String, title: String) {
        if let asked = askedPicture, asked.title == title, Date().timeIntervalSince(asked.at) < 15 { return }
        askedPicture = (title, Date())
        Task { @MainActor in
            guard let name = await PhoneWidgetSync.art(fleet, p) else { return }
            let live = LiveActivitySync.shared
            guard var state = live.last, state.title == title, state.art != name,
                  let current = Activity<NowPlayingAttributes>.activities.first(where: {
                      $0.attributes.tvID == tvID && ($0.activityState == .active || $0.activityState == .stale)
                  }) else { return }
            state.art = name
            live.last = state
            live.pending = Task { await current.update(ActivityContent(state: state, staleDate: state.staleDate)) }
        }
    }

    func end() {
        ending?.cancel()
        ending = nil
        last = nil
        askedPicture = nil
        held = nil
        // Ended here: its going isn't a swipe.
        shown = nil
        let all = Activity<NowPlayingAttributes>.activities
        guard !all.isEmpty else { return }
        // Kept as the last change, so a Lock Screen button's `syncAndWait` waits for it before the app sleeps again.
        pending = Task {
            for a in all { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Ends the Live Activity in 4 seconds, unless the remote's TV plays something again by then (see `sync`).
    private func endSoon(_ fleet: Fleet) {
        guard ending == nil else { return }
        ending = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            let live = LiveActivitySync.shared
            live.ending = nil
            live.sync(fleet, endAtOnce: true)
        }
    }

    /// Follows what the remote's TV is doing by itself, not only through the app's views: those don't update
    /// while the app is in the background, yet a TV that pauses or starts something new then still has to
    /// reach the Lock Screen.
    private func watch(_ fleet: Fleet) {
        guard !watching else { return }
        watching = true
        withObservationTracking {
            _ = fleet.selected?.nowPlaying
            _ = fleet.selected?.name
            _ = fleet.remoteAll
        } onChange: {
            Task { @MainActor in
                LiveActivitySync.shared.watching = false
                LiveActivitySync.shared.sync(fleet)
            }
        }
    }

    /// Only real changes: a new title, play/pause, or a jump of more than a few seconds (a seek).
    private func needsUpdate(_ s: NowPlayingAttributes.ContentState) -> Bool {
        guard let l = last else { return true }
        if l.title != s.title || l.isPlaying != s.isPlaying || l.tvName != s.tvName || l.detail != s.detail || l.canSkip != s.canSkip { return true }
        // When it started counts only while it plays: paused, it's worked out as now less where it stopped, so it
        // moves on with the clock, and a paused title was sent again every five seconds for nothing (a seek while
        // paused shows in how far through it is, below).
        if s.isPlaying, let a = l.startedAt, let b = s.startedAt, abs(a.timeIntervalSince(b)) > 5 { return true }
        if (l.startedAt == nil) != (s.startedAt == nil) { return true }
        if !s.isPlaying && abs(l.fraction - s.fraction) > 0.01 { return true }
        return false
    }
}
