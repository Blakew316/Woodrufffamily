import Foundation

/// Which Mac sends the family's alerts to the iPhones when the Mac Studio can't.
///
/// The Mac Studio (the updater's hub) sends them, and it alone: two Macs sending doubled the camera commands Google
/// allows the family, and a MacBook on the road that couldn't see the Mac Studio sent every alert a second time. But
/// with the Mac Studio off, asleep or off the network, nothing sent at all: the iPhones heard of the doorbell only
/// while Woodruff was open on them.
///
/// So another of the family's Macs (a follower) takes the job, once all of this holds:
/// - it's at home: behind a router it was behind while it heard the Mac Studio, or with one of the family's TVs
///   answering it on this network (a Mac away from home can't tell a Mac Studio that's off from one it simply can't
///   see, so it never stands in);
/// - the Mac Studio has been neither heard on the network nor reached at its own address for `after` (a release
///   starts its app again in well under that, and its updater opens a closed app again in a minute or two);
/// - no Mac is heard that might be the Mac Studio (one that doesn't say it's a follower: the Mac Studio, or a Mac on
///   a build from before this). A Mac counts as heard only while what it says keeps changing (`fresh`): one that
///   dropped off the network without a word stays listed for minutes after;
/// - no other Mac says it has the job.
/// Of the followers heard ready, the one with the lowest id takes it at once. Another takes it when that one hasn't
/// within `grace` (it just woke, or it isn't at home), and a MacBook off its charger only after `batteryGrace`: a
/// desktop goes first. A Mac whose search of the network has just failed can't hear whether another has the job: it
/// doesn't take it until the search shows something again, or `fresh` has passed (`deaf`).
///
/// The Mac that has the job keeps it, at home, until the Mac Studio is heard or reached again. Another follower
/// heard ready doesn't take it away, and nor does this Mac's own sleep. It gives way only to a lower id that has the
/// job too (two that took it in the same moment), and it isn't taken for away on one look at which it can't show
/// it's at home (`patience`). But one plainly on another network (a MacBook opened somewhere else) is away at once,
/// and tells the iPhones nothing: from there it knows nothing of the Mac Studio. Every alert has its own id, so one
/// sent by two Macs in the moment they overlap shows once on an iPhone.
///
/// A follower on a build from before this can't say whether it has the job, and takes it by the old rule (the lowest
/// id sends). So a lower id on such a build is waited for, and given way to, as before: one sends, not two.
public enum PushStandIn {
    /// How long the Mac Studio is missing before another Mac sends for it.
    public static let after: TimeInterval = 180
    /// The lowest id didn't take the job within this: another Mac does.
    public static let grace: TimeInterval = 60
    /// And a MacBook off its charger waits this long (longer than `grace`, so a desktop has it by then).
    public static let batteryGrace: TimeInterval = 120
    /// How many looks running a Mac that has the job may fail to show it's at home before it's taken for away.
    public static let patience = 4
    /// A Mac says something new on the network every two minutes. It counts as heard while that last changed within
    /// this many seconds (two renewals may be missed).
    public static let fresh: TimeInterval = 270

    public struct Seen: Sendable, Equatable {
        /// This Mac's role in the updater: "hub", "follower", or nil when it has none.
        public var role: String?
        /// It has the push key, and Send from This Mac is on.
        public var ready: Bool
        /// It's behind a router it knows from home, or one of the family's TVs answers it on this network.
        public var atHome: Bool
        /// When the Mac Studio was last heard or reached (this app's start, or this Mac's waking, when never since).
        public var hubLast: Date
        /// A Mac is heard on the network that doesn't say it's a follower.
        public var hubHeard: Bool
        /// The other followers heard ready on this network, by id (those in `standers` and `quiet` among them).
        public var followers: [String]
        /// This Mac's id.
        public var id: String
        /// This Mac sends in the Mac Studio's place now.
        public var standing: Bool
        /// The other followers heard saying they send in its place now.
        public var standers: [String]
        /// The other followers heard that can't say whether they do (a build from before this).
        public var quiet: [String]
        /// A MacBook off its charger.
        public var onBattery: Bool
        /// This Mac can't hear the others just now (`deaf(since:now:)`): one of them may have the job.
        public var deaf: Bool

        public init(role: String?, ready: Bool, atHome: Bool, hubLast: Date, hubHeard: Bool, followers: [String], id: String,
                    standing: Bool = false, standers: [String] = [], quiet: [String] = [], onBattery: Bool = false,
                    deaf: Bool = false) {
            self.role = role; self.ready = ready; self.atHome = atHome; self.hubLast = hubLast
            self.hubHeard = hubHeard; self.followers = followers; self.id = id
            self.standing = standing; self.standers = standers; self.quiet = quiet; self.onBattery = onBattery
            self.deaf = deaf
        }
    }

    /// Whether this Mac sends in the Mac Studio's place at [now].
    public static func standsIn(_ s: Seen, now: Date) -> Bool {
        guard s.role == "follower", s.ready, s.atHome, !s.hubHeard else { return false }
        let missing = now.timeIntervalSince(s.hubLast)
        // (A clock set back: not missing.)
        guard missing >= after else { return false }
        // A lower id on a build from before this can't say whether it has the job, and takes it by the old rule: it's
        // waited for, and given way to, as before (never two).
        if s.quiet.contains(where: { $0 < s.id }) { return false }
        // The Mac that has the job keeps it: it gives way only to a lower id that has it too.
        if s.standing { return s.standers.allSatisfy { s.id <= $0 } }
        // It can't hear the others just now: one of them may have it.
        if s.deaf { return false }
        // Somebody has it.
        if !s.standers.isEmpty { return false }
        // A desktop goes first.
        if s.onBattery { return missing >= after + batteryGrace }
        // Nobody has it: the lowest id takes it at once.
        if s.followers.allSatisfy({ s.id <= $0 }) { return true }
        // The lowest id didn't take it.
        return missing >= after + grace
    }

    /// Whether it's worth finding out if this Mac is at home yet (the router and the TVs are asked only once it
    /// matters).
    public static func nearlyDue(_ s: Seen, now: Date) -> Bool {
        s.role == "follower" && s.ready && !s.hubHeard && now.timeIntervalSince(s.hubLast) >= after / 2
    }

    /// Whether this Mac can't hear the others at [now]: its search of the network failed at [since] and has shown
    /// nothing since (nil: it hasn't failed, or it has shown something). For `fresh` at most: what another Mac last
    /// said would count no more by then, and a search that never comes back doesn't keep this Mac from the job for
    /// good.
    public static func deaf(since: Date?, now: Date) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) < fresh
    }

    /// Whether this Mac counts as at home at a look: it showed so ([atHome]), or it has the job and has failed to for
    /// fewer than `patience` looks running ([misses], this look among them). One look says little: a TV slow to
    /// answer, the Wi‑Fi not back after waking. Not when it's plainly on another network ([elsewhere]: it has an
    /// address, and the family's TVs aren't on that network): that Mac is away, and isn't waited for.
    public static func countsAsHome(atHome: Bool, standing: Bool, misses: Int, elsewhere: Bool = false) -> Bool {
        atHome || (standing && !elsewhere && misses < patience)
    }

    /// Why a Mac starts or stops sending in the Mac Studio's place.
    public enum Change: Sendable, Equatable {
        /// It starts. [told]: the iPhones have heard with a sound that the Mac Studio is away, and it hasn't been
        /// heard or reached since.
        case started(told: Bool)
        /// It stops: the Mac Studio was heard on the network, or reached at its address, at this look.
        case hubBack
        /// It stops: another Mac has the job.
        case anotherMac
        /// It stops: it's on another network, away from home.
        case away
        /// It stops for any other reason: it can't show it's at home any more, or it no longer sends.
        case stopped
    }

    /// What the iPhones are told of a change.
    public struct Notice: Sendable, Equatable {
        public var title: String
        public var body: String
        /// It comes with a sound.
        public var sound: Bool
        /// It goes into the list without lighting the screen.
        public var passive: Bool

        public init(title: String, body: String, sound: Bool, passive: Bool) {
            self.title = title; self.body = body; self.sound = sound; self.passive = passive
        }
    }

    /// What the iPhones are told when the Mac called [name] starts or stops sending in the Mac Studio's place; nil
    /// for nothing. The Mac Studio is said to be back only when it is: a Mac that stops for another reason says that
    /// it stopped, and one that leaves the job to another Mac says nothing (the alerts go on). Nor does one that finds
    /// itself away from home: it can't say whether the Mac Studio answers, and at home another Mac may have the job
    /// by now (its words would take the place of that Mac's on the iPhones).
    public static func notice(_ change: Change, name: String) -> Notice? {
        switch change {
        case .started(let told):
            // With a sound once for each time the Mac Studio is away; started again meanwhile, the same words quietly.
            return Notice(title: "The Mac Studio isn’t answering", body: "\(name) sends the alerts until it’s back.",
                          sound: !told, passive: told)
        case .hubBack:
            return Notice(title: "The Mac Studio is back", body: "It sends the alerts again.", sound: false, passive: true)
        case .anotherMac, .away:
            return nil
        case .stopped:
            return Notice(title: "\(name) stopped sending the alerts", body: "The Mac Studio still isn’t answering.",
                          sound: false, passive: false)
        }
    }
}
