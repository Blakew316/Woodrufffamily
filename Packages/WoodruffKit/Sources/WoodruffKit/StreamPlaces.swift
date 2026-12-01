import Foundation

/// Where a player's stream is read from besides its requests open now: where the requests it let go of lately had got
/// to. The player asks again from nearly the same place a moment later, so for a while such a place still counts as
/// one the film is read from (`StreamKeep.letGo` keeps what's around it).
///
/// Only until the player has asked from there again, or a request has read on past it: kept for their half minute
/// whatever came after, a film read straight on left a trail of them behind it, each keeping the piece it was in, and
/// the piece fetched ahead of where the film was went to make room instead, over and over (on an iPhone, 7% of a
/// 50-megabit film asked of Google twice).
public struct StreamPlaces: Sendable {
    /// One place: where a request had got to when it was let go of, and when (seconds, any clock).
    public struct Place: Equatable, Sendable {
        public var at: Int64
        public var seen: Double
    }

    public private(set) var places: [Place] = []
    /// How long a place counts, how close to it is the same place, and how many are kept at most.
    public let life: Double
    public let near: Int64
    public let most: Int

    public init(life: Double = 30, near: Int64 = 16 << 20, most: Int = 8) {
        self.life = life
        self.near = near
        self.most = most
    }

    /// A request that asked from [from] was let go of (dropped, answered in full or failed) having got to [at], at
    /// [now]: [at] is a place from now on. Not the places it read on past, nor one close to [at].
    public mutating func letGo(from: Int64, at: Int64, now: Double) {
        places.removeAll { now - $0.seen > life || abs($0.at - at) <= near || (from <= $0.at && $0.at < at) }
        places.append(Place(at: at, seen: now))
        if places.count > most { places.removeFirst(places.count - most) }
    }

    /// The player asks from [at] again: a place close to it is the new request's now.
    public mutating func asked(at: Int64) {
        places.removeAll { abs($0.at - at) <= near }
    }

    /// The places, as of [now] (those older than `life` are gone).
    public mutating func now(_ now: Double) -> [Int64] {
        places.removeAll { now - $0.seen > life }
        return places.map(\.at)
    }

    /// None any more (the player that let go of them reads no more).
    public mutating func clear() {
        places = []
    }
}
