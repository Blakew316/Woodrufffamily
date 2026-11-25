import Foundation

/// Tells a film that has frozen from one that is only waiting for more of itself, and says what to do about it.
///
/// Apple's player can stay stopped for good while it shows a film as playing: when a request for the next part of
/// the film failed or was never answered and it doesn't ask again, when it stopped by itself, or when it has the
/// next part in hand and still waits. Nothing is said on screen and nothing moves again until someone closes the
/// film. A film waiting on a slow connection looks the same for a while, but more of it keeps arriving.
///
/// So a film that should be playing is looked at every second or so (`look`):
///
/// 1. Still for `nudgeAfter` seconds with the next part already in hand: the player is told to play (`nudge`).
/// 2. Still for `reopenAfter` seconds, with nothing more of it arriving in all that time: the film is opened again
///    at the same place (`reopen`), `reopensAtMost` times. The same after `stuckAfter` seconds in which the player
///    took in nothing more of the film, whatever arrived meanwhile (a player that has stopped can go on asking), and
///    after `nudgeAfter` seconds for a film the player has said it can't go on with (`Look.failed`).
/// 3. Still frozen after those: it's said why (`giveUp`), once.
///
/// A film someone paused is never touched, and `calmAfter` seconds after a film was opened again and plays, the
/// count of reopens starts again. How long it has stood still is `still`, for whoever has another answer to a film
/// that stands still.
public struct FilmFreeze: Equatable, Sendable {
    /// What to do about the film, after a look at it.
    public enum Step: Equatable, Sendable {
        /// Nothing: it's playing, paused by someone, or more of it is arriving.
        case none
        /// It has the next part and isn't playing: told to play.
        case nudge
        /// Nothing has moved or arrived: opened again where it is.
        case reopen
        /// Opened again as often as it may be, and frozen still: said why.
        case giveUp
    }

    /// The film as it is at one moment.
    public struct Look: Equatable, Sendable {
        /// When this look was taken (seconds, on any clock that only goes forward).
        public var at: Double
        /// Where the film is (seconds).
        public var position: Double
        /// How far the player holds the film from where it is (the second it's loaded up to; `position` when nothing).
        public var loaded: Double
        /// How much of the film has newly arrived so far (bytes; only ever more): what the connection has brought, not
        /// what the player was handed again from parts already held. 0 when that can't be told.
        public var bytes: Int64
        /// It should be moving: not paused by someone, not at its end, on screen.
        public var wantsToPlay: Bool
        /// The player has said it can't go on with what it holds (its item failed): nothing more will come of waiting.
        public var failed: Bool

        public init(at: Double, position: Double, loaded: Double, bytes: Int64, wantsToPlay: Bool, failed: Bool = false) {
            self.at = at
            self.position = position
            self.loaded = loaded
            self.bytes = bytes
            self.wantsToPlay = wantsToPlay
            self.failed = failed
        }
    }

    public let nudgeAfter: Double
    public let reopenAfter: Double
    public let stuckAfter: Double
    public let reopensAtMost: Int
    public let calmAfter: Double

    /// Times the film has been opened again since it last played calmly.
    public private(set) var reopens = 0
    /// How long the film has stood still while it should be playing, as of the last look (seconds; 0 while it moves,
    /// and while it's paused by someone).
    public private(set) var still = 0.0

    private var last: Look?
    /// Counting how long the film has stood still (not while it's paused by someone).
    private var counting = false
    /// When the film last moved, when something of it last moved or arrived, and when the player last took in more
    /// of it.
    private var movedAt = 0.0
    private var progressAt = 0.0
    private var loadedAt = 0.0
    /// The furthest the player has held the film since it last moved (the second it was loaded up to). What it takes
    /// in is judged against this, not against the look before: a player that has stopped can drop a part and take
    /// the same part again, over and over, and that isn't more of the film.
    private var loadedMost = 0.0
    private var reopenedAt = 0.0
    private var nudged = false
    private var gaveUp = false

    public init(nudgeAfter: Double = 8, reopenAfter: Double = 20, stuckAfter: Double = 120, reopensAtMost: Int = 3,
                calmAfter: Double = 60) {
        self.nudgeAfter = nudgeAfter
        self.reopenAfter = reopenAfter
        self.stuckAfter = stuckAfter
        self.reopensAtMost = reopensAtMost
        self.calmAfter = calmAfter
    }

    /// How far the film must move between two looks to count as playing (seconds).
    private static let moved = 0.25
    /// How much of the film must be in hand ahead of where it is for a nudge to be worth it (seconds).
    private static let inHand = 2.0

    /// Looks at the film and says what to do. Called every second or so while a film that has started is open.
    public mutating func look(_ now: Look) -> Step {
        let before = last
        last = now
        guard now.wantsToPlay else {
            // Paused by someone, put away, or over: the next look that wants to play starts counting afresh.
            counting = false
            still = 0
            return .none
        }
        guard counting, let before else {
            counting = true
            movedAt = now.at
            progressAt = now.at
            loadedAt = now.at
            loadedMost = now.loaded
            nudged = false
            still = 0
            return .none
        }
        // (A film that can't go on isn't moving, wherever its player says it is.)
        if !now.failed, abs(now.position - before.position) >= Self.moved {
            movedAt = now.at
            progressAt = now.at
            loadedAt = now.at
            loadedMost = now.loaded
            nudged = false
            still = 0
            // Playing on a while after it was last opened again: that worked, and a later freeze gets its full
            // number of tries.
            if reopens > 0, now.at - reopenedAt >= calmAfter {
                reopens = 0
                gaveUp = false
            }
            return .none
        }
        // More of it has come: waiting, not frozen. Further than it has held since it last moved, so that a slow
        // connection's small gains add up, and a part dropped and taken again doesn't count.
        if now.loaded > loadedMost + Self.moved {
            loadedMost = now.loaded
            progressAt = now.at
            loadedAt = now.at
        } else if now.bytes > before.bytes {
            progressAt = now.at
        }
        still = now.at - movedAt
        let quiet = now.at - progressAt
        // Nothing arriving, or the player taking in none of what arrives, or nothing to wait for.
        let frozen = now.failed
            ? still >= nudgeAfter
            : still >= reopenAfter && (quiet >= reopenAfter || (still >= stuckAfter && now.at - loadedAt >= stuckAfter))
        if frozen {
            guard reopens < reopensAtMost else {
                guard !gaveUp else { return .none }
                gaveUp = true
                return .giveUp
            }
            reopens += 1
            reopenedAt = now.at
            movedAt = now.at
            progressAt = now.at
            loadedAt = now.at
            // The item it's opened in again holds nothing yet: its first part counts.
            loadedMost = now.position
            nudged = false
            return .reopen
        }
        if !now.failed, still >= nudgeAfter, !nudged, now.loaded - now.position >= Self.inHand {
            nudged = true
            return .nudge
        }
        return .none
    }
}
