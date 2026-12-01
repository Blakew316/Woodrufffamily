import Foundation

/// Where a film or an episode was left off, and what comes after it: the rules the Drive library keeps places by on
/// the iPhone, iPad, Mac and Apple TV (`DriveLibrary`), the same as the Google TVs' app's (`RecentStore`, `UpNext`).
/// Places are in milliseconds. Pure, so they're tested on every build.
public enum WatchPlace {
    /// Part way through: past its first ten seconds and short of its last twentieth (a length not known yet counts).
    /// Continue Watching lists it and its page offers Resume.
    public static func resumable(pos: Double, dur: Double) -> Bool {
        pos > 10_000 && (dur <= 0 || pos / dur < 0.95)
    }

    /// At its end: in its last five seconds, or its last twentieth (the credits). Played there, it counts as watched.
    public static func atEnd(pos: Double, dur: Double) -> Bool {
        dur > 0 && (dur - pos < 5_000 || pos >= 0.95 * dur)
    }

    /// Moved from [before] to [now] by a jump forward (dragged or skipped there), not by playing: further than a
    /// player's reports are apart (every ten seconds, twenty of film at twice the speed). False when where it was
    /// isn't known.
    public static func jumped(from before: Double?, to now: Double) -> Bool {
        guard let before else { return false }
        return now - before > 30_000
    }

    /// What this device's players say of where their film is (`DriveLibrary.played`, `playStopped`), kept from one
    /// report to the next: whether a report at a title's end means it's watched. Played into its end, it is. Dragged
    /// or skipped there (to look at the ending, or a scene after the credits), only once it plays on there or is
    /// closed there: marked watched by the one look, it kept its tick after it went back to where it was.
    public struct Reports: Equatable, Sendable {
        /// The title last reported here, where it was then, and when that was (seconds on a steady clock; nil when
        /// not said).
        public private(set) var lastKey: String?
        public private(set) var lastPos: Double = 0
        public private(set) var lastAt: Double?
        /// The title whose last report jumped into its end.
        public private(set) var jumpedKey: String?

        public init() {}

        /// [key] is at [pos] of [dur], said at [time] (seconds on a steady clock; nil when not known). [kept]: the
        /// place kept for it before this report, if one is (an up-next episode's counts as its start). True when it's
        /// watched now.
        public mutating func report(_ key: String, pos: Double, dur: Double, kept: (next: Bool, pos: Double)?,
                                    at time: Double? = nil) -> Bool {
            // Where it was: its last report here, else the place kept for it, else its start. (A title not started
            // yet, or whose place was cleared, has neither, and its players say nothing until it has moved a few
            // seconds from where it started: a drag into its credits in its first seconds was the first report, and
            // it was marked watched by that.)
            let before: Double
            if lastKey == key {
                before = lastPos
            } else if let kept {
                before = kept.next ? 0 : kept.pos
            } else {
                before = 0
            }
            // Got there by playing, not by a jump. Apple's players say where the film is at every seek as well as
            // every ten seconds, so a drag or a run of skips into the credits was a string of reports a few seconds
            // of film apart, and the last of them was taken as played there. From its last report here, when both
            // times are known: on by two seconds or more, and no further than the film plays in the time between at
            // twice its speed (a second spared), nor than a jump. Otherwise, no further than a jump.
            let played: Bool
            if lastKey == key, let time, let lastAt {
                let moved = pos - before
                played = moved >= 2_000 && moved <= min(30_000, (time - lastAt) * 2_000 + 1_000)
            } else {
                played = !WatchPlace.jumped(from: before, to: pos)
            }
            lastKey = key
            lastPos = pos
            lastAt = time
            let end = WatchPlace.atEnd(pos: pos, dur: dur)
            jumpedKey = end && !played ? key : nil
            return end && played
        }

        /// The film's player here let it go. [handedOn]: the film goes on in another player here (handed over to
        /// it, or opened again), which isn't a stop: that player's reports go on from these. Otherwise all of it is
        /// let go, and the title a jump took into its end is returned with where that left it: closed there, it's
        /// watched (as long as the place kept for it is still that one).
        public mutating func stopped(handedOn: Bool) -> (key: String, pos: Double)? {
            guard !handedOn else { return nil }
            var closedThere: (key: String, pos: Double)?
            if let key = jumpedKey, key == lastKey { closedThere = (key, lastPos) }
            self = Reports()
            return closedThere
        }
    }

    /// Whether an episode that was up next, stopped at [pos], is still up next: within its first ten seconds it is
    /// (opened and closed again, it's still the one to watch next), as on the Google TVs.
    public static func stillNext(wasNext: Bool, pos: Double) -> Bool {
        wasNext && pos <= 10_000
    }

    /// What finishing an episode does with the place kept for the one after it.
    public enum AfterFinish: Equatable, Sendable {
        /// It becomes the episode up next, from its start (any place kept for it was too early to count).
        case upNext
        /// It's part way through: kept as it is, and brought to the front.
        case toFront
    }

    /// [had]: the place kept for the episode after the one finished, if one is.
    public static func afterFinish(had: (next: Bool, pos: Double, dur: Double)?) -> AfterFinish {
        guard let had, !had.next, resumable(pos: had.pos, dur: had.dur) else { return .upNext }
        return .toFront
    }

    /// Which of a show's seasons comes after the one numbered [current]: the lowest numbered above it (the specials,
    /// season 0, never come next), as an index into [numbers] (each season's number as listed, nil for one without).
    /// Nil when none is above it, or [current] isn't known.
    public static func nextSeason(after current: Int?, among numbers: [Int?]) -> Int? {
        guard let current else { return nil }
        var best: (index: Int, number: Int)?
        for (i, n) in numbers.enumerated() {
            guard let n, n > current, n > 0 else { continue }
            if best.map({ n < $0.number }) ?? true { best = (i, n) }
        }
        return best?.index
    }
}
