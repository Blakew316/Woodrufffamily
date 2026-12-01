import XCTest
@testable import WoodruffKit

final class WatchPlaceTests: XCTestCase {
    private let hour = 3_600_000.0

    func testPartWayThroughIsPastTenSecondsAndShortOfTheCredits() {
        XCTAssertFalse(WatchPlace.resumable(pos: 10_000, dur: hour))
        XCTAssertTrue(WatchPlace.resumable(pos: 10_001, dur: hour))
        XCTAssertTrue(WatchPlace.resumable(pos: 0.94 * hour, dur: hour))
        XCTAssertFalse(WatchPlace.resumable(pos: 0.95 * hour, dur: hour))
        // A length not known yet counts.
        XCTAssertTrue(WatchPlace.resumable(pos: 600_000, dur: 0))
    }

    func testTheEndIsTheLastTwentiethOrTheLastFiveSeconds() {
        XCTAssertFalse(WatchPlace.atEnd(pos: 0.94 * hour, dur: hour))
        XCTAssertTrue(WatchPlace.atEnd(pos: 0.95 * hour, dur: hour))
        // A short clip: its last five seconds.
        XCTAssertTrue(WatchPlace.atEnd(pos: 56_000, dur: 60_000))
        XCTAssertFalse(WatchPlace.atEnd(pos: 50_000, dur: 60_000))
        // No length known: never the end.
        XCTAssertFalse(WatchPlace.atEnd(pos: hour, dur: 0))
    }

    func testPlayingIntoTheEndIsNoJumpButDraggingThereIs() {
        // Reports ten seconds apart, or twenty of film at twice the speed.
        XCTAssertFalse(WatchPlace.jumped(from: 0.94 * hour, to: 0.94 * hour + 10_000))
        XCTAssertFalse(WatchPlace.jumped(from: 0.94 * hour, to: 0.94 * hour + 20_000))
        // Dragged from the middle to the credits.
        XCTAssertTrue(WatchPlace.jumped(from: 0.5 * hour, to: 0.97 * hour))
        // Back is never a jump into the end.
        XCTAssertFalse(WatchPlace.jumped(from: 0.97 * hour, to: 0.5 * hour))
        // Where it was isn't known: no jump.
        XCTAssertFalse(WatchPlace.jumped(from: nil, to: 0.97 * hour))
    }

    func testAFilmPlayedIntoItsEndIsWatchedAtTheFirstReportThere() {
        var r = WatchPlace.Reports()
        // Started from the beginning with nothing kept for it, reported every ten seconds.
        var at = 10_000.0
        while !WatchPlace.atEnd(pos: at, dur: hour) {
            XCTAssertFalse(r.report("drive:a", pos: at, dur: hour, kept: nil))
            at += 10_000
        }
        XCTAssertTrue(r.report("drive:a", pos: at, dur: hour, kept: nil))
        XCTAssertNil(r.jumpedKey)
    }

    func testADragIntoTheCreditsBeforeTheFirstReportIsNoWatch() {
        // A title not started yet (nothing kept for it), dragged into its credits in its first seconds: its players
        // say nothing until it has moved from where it started, so the drag is the first report.
        var r = WatchPlace.Reports()
        XCTAssertFalse(r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: nil))
        XCTAssertEqual(r.jumpedKey, "drive:a")
        // Dragged back: still not watched, and nothing is finished as it closes.
        XCTAssertFalse(r.report("drive:a", pos: 0.3 * hour, dur: hour, kept: nil))
        XCTAssertNil(r.jumpedKey)
        XCTAssertNil(r.stopped(handedOn: false))
    }

    func testADragIntoTheCreditsCountsOnceItPlaysOnThere() {
        var r = WatchPlace.Reports()
        XCTAssertFalse(r.report("drive:a", pos: 0.5 * hour, dur: hour, kept: (next: false, pos: 0.4 * hour)))
        XCTAssertFalse(r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour)))
        XCTAssertTrue(r.report("drive:a", pos: 0.97 * hour + 10_000, dur: hour, kept: (next: false, pos: 0.97 * hour)))
    }

    func testTheFirstReportGoesFromThePlaceKept() {
        // Part way through on another visit: the first report here goes from there.
        var r = WatchPlace.Reports()
        XCTAssertTrue(r.report("drive:a", pos: 0.96 * hour, dur: hour, kept: (next: false, pos: 0.96 * hour - 20_000)))
        // From far back: a jump.
        var far = WatchPlace.Reports()
        XCTAssertFalse(far.report("drive:a", pos: 0.96 * hour, dur: hour, kept: (next: false, pos: 0.2 * hour)))
        // An up-next episode's place counts as its start.
        var next = WatchPlace.Reports()
        XCTAssertFalse(next.report("drive:e2", pos: 0.97 * hour, dur: hour, kept: (next: true, pos: 0.97 * hour)))
    }

    func testClosedWhereADragIntoTheCreditsTookItIsWatched() {
        var r = WatchPlace.Reports()
        _ = r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour))
        let closed = r.stopped(handedOn: false)
        XCTAssertEqual(closed?.key, "drive:a")
        XCTAssertEqual(closed?.pos, 0.97 * hour)
        // All of it let go: the next play's first report starts afresh.
        XCTAssertEqual(r, WatchPlace.Reports())
    }

    func testAFilmHandedToTheOtherPlayerHasNotStopped() {
        // Dragged into its credits, where Apple's player stood still and handed it to the app's own player.
        var r = WatchPlace.Reports()
        _ = r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour))
        XCTAssertNil(r.stopped(handedOn: true))
        XCTAssertEqual(r.lastKey, "drive:a")
        XCTAssertEqual(r.jumpedKey, "drive:a")
        // Dragged back there: not watched, and closing it then finishes nothing.
        XCTAssertFalse(r.report("drive:a", pos: 0.5 * hour, dur: hour, kept: (next: false, pos: 0.97 * hour)))
        XCTAssertNil(r.stopped(handedOn: false))
    }

    func testAFilmHandedOverAndClosedThereIsWatched() {
        // Handed over at the place the drag took it, and closed before the new player said anything: closed there.
        var r = WatchPlace.Reports()
        _ = r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour))
        XCTAssertNil(r.stopped(handedOn: true))
        XCTAssertEqual(r.stopped(handedOn: false)?.key, "drive:a")
    }

    func testTheNextPlayersFirstReportGoesOnFromTheLastBeforeTheHandOver() {
        // Played into its last minutes and handed over: the new player's first report, in the credits, was played
        // there, not jumped.
        var r = WatchPlace.Reports()
        XCTAssertFalse(r.report("drive:a", pos: 0.945 * hour, dur: hour, kept: (next: false, pos: 0.945 * hour - 10_000)))
        XCTAssertNil(r.stopped(handedOn: true))
        XCTAssertTrue(r.report("drive:a", pos: 0.945 * hour + 25_000, dur: hour, kept: (next: false, pos: 0.945 * hour)))
        // Dragged into the credits, handed over, and the new player's first report a jump from the middle: no watch
        // until it plays on there.
        var d = WatchPlace.Reports()
        _ = d.report("drive:a", pos: 0.5 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour - 10_000))
        XCTAssertNil(d.stopped(handedOn: true))
        XCTAssertFalse(d.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour)))
        XCTAssertTrue(d.report("drive:a", pos: 0.97 * hour + 10_000, dur: hour, kept: (next: false, pos: 0.97 * hour)))
    }

    func testAnotherTitleReportedForgetsTheJump() {
        var r = WatchPlace.Reports()
        _ = r.report("drive:a", pos: 0.97 * hour, dur: hour, kept: (next: false, pos: 0.5 * hour))
        XCTAssertFalse(r.report("drive:b", pos: 0.3 * hour, dur: hour, kept: nil))
        XCTAssertNil(r.jumpedKey)
        XCTAssertNil(r.stopped(handedOn: false))
        // A length not known yet: never the end.
        var n = WatchPlace.Reports()
        XCTAssertFalse(n.report("drive:a", pos: hour, dur: 0, kept: nil))
        XCTAssertNil(n.jumpedKey)
    }

    func testAnUpNextEpisodeStaysUpNextForItsFirstTenSeconds() {
        XCTAssertTrue(WatchPlace.stillNext(wasNext: true, pos: 4_000))
        XCTAssertTrue(WatchPlace.stillNext(wasNext: true, pos: 10_000))
        XCTAssertFalse(WatchPlace.stillNext(wasNext: true, pos: 10_001))
        XCTAssertFalse(WatchPlace.stillNext(wasNext: false, pos: 4_000))
    }

    func testFinishingAnEpisodeMakesTheNextUpNextUnlessItsPartWayThrough() {
        // Nothing kept for it.
        XCTAssertEqual(WatchPlace.afterFinish(had: nil), .upNext)
        // A few seconds of it kept (opened by mistake and closed): up next all the same.
        XCTAssertEqual(WatchPlace.afterFinish(had: (next: false, pos: 6_000, dur: hour)), .upNext)
        // Already up next: up next again, at the front.
        XCTAssertEqual(WatchPlace.afterFinish(had: (next: true, pos: 0, dur: 0)), .upNext)
        // Part way through: kept, at the front.
        XCTAssertEqual(WatchPlace.afterFinish(had: (next: false, pos: 0.4 * hour, dur: hour)), .toFront)
        // At its credits: not part way, so up next from its start.
        XCTAssertEqual(WatchPlace.afterFinish(had: (next: false, pos: 0.96 * hour, dur: hour)), .upNext)
    }

    func testTheNextSeasonIsTheLowestNumberedAboveIt() {
        // Listed out of order, with specials and a folder without a number.
        let numbers: [Int?] = [3, 0, 1, nil, 2]
        XCTAssertEqual(WatchPlace.nextSeason(after: 1, among: numbers), 4)
        XCTAssertEqual(WatchPlace.nextSeason(after: 2, among: numbers), 0)
        XCTAssertNil(WatchPlace.nextSeason(after: 3, among: numbers))
        // After the specials: the first season.
        XCTAssertEqual(WatchPlace.nextSeason(after: 0, among: numbers), 2)
        // A gap: season 4 after season 2.
        XCTAssertEqual(WatchPlace.nextSeason(after: 2, among: [1, 4, 2]), 1)
        // Not known which season it was.
        XCTAssertNil(WatchPlace.nextSeason(after: nil, among: numbers))
    }
}
