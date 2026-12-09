import XCTest
@testable import WoodruffKit

/// Which Mac sends the family's alerts while the Mac Studio can't (`PushStandIn`).
final class PushStandInTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Mac Studio 2 at home, the Mac Studio gone for [gone] seconds.
    private func seen(gone: TimeInterval = 600, role: String? = "follower", ready: Bool = true, atHome: Bool = true,
                      hubHeard: Bool = false, followers: [String] = [], id: String = "B") -> PushStandIn.Seen {
        PushStandIn.Seen(role: role, ready: ready, atHome: atHome, hubLast: now.addingTimeInterval(-gone),
                         hubHeard: hubHeard, followers: followers, id: id)
    }

    func testAFollowerAtHomeSendsOnceTheMacStudioHasBeenGoneThreeMinutes() {
        XCTAssertEqual(PushStandIn.after, 180)
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 0), now: now))
        // (A release starts the Mac Studio's app again, and its updater opens a closed one, in under this.)
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 179), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 180), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 86_400), now: now))
    }

    func testItStopsTheMomentTheMacStudioIsHeardOrReached() {
        XCTAssertFalse(PushStandIn.standsIn(seen(hubHeard: true), now: now))
        // Reached at its address just now.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 0), now: now))
    }

    func testAMacAwayFromHomeNeverSends() {
        // The MacBook on the road: it can't see the Mac Studio, and that says nothing of the Mac Studio.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, atHome: false), now: now))
    }

    func testOnlyAFollowerThatIsReady() {
        // The Mac Studio's own rule is elsewhere (it always sends); a Mac the updater isn't set up on has the old one.
        XCTAssertFalse(PushStandIn.standsIn(seen(role: "hub"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(role: nil), now: now))
        // No push key here, or Send from This Mac turned off.
        XCTAssertFalse(PushStandIn.standsIn(seen(ready: false), now: now))
    }

    func testOfTwoFollowersAtHomeOneSends() {
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["C"], id: "B"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(followers: ["A"], id: "B"), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["C", "D"], id: "B"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(followers: ["C", "A"], id: "B"), now: now))
    }

    func testAClockSetBackIsNotAMacStudioGone() {
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: -3_600), now: now))
    }

    func testTheTVsAreAskedOnlyOnceItMatters() {
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 60), now: now))
        XCTAssertTrue(PushStandIn.nearlyDue(seen(gone: 90), now: now))
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 600, hubHeard: true), now: now))
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 600, role: "hub"), now: now))
    }
}
