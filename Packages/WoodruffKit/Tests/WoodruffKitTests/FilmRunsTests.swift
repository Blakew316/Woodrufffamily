import XCTest
@testable import WoodruffKit

final class FilmRunsTests: XCTestCase {
    private let kb: Int64 = 1 << 10

    func testSamplesThatFollowOneAnotherAreOneRun() {
        // Five frames back to back, 100 KB each.
        let offsets = (0..<5).map { 1000 + Int64($0) * 100 * kb }
        let sizes = Array(repeating: Int(100 * kb), count: 5)
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 0, most: 4 << 20), 5)
    }

    func testARunStopsAtItsMostBytes() {
        let offsets = (0..<5).map { Int64($0) * 100 * kb }
        let sizes = Array(repeating: Int(100 * kb), count: 5)
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 0, most: Int(250 * kb)), 2)
        // One sample bigger than the most is still a run of its own.
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 0, most: 10), 1)
    }

    /// A film stored the usual way: a little sound sits between two stretches of picture, and is read through.
    func testASmallGapIsReadThrough() {
        let offsets: [Int64] = [0, 100 * kb, 230 * kb]      // 30 KB of sound before the third frame
        let sizes = [Int(100 * kb), Int(100 * kb), Int(100 * kb)]
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 64 * kb, most: 4 << 20), 3)
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 16 * kb, most: 4 << 20), 2)
    }

    /// The film this was written for: its sound 35 GB from its picture. Each track is its own run of runs; nothing
    /// ever spans the two.
    func testAFarJumpStartsANewRun() {
        let far: Int64 = 35 << 30
        let offsets: [Int64] = [0, 100 * kb, far, far + 100 * kb]
        let sizes = Array(repeating: Int(100 * kb), count: 4)
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 256 * kb, most: 4 << 20), 2)
    }

    func testASampleBeforeTheRunStartsANewOne() {
        // Decode order going backwards in the file (it can, between chunks).
        let offsets: [Int64] = [500 * kb, 100 * kb]
        let sizes = [Int(100 * kb), Int(100 * kb)]
        XCTAssertEqual(FilmRuns.count(offsets: offsets, sizes: sizes, gap: 256 * kb, most: 4 << 20), 1)
        XCTAssertEqual(FilmRuns.count(offsets: [], sizes: [], gap: 0, most: 1), 0)
    }

    func testAFilmStartsOnceEnoughOfBothIsReady() {
        let enough = 2.0
        func move(_ waiting: Bool, _ p: Double?, _ s: Double?, pDone: Bool = false, sDone: Bool = false) -> FilmBuffering.Move {
            FilmBuffering.move(waiting: waiting, picture: p, sound: s, pictureDone: pDone, soundDone: sDone, enough: enough)
        }
        XCTAssertEqual(move(true, 0.5, 3), .stay)
        XCTAssertEqual(move(true, 3, 0.5), .stay)
        XCTAssertEqual(move(true, 2, 2), .go)
        // The last seconds of a film: all there is has been read.
        XCTAssertEqual(move(true, 0.4, 0.2, pDone: true, sDone: true), .go)
        // A film with no sound, or no picture.
        XCTAssertEqual(move(true, 2.5, nil), .go)
        XCTAssertEqual(move(true, nil, 2.5), .go)
    }

    func testAFilmWaitsOnlyWhenWhatIsReadyHasRunOut() {
        func move(_ p: Double?, _ s: Double?, pDone: Bool = false, sDone: Bool = false) -> FilmBuffering.Move {
            FilmBuffering.move(waiting: false, picture: p, sound: s, pictureDone: pDone, soundDone: sDone, enough: 2)
        }
        XCTAssertEqual(move(0.3, 0.3), .stay)
        XCTAssertEqual(move(0, 4), .wait)
        XCTAssertEqual(move(4, -0.1), .wait)
        // At the very end nothing more is coming: it plays out.
        XCTAssertEqual(move(0, 0, pDone: true, sDone: true), .stay)
        XCTAssertEqual(move(0, nil, pDone: true), .stay)
    }

    func testItWaitsALittleBeforeTheLastOfItHasGone() {
        let move = FilmBuffering.move(waiting: false, picture: 0.2, sound: 3, pictureDone: false, soundDone: false, enough: 2, low: 0.25)
        XCTAssertEqual(move, .wait)
        let fine = FilmBuffering.move(waiting: false, picture: 0.3, sound: 3, pictureDone: false, soundDone: false, enough: 2, low: 0.25)
        XCTAssertEqual(fine, .stay)
    }

    /// The picture waits a moment earlier than the sound: a frame that reaches the decoder only as it's due is shown
    /// late or not at all (a fast stutter), where a short wait isn't.
    func testThePictureWaitsBeforeItsLastSecond() {
        func move(_ p: Double, _ s: Double) -> FilmBuffering.Move {
            FilmBuffering.move(waiting: false, picture: p, sound: s, pictureDone: false, soundDone: false, enough: 2.5, low: 0.25, pictureLow: 1)
        }
        XCTAssertEqual(move(0.8, 5), .wait)
        XCTAssertEqual(move(1.5, 5), .stay)
        // The sound keeps its own: half a second of it is still plenty.
        XCTAssertEqual(move(5, 0.5), .stay)
        XCTAssertEqual(move(5, 0.2), .wait)
        // All of the picture read: nothing to wait for.
        XCTAssertEqual(FilmBuffering.move(waiting: false, picture: 0.1, sound: 5, pictureDone: true, soundDone: false, enough: 2.5, low: 0.25, pictureLow: 1), .stay)
    }

    func testSubtitleWords() {
        // As the test film has them: two bytes of length, then the words.
        XCTAssertEqual(FilmText.subtitle(Data([0x00, 0x0a] + Array("First line".utf8))), "First line")
        // A gap between two lines.
        XCTAssertNil(FilmText.subtitle(Data([0x00, 0x00])))
        XCTAssertNil(FilmText.subtitle(Data()))
        // What follows the words (their styling) is left.
        XCTAssertEqual(FilmText.subtitle(Data([0x00, 0x02] + Array("Hi".utf8) + [0, 0, 0, 12, 0x73, 0x74, 0x79, 0x6c])), "Hi")
        // A length that runs past the sample says nothing.
        XCTAssertNil(FilmText.subtitle(Data([0x00, 0x09] + Array("Hi".utf8))))
        // Two bytes a letter, when it starts with the mark that says so.
        XCTAssertEqual(FilmText.subtitle(Data([0x00, 0x06, 0xFE, 0xFF, 0x00, 0x48, 0x00, 0x69])), "Hi")
        XCTAssertEqual(FilmText.subtitle(Data([0x00, 0x05] + Array("  Hi\n".utf8))), "Hi")
    }

    /// A decoder that let go of what it held at each return from the Home screen, minutes apart: never more than one
    /// in a row, however many times (the sixth stopped the film when they were counted over all of it).
    func testReturnsFromTheHomeScreenNeverAddUp() {
        var mends = FilmMends()
        let start = Date(timeIntervalSince1970: 1_000_000)
        for n in 0..<12 {
            XCTAssertEqual(mends.note(at: start.addingTimeInterval(Double(n) * 300)), 1, "return \(n + 1)")
        }
    }

    /// A decoder that keeps giving up, every few seconds: each one adds to the run, which the player stops at.
    func testADecoderThatKeepsGivingUpAddsUp() {
        var mends = FilmMends()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let counts = (0..<6).map { mends.note(at: start.addingTimeInterval(Double($0) * 3)) }
        XCTAssertEqual(counts, [1, 2, 3, 4, 5, 6])
        // A minute without one, and the count starts again.
        XCTAssertEqual(mends.note(at: start.addingTimeInterval(15 + FilmMends.within + 1)), 1)
        XCTAssertEqual(mends.note(at: start.addingTimeInterval(15 + FilmMends.within + 5)), 2)
        // A minute exactly is still the same run.
        XCTAssertEqual(mends.note(at: start.addingTimeInterval(15 + 2 * FilmMends.within + 5)), 3)
    }

    /// The sound that takes over from one the app's decoder made nothing of: the same language first, then the
    /// others, each in the film's own order.
    func testTheSoundThatTakesOverIsInTheSameLanguageFirst() {
        let languages: [String?] = ["eng", "spa", "eng", nil, "fra"]
        XCTAssertEqual(FilmSounds.order(languages, like: "eng"), [0, 2, 1, 3, 4])
        XCTAssertEqual(FilmSounds.order(languages, like: "spa"), [1, 0, 2, 3, 4])
        XCTAssertEqual(FilmSounds.order(languages, like: "FRA"), [4, 0, 1, 2, 3])
        // None in its language, or it had none: the film's own order, those without a language first for the latter.
        XCTAssertEqual(FilmSounds.order(languages, like: "deu"), [0, 1, 2, 3, 4])
        XCTAssertEqual(FilmSounds.order(languages, like: nil), [3, 0, 1, 2, 4])
        XCTAssertEqual(FilmSounds.order([], like: "eng"), [])
    }

    func testAFilmsTimeAsItsPlayerShowsIt() {
        XCTAssertEqual(FilmText.clock(7, hours: false), "0:07")
        XCTAssertEqual(FilmText.clock(123.9, hours: false), "2:03")
        XCTAssertEqual(FilmText.clock(8621, hours: true), "2:23:41")
        XCTAssertEqual(FilmText.clock(59, hours: true), "0:00:59")
        XCTAssertEqual(FilmText.clock(3723, hours: false), "1:02:03")
        XCTAssertEqual(FilmText.clock(-4, hours: false), "0:00")
        XCTAssertEqual(FilmText.clock(.nan, hours: false), "0:00")
    }

    /// A film whose damaged index gives it a length (or a chapter a start) of billions of years: its clock is shown,
    /// and the app doesn't stop on it, as it did.
    func testAClockForATimeNoWholeNumberHolds() {
        XCTAssertEqual(FilmText.clock(9.3e18, hours: true), "277777777777:46:40")
        XCTAssertEqual(FilmText.clock(.greatestFiniteMagnitude, hours: false), "277777777777:46:40")
        XCTAssertEqual(FilmText.clock(-.greatestFiniteMagnitude, hours: false), "0:00")
        XCTAssertEqual(FilmText.clock(-1e19, hours: true), "0:00:00")
        XCTAssertEqual(FilmText.clock(.infinity, hours: true), "0:00:00")
    }

    /// A damaged index can name a place at the very end of what a file's offsets count, or a sample that would end
    /// past it: such a sample is no part of a run, and nothing overflows (it stopped the app).
    func testADamagedIndexsPlacesNeverOverflow() {
        let top = Int64.max
        XCTAssertFalse(FilmRuns.joins(start: top - 10, end: top - 5, offset: top - 5, size: 100, gap: 0, most: 1000))
        XCTAssertTrue(FilmRuns.joins(start: top - 10, end: top - 5, offset: top - 5, size: 5, gap: 0, most: 1000))
        XCTAssertFalse(FilmRuns.joins(start: Int64.min, end: Int64.min + 1, offset: top, size: 0, gap: 256 << 10, most: 4 << 20))
        XCTAssertFalse(FilmRuns.joins(start: 0, end: 10, offset: top, size: 1, gap: top, most: Int.max))
        XCTAssertEqual(FilmRuns.count(offsets: [top - 1, top], sizes: [2, 1], gap: 0, most: 4 << 20), 1)
        XCTAssertEqual(FilmRuns.count(offsets: [-16, top], sizes: [8, 8], gap: 256 << 10, most: 4 << 20), 1)
        XCTAssertEqual(FilmRuns.count(offsets: [top - 30, top - 20, top - 10], sizes: [10, 10, 10], gap: 0, most: 4 << 20), 3)
        XCTAssertEqual(FilmRuns.count(offsets: [top - 30, top - 20, top - 10], sizes: [10, 10, 11], gap: 0, most: 4 << 20), 2)
    }
}
