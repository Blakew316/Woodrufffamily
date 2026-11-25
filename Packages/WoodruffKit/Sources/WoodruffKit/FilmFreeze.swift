import Foundation

/// Tells a film that has frozen from one that is only waiting for more of itself, and says what to do about it.
///
/// Apple's player can stay stopped for good while it shows a film as playing: when a request for the next part of
/// the film failed or was never answered and it doesn't ask again, when it stopped by itself, or when it has the
/// next part in hand and still waits. Nothing is said on screen and nothing moves again until someone closes the film. A film waiting on a slow connection looks the same for a while, but more of
/// it keeps arriving.
///
/// So a film that should be playing is looked at every second or so (`look`):
///
/// 1. Still for `nudgeAfter` seconds with the next part already in hand: the player is told to play (`nudge`).
/// 2. Still for `reopenAfter` seconds, with nothing more of it arriving in all that time: the film is opened again
///    at the same place (`reopen`), `reopensAtMost` times.
/// 3. Still frozen after those: it's said why (`giveUp`), once.
///
/// A film someone paused is never touched, and after `calmAfter` seconds of playing the count of reopens starts again.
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
        /// How much of the film has been brought so far (bytes; only ever more). 0 when that can't be told.
        public var bytes: Int64
        /// It should be moving: not paused by someone, not at its end, on screen.
        public var wantsToPlay: Bool

        public init(at: Double, position: Double, loaded: Double, bytes: Int64, wantsToPlay: Bool) {
            self.at = at
            self.position = position
            self.loaded = loaded
            self.bytes = bytes
            self.wantsToPlay = wantsToPlay
        }
    }

    public let nudgeAfter: Double
    public let reopenAfter: Double
    public let reopensAtMost: Int
    public let calmAfter: Double

    /// Times the film has been opened again since it last played calmly.
    public private(set) var reopens = 0

    private var last: Look?
    /// Counting how long the film has stood still (not while it's paused by someone).
    private var counting = false
    /// When the film last moved, and when something of it last moved or arrived.
    private var movedAt = 0.0
    private var progressAt = 0.0
    private var reopenedAt = 0.0
    private var nudged = false
    private var gaveUp = false

    public init(nudgeAfter: Double = 8, reopenAfter: Double = 20, reopensAtMost: Int = 3, calmAfter: Double = 300) {
        self.nudgeAfter = nudgeAfter
        self.reopenAfter = reopenAfter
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
            return .none
        }
        guard counting, let before else {
            counting = true
            movedAt = now.at
            progressAt = now.at
            nudged = false
            return .none
        }
        if abs(now.position - before.position) >= Self.moved {
            movedAt = now.at
            progressAt = now.at
            nudged = false
            // Playing calmly for a while since it was last opened again: a later freeze gets its full number of tries.
            if reopens > 0, now.at - reopenedAt >= calmAfter {
                reopens = 0
                gaveUp = false
            }
            return .none
        }
        // More of it has come: waiting, not frozen.
        if now.loaded > before.loaded + Self.moved || now.bytes > before.bytes { progressAt = now.at }
        let still = now.at - movedAt
        let quiet = now.at - progressAt
        if still >= reopenAfter, quiet >= reopenAfter {
            guard reopens < reopensAtMost else {
                guard !gaveUp else { return .none }
                gaveUp = true
                return .giveUp
            }
            reopens += 1
            reopenedAt = now.at
            movedAt = now.at
            progressAt = now.at
            nudged = false
            return .reopen
        }
        if still >= nudgeAfter, !nudged, now.loaded - now.position >= Self.inHand {
            nudged = true
            return .nudge
        }
        return .none
    }
}
