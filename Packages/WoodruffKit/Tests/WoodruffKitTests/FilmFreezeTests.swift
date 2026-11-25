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

    private func look(_ at: Double, position: Double, loaded: Double? = nil, bytes: Int64 = 0, wants: Bool = true) -> FilmFreeze.Look {
        FilmFreeze.Look(at: at, position: position, loaded: loaded ?? position, bytes: bytes, wantsToPlay: wants)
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

    /// A slow connection: the film stands still but more of it keeps coming. That is waiting, however long it takes.
    func testAFilmStillArrivingIsNotFrozen() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 400) { at in
            self.look(at, position: min(at, 180), bytes: Int64(at) * 50_000)
        }
        XCTAssertTrue(steps.isEmpty)
    }

    /// Opened again three times, twenty seconds apart, and frozen still: said why, once.
    func testItGivesUpAfterThreeTriesAndSaysSoOnce() {
        var watch = FilmFreeze()
        let steps = run(&watch, from: 0, to: 400) { at in self.look(at, position: min(at, 180)) }
        XCTAssertEqual(steps.map { $0.1 }, [.reopen, .reopen, .reopen, .giveUp])
        XCTAssertEqual(steps.map { $0.0 }, [200, 220, 240, 260])
    }

    /// A film that played calmly for five minutes after being opened again gets its three tries back.
    func testTheTriesComeBackAfterItPlaysCalmly() {
        var watch = FilmFreeze()
        // Frozen at 180 until it's opened again at 200, then it plays on from there.
        _ = run(&watch, from: 0, to: 200) { at in self.look(at, position: min(at, 180)) }
        XCTAssertEqual(watch.reopens, 1)
        _ = run(&watch, from: 201, to: 520) { at in self.look(at, position: 180 + (at - 200)) }
        XCTAssertEqual(watch.reopens, 0)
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
