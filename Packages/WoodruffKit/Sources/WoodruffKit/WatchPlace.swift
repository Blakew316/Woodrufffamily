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
