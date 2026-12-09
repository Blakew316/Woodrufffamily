import Foundation

/// Which Mac sends the family's alerts to the iPhones when the Mac Studio can't.
///
/// The Mac Studio (the updater's hub) sends them, and it alone: two Macs sending doubled the camera commands Google
/// allows the family, and a MacBook on the road that couldn't see the Mac Studio sent every alert a second time. But
/// with the Mac Studio off, asleep or off the network, nothing sent at all: the iPhones heard of the doorbell only
/// while Woodruff was open on them.
///
/// So another of the family's Macs (a follower) sends in its place, only while all of this holds:
/// - it's at home: one of the family's TVs answers it on this network (a Mac away from home can't tell a Mac Studio
///   that's off from one it simply can't see, so it never stands in);
/// - the Mac Studio has been neither heard on the network nor reached at its own address for `after` (a release
///   starts its app again in well under that, and its updater opens a closed app again in a minute or two);
/// - no Mac is heard that might be the Mac Studio (one that doesn't say it's a follower: the Mac Studio, or a Mac on
///   a build from before this);
/// - of the followers heard ready, it has the lowest id (one stands in, not two).
/// It stops the moment any of them stops holding. Every alert has its own id, so one sent by both Macs in the moment
/// they overlap shows once on an iPhone.
public enum PushStandIn {
    /// How long the Mac Studio is missing before another Mac sends for it.
    public static let after: TimeInterval = 180

    public struct Seen: Sendable, Equatable {
        /// This Mac's role in the updater: "hub", "follower", or nil when it has none.
        public var role: String?
        /// It has the push key, and Send from This Mac is on.
        public var ready: Bool
        /// One of the family's TVs answers it on this network.
        public var atHome: Bool
        /// When the Mac Studio was last heard or reached (this app's start, or this Mac's waking, when never since).
        public var hubLast: Date
        /// A Mac is heard on the network that doesn't say it's a follower.
        public var hubHeard: Bool
        /// The other followers heard ready on this network, by id.
        public var followers: [String]
        /// This Mac's id.
        public var id: String

        public init(role: String?, ready: Bool, atHome: Bool, hubLast: Date, hubHeard: Bool, followers: [String], id: String) {
            self.role = role; self.ready = ready; self.atHome = atHome; self.hubLast = hubLast
            self.hubHeard = hubHeard; self.followers = followers; self.id = id
        }
    }

    /// Whether this Mac sends in the Mac Studio's place at [now].
    public static func standsIn(_ s: Seen, now: Date) -> Bool {
        guard s.role == "follower", s.ready, s.atHome, !s.hubHeard else { return false }
        let missing = now.timeIntervalSince(s.hubLast)
        // (A clock set back: not missing.)
        guard missing >= after else { return false }
        return s.followers.allSatisfy { s.id <= $0 }
    }

    /// Whether it's worth finding out if this Mac is at home yet (the TVs are asked only once it matters).
    public static func nearlyDue(_ s: Seen, now: Date) -> Bool {
        s.role == "follower" && s.ready && !s.hubHeard && now.timeIntervalSince(s.hubLast) >= after / 2
    }
}
