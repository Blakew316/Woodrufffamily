import XCTest
@testable import WoodruffKit

final class FilmFreezeTests: XCTestCase {
    /// Looks at the film once a second from [from] up to [to], with what [film] says it is at each second; the steps
    /// that weren't `.none`, with the second each came at.
    private func run(_ watch: inout FilmFreeze, from: Int, to: Int, film: (Double) -> FilmFreeze.Look) -> [(Int, FilmFreeze.Step)] {
        var steps: [(Int, FilmFreeze.Step)] = []
        for second in from...to {
            let step = watch.look(film(Double(second)))
            if step != .none { steps.append((second, step)) }
        }
        return steps
    }

    private func look(_ at: Double, position: Double, loaded: Double? = nil, bytes: Int64 = 0, wants: Bool = true,
                      failed: Bool = false) -> FilmFreeze.Look {
        FilmFreeze.Look(at: at, position: position, loaded: loaded ?? position, bytes: bytes, wantsToPlay: wants, failed: failed)
    }

    func testAFilmThatPlaysIsLeftAlone() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 600) { self.look($0, position: $0, loaded: $0 + 60, bytes: Int64($0) * 400_000) }
        XCTAssertTrue(steps.isEmpty)
        XCTAssertEqual(watch.reopens, 0)
    }

    func testAFilmSomeonePausedIsNeverTouched() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 600) { self.look($0, position: 180, loaded: 240, wants: false) }
        XCTAssertTrue(steps.isEmpty)
    }

    /// Three minutes in, nothing moves and nothing more arrives: opened again there after twenty seconds.
    func testAFrozenFilmIsOpenedAgain() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 205) { at in
            self.look(at, position: min(at, 180), bytes: Int64(min(at, 180)) * 400_000)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.reopen])
        XCTAssertEqual(steps.first?.0, 200)
        XCTAssertEqual(watch.reopens, 1)
    }

    /// The next part is in hand and the player still waits: told to play first, opened again only if that didn't help.
    func testAFilmWithItsNextPartInHandIsNudgedFirst() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 205) { at in
            self.look(at, position: min(at, 180), loaded: 240, bytes: 96_000_000)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.nudge, .reopen])
        XCTAssertEqual(steps.map { $0.0 }, [188, 200])
    }

    /// A slow connection: the film stands still but more of it keeps coming, and the player takes a little more of it
    /// in each minute. That is waiting, however long it takes.
    func testAFilmStillArrivingIsNotFrozen() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 500) { at in
            self.look(at, position: min(at, 180), loaded: at < 180 ? at : 180 + 0.3 * ((at - 180) / 60).rounded(.down),
                      bytes: Int64(at) * 50_000)
        }
        XCTAssertTrue(steps.isEmpty)
    }

    /// A connection that brings a fifth of what the film needs: the player holds a little more each second, less
    /// than counts in one look. Those gains add up: it's waiting, however long it takes.
    func testAFilmArrivingSlowlyIsNotFrozen() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 700) { at in
            self.look(at, position: min(at, 180), loaded: at < 180 ? at : 180 + 0.2 * (at - 180), bytes: Int64(at) * 50_000)
        }
        // (Told to play once it has two seconds in hand; never opened again.)
        XCTAssertEqual(steps.map { $0.1 }, [.nudge])
    }

    /// The player has stopped, and drops a part of the film and takes the same part again, over and over: what it
    /// holds goes back and forth and never further. With nothing new arriving that's frozen after twenty seconds.
    func testAFilmThePlayerDropsAndTakesAgainIsOpenedAgain() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 205) { at in
            self.look(at, position: min(at, 180), loaded: at < 180 ? at : (Int(at) % 2 == 0 ? 185 : 190),
                      bytes: Int64(min(at, 180)) * 400_000)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.nudge, .reopen])
        // (The first rise, at 181 s, is more of the film; nothing after it is.)
        XCTAssertEqual(steps.last?.0, 201)
    }

    /// The same while parts of the film keep arriving: two minutes of holding nothing further is frozen.
    func testAFilmHeldBackAndForthWhileMoreArrivesIsOpenedAgain() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 305) { at in
            self.look(at, position: min(at, 180), loaded: at < 180 ? at : (Int(at) % 2 == 0 ? 185 : 190), bytes: Int64(at) * 50_000)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.nudge, .reopen])
        XCTAssertEqual(steps.last?.0, 301)
    }

    /// The player has stopped but goes on asking, and parts of the film keep arriving that it takes none of in (the
    /// iPad's films: 822 MB handed to the player for 286 MB of film). Two minutes of that is frozen, not waiting.
    func testAFilmThePlayerTakesNothingMoreOfIsOpenedAgain() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 310) { at in
            self.look(at, position: min(at, 180), bytes: Int64(at) * 50_000)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.reopen])
        XCTAssertEqual(steps.first?.0, 300)
    }

    /// The player says it can't go on with the film (its item failed): opened again after a few seconds, with nothing
    /// to wait for, and said why once that hasn't helped three times.
    func testAFilmThePlayerCantGoOnWithIsOpenedAgainSooner() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 230) { at in
            self.look(at, position: min(at, 180), loaded: 240, bytes: Int64(at) * 50_000, failed: at > 180)
        }
        XCTAssertEqual(steps.map { $0.1 }, [.reopen, .reopen, .reopen, .giveUp])
        XCTAssertEqual(steps.map { $0.0 }, [188, 196, 204, 212])
    }

    /// How long it has stood still is told, and is nothing again once it moves or someone pauses it.
    func testHowLongItHasStoodStillIsTold() {
        var watch = FilmFreeze()
        _ = run(&watch, from: 0, to: 190) { at in self.look(at, position: min(at, 180), bytes: Int64(at) * 50_000) }
        XCTAssertEqual(watch.still, 10)
        _ = watch.look(look(191, position: 181))
        XCTAssertEqual(watch.still, 0)
        _ = run(&watch, from: 192, to: 200) { at in self.look(at, position: 181) }
        XCTAssertEqual(watch.still, 9)
        _ = watch.look(look(201, position: 181, wants: false))
        XCTAssertEqual(watch.still, 0)
    }

    /// Opened again three times, twenty seconds apart, and frozen still: said why, once.
    func testItGivesUpAfterThreeTriesAndSaysSoOnce() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 400) { at in self.look(at, position: min(at, 180)) }
        XCTAssertEqual(steps.map { $0.1 }, [.reopen, .reopen, .reopen, .giveUp])
        XCTAssertEqual(steps.map { $0.0 }, [200, 220, 240, 260])
    }

    /// A film that played on for a minute after being opened again gets its three tries back.
    func testTheTriesComeBackAfterItPlaysCalmly() {
        var watch = FilmFreeze()
        // Frozen at 180 until it's opened again at 200, then it plays on from there.
        _ = run(&watch, from: 0, to: 200) { at in self.look(at, position: min(at, 180)) }
        XCTAssertEqual(watch.reopens, 1)
        _ = run(&watch, from: 201, to: 255) { at in self.look(at, position: 180 + (at - 200)) }
        XCTAssertEqual(watch.reopens, 1)
        _ = run(&watch, from: 256, to: 265) { at in self.look(at, position: 180 + (at - 200)) }
        XCTAssertEqual(watch.reopens, 0)
    }

    /// A film that freezes every four minutes, and plays on each time it's opened again, is never given up on.
    func testAFilmEachReopeningRevivesIsNeverGivenUpOn() {
        var watch = FilmFreeze()
        var position = 0.0
        var frozenSince: Double?
        var steps: [FilmFreeze.Step] = []
        for second in 0...3600 {
            let at = Double(second)
            // Plays for four minutes, then stands still until it's opened again.
            if frozenSince == nil, second > 0, second % 240 == 0 { frozenSince = at }
            if frozenSince == nil { position += 1 }
            let step = watch.look(look(at, position: position))
            if step == .reopen { frozenSince = nil }
            if step != .none { steps.append(step) }
        }
        XCTAssertFalse(steps.contains(.giveUp))
        XCTAssertGreaterThanOrEqual(steps.filter { $0 == .reopen }.count, 10)
        XCTAssertLessThanOrEqual(watch.reopens, 1)
    }

    /// A pause by someone in the middle of a freeze starts the count afresh when they press play.
    func testAPauseStartsTheCountAfresh() {
        var watch = FilmFreeze()
        _ = run(&watch, from: 0, to: 195) { at in self.look(at, position: min(at, 180)) }
        _ = run(&watch, from: 196, to: 300) { at in self.look(at, position: 180, wants: false) }
        let steps = run(&watch, from: 301, to: 322) { at in self.look(at, position: 180) }
        XCTAssertEqual(steps.map { $0.0 }, [321])
        XCTAssertEqual(steps.map { $0.1 }, [.reopen])
    }
}
