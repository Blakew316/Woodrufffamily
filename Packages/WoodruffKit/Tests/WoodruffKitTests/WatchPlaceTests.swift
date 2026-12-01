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
