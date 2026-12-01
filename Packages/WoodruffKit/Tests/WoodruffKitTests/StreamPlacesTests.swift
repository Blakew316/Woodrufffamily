import XCTest
@testable import WoodruffKit

final class StreamPlacesTests: XCTestCase {
    private let mb: Int64 = 1 << 20

    /// A 64 MB part starting [at] megabytes into the film.
    private func part(_ at: Int64, used: Double) -> StreamKeep.Part {
        StreamKeep.Part(offset: at * mb, length: 64 * mb, used: used)
    }

    /// A film read straight on by Apple's player, as an iPhone reads it: requests of a set length one after another,
    /// some of them long (a request to the end let go of 20 to 40 MB on), each asked from where the last got to. Only
    /// where the last one got to is a place: no trail behind it.
    func testAFilmReadStraightOnLeavesNoTrail() {
        var places = StreamPlaces()
        var at: Int64 = 0
        var t = 0.0
        let lengths: [Int64] = [1, 3, 25, 2, 40, 4, 1, 33, 2, 20, 8, 1, 30, 3, 2, 26]
        for length in lengths + lengths + lengths {
            places.asked(at: at)
            let from = at
            at += length * mb
            t += 0.5
            places.letGo(from: from, at: at, now: t)
            XCTAssertEqual(places.now(t), [at], "after a request from \(from / mb) MB to \(at / mb) MB")
        }
    }

    /// The same film, its requests read further on while the one before was still open (Apple's player asks again
    /// before it lets go): a place a later request has read past isn't one any more.
    func testAPlaceReadPastIsNoPlace() {
        var places = StreamPlaces()
        places.letGo(from: 400 * mb, at: 423 * mb, now: 1)      // a short request ends at 423 MB
        places.letGo(from: 412 * mb, at: 440 * mb, now: 1.1)    // one asked from before it, let go of at 440 MB
        XCTAssertEqual(places.now(2), [440 * mb])
    }

    /// The player's sound and picture read far apart: one's requests reading on leave the other's place alone.
    func testAnotherReaderFarAwayKeepsItsPlace() {
        var places = StreamPlaces()
        places.letGo(from: 9000 * mb, at: 9004 * mb, now: 0)    // the sound, stored far from the picture
        var at: Int64 = 1000 * mb
        for i in 0..<40 {
            places.asked(at: at)
            let from = at
            at += 6 * mb
            places.letGo(from: from, at: at, now: Double(i) * 0.5)
        }
        XCTAssertEqual(places.now(20), [9004 * mb, at])
    }

    /// Asked again from nearly where a request was let go of (a little before it, as the player does): that place is
    /// the new request's, and no longer kept as a place of its own.
    func testAskingAgainNearAPlaceTakesItOver() {
        var places = StreamPlaces()
        places.letGo(from: 90 * mb, at: 100 * mb, now: 0)
        places.letGo(from: 500 * mb, at: 520 * mb, now: 0)
        places.asked(at: 97 * mb)
        XCTAssertEqual(places.now(1), [520 * mb])
    }

    /// A place counts for half a minute, and eight at most are kept (the oldest goes).
    func testPlacesLastHalfAMinuteAndEightAtMost() {
        var places = StreamPlaces()
        places.letGo(from: 0, at: 0, now: 0)
        XCTAssertEqual(places.now(29.9), [0])
        XCTAssertEqual(places.now(30.1), [])
        for i in 0..<10 { places.letGo(from: Int64(i) * 100 * mb, at: Int64(i) * 100 * mb, now: 40) }
        XCTAssertEqual(places.now(41), (2..<10).map { Int64($0) * 100 * mb })
        places.clear()
        XCTAssertEqual(places.now(41), [])
    }

    /// What it's for: an iPhone keeps 256 MB of a film in files, four 64 MB pieces. Read straight on, the piece the
    /// film is in and the one fetched ahead of it stay, and what the film has passed goes. (With a trail of places
    /// behind the film, each kept the piece it was in, and the piece fetched ahead went instead, asked of Google again
    /// a moment later, over and over.)
    func testReadStraightOnThePieceFetchedAheadIsKept() {
        var places = StreamPlaces()
        var at: Int64 = 0
        var t = 0.0
        // Read to 290 MB in requests of 20 to 30 MB, in 18 seconds.
        for length: Int64 in [25, 22, 28, 21, 30, 24, 26, 23, 27, 20, 24, 20] {
            places.asked(at: at)
            let from = at
            at += length * mb
            t += 1.5
            places.letGo(from: from, at: at, now: t)
        }
        // The pieces held: 0, 64, 128, 192 MB read; 256 MB being read; 320 MB fetched ahead.
        let parts = (0..<6).map { part(Int64($0) * 64, used: Double($0)) }
        let going = StreamKeep.letGo(parts, places: places.now(t) + [at], budget: 256 * mb)
        XCTAssertFalse(going.contains(5), "the piece fetched ahead was let go: \(going)")
        XCTAssertFalse(going.contains(4), "the piece being read was let go: \(going)")
        XCTAssertEqual(Set(going), [0, 1])
    }
}
