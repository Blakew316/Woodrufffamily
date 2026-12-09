import XCTest
@testable import AlertRules

/// Which Mac sends the family's alerts while the Mac Studio can't (`PushStandIn`).
final class PushStandInTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Mac Studio 2 at home, the Mac Studio gone for [gone] seconds.
    private func seen(gone: TimeInterval = 600, role: String? = "follower", ready: Bool = true, atHome: Bool = true,
                      hubHeard: Bool = false, followers: [String] = [], id: String = "B", standing: Bool = false,
                      standers: [String] = [], quiet: [String] = [], onBattery: Bool = false,
                      deaf: Bool = false) -> PushStandIn.Seen {
        PushStandIn.Seen(role: role, ready: ready, atHome: atHome, hubLast: now.addingTimeInterval(-gone),
                         hubHeard: hubHeard, followers: followers, id: id, standing: standing, standers: standers,
                         quiet: quiet, onBattery: onBattery, deaf: deaf)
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
        // The Mac that has the job too.
        XCTAssertFalse(PushStandIn.standsIn(seen(hubHeard: true, standing: true), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 0, standing: true), now: now))
    }

    func testAMacAwayFromHomeNeverSends() {
        // The MacBook on the road: it can't see the Mac Studio, and that says nothing of the Mac Studio.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, atHome: false), now: now))
        // One that had the job at home, and was carried out.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, atHome: false, standing: true), now: now))
    }

    func testOnlyAFollowerThatIsReady() {
        // The Mac Studio's own rule is elsewhere (it always sends); a Mac the updater isn't set up on has the old one.
        XCTAssertFalse(PushStandIn.standsIn(seen(role: "hub"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(role: nil), now: now))
        // No push key here, or Send from This Mac turned off.
        XCTAssertFalse(PushStandIn.standsIn(seen(ready: false), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(ready: false, standing: true), now: now))
    }

    func testOfTwoFollowersAtHomeTheLowestIdTakesItAtOnce() {
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 180, followers: ["C"], id: "B"), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 180, followers: ["C", "D"], id: "B"), now: now))
        // Not the lowest: it leaves the job to the one that is.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 180, followers: ["A"], id: "B"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 180, followers: ["C", "A"], id: "B"), now: now))
    }

    func testAnotherTakesItWhenTheLowestIdHasntWithinAMinute() {
        XCTAssertEqual(PushStandIn.grace, 60)
        // The MacBook (A) woke twenty seconds ago: heard ready, but it knows nothing of the Mac Studio for three
        // minutes yet. Mac Studio 2 (B) gives it a minute, then takes the job.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 20, followers: ["B"], id: "A"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 239, followers: ["A"], id: "B"), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 240, followers: ["A"], id: "B"), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 240, followers: ["C", "A"], id: "B"), now: now))
        // Three minutes on, the MacBook hears that B has the job, and leaves it there.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 200, followers: ["B"], id: "A", standers: ["B"]), now: now))
    }

    func testTheMacThatHasTheJobKeepsIt() {
        // Mac Studio 2 (B) sends. The MacBook (A, the lower id) wakes and is heard ready, not sending: B keeps the job.
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["A"], id: "B", standing: true), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["A", "C"], id: "B", standing: true), now: now))
        // And the MacBook doesn't take it, however long it has missed the Mac Studio.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, followers: ["B"], id: "A", standers: ["B"]), now: now))
        // A MacBook that has the job keeps it off its charger too.
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 200, id: "A", standing: true, onBattery: true), now: now))
    }

    func testOfTwoThatHaveTheJobTheHigherIdGivesWay() {
        // Both took it in the same moment (neither had heard the other say so yet).
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["B"], id: "A", standing: true, standers: ["B"]), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(followers: ["A"], id: "B", standing: true, standers: ["A"]), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(followers: ["A", "C"], id: "B", standing: true, standers: ["C", "A"]), now: now))
    }

    func testAMacBookOffItsChargerLetsADesktopGoFirst() {
        XCTAssertEqual(PushStandIn.batteryGrace, 120)
        // The MacBook (A) has the lowest id, and is on its battery: it waits five minutes in all.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 180, followers: ["B"], id: "A", onBattery: true), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 299, followers: ["B"], id: "A", onBattery: true), now: now))
        // Mac Studio 2 (B) took the job at four minutes (the lowest id hadn't), so the MacBook hears it has it.
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 240, followers: ["A"], id: "B"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 300, followers: ["B"], id: "A", standers: ["B"], onBattery: true), now: now))
        // No desktop took it: the MacBook does, battery or not.
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 300, followers: ["B"], id: "A", onBattery: true), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 299, id: "A", onBattery: true), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 300, id: "A", onBattery: true), now: now))
    }

    func testALowerIdOnABuildFromBeforeThisIsWaitedFor() {
        // It can't say whether it has the job, and by its own rule (the lowest id sends) it takes it: never two.
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, followers: ["A"], id: "B", quiet: ["A"]), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, followers: ["A"], id: "B", quiet: ["A"], onBattery: true), now: now))
        // The Mac that has the job gives way to it, as it did before.
        XCTAssertFalse(PushStandIn.standsIn(seen(followers: ["A"], id: "B", standing: true, quiet: ["A"]), now: now))
        // A higher id on such a build leaves the job to this Mac by that same rule.
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 180, followers: ["C"], id: "B", quiet: ["C"]), now: now))
        XCTAssertTrue(PushStandIn.standsIn(seen(followers: ["C"], id: "B", standing: true, quiet: ["C"]), now: now))
    }

    func testAMacThatCantHearTheOthersDoesntTakeTheJob() {
        // The MacBook (A) has the job. Mac Studio 2's (B) search of the network fails: it hears nobody now, the
        // MacBook neither, and would take itself for the only Mac at home.
        XCTAssertTrue(PushStandIn.standsIn(seen(gone: 86_400, id: "B"), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, id: "B", deaf: true), now: now))
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: 86_400, id: "B", onBattery: true, deaf: true), now: now))
        // The Mac that has the job keeps it meanwhile.
        XCTAssertTrue(PushStandIn.standsIn(seen(id: "B", standing: true, deaf: true), now: now))
        // Its search failed, and has shown nothing since, for four and a half minutes at most: what another Mac last
        // said would count no more by then.
        XCTAssertFalse(PushStandIn.deaf(since: nil, now: now))
        XCTAssertTrue(PushStandIn.deaf(since: now, now: now))
        XCTAssertTrue(PushStandIn.deaf(since: now.addingTimeInterval(-269), now: now))
        XCTAssertFalse(PushStandIn.deaf(since: now.addingTimeInterval(-270), now: now))
        XCTAssertFalse(PushStandIn.deaf(since: now.addingTimeInterval(-3_600), now: now))
    }

    func testAClockSetBackIsNotAMacStudioGone() {
        XCTAssertFalse(PushStandIn.standsIn(seen(gone: -3_600), now: now))
    }

    func testTheRouterAndTheTVsAreAskedOnlyOnceItMatters() {
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 60), now: now))
        XCTAssertTrue(PushStandIn.nearlyDue(seen(gone: 90), now: now))
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 600, hubHeard: true), now: now))
        XCTAssertFalse(PushStandIn.nearlyDue(seen(gone: 600, role: "hub"), now: now))
    }

    func testAMacThatHasTheJobIsNotTakenForAwayOnOneLook() {
        XCTAssertEqual(PushStandIn.patience, 4)
        XCTAssertTrue(PushStandIn.countsAsHome(atHome: true, standing: false, misses: 0))
        XCTAssertTrue(PushStandIn.countsAsHome(atHome: true, standing: true, misses: 0))
        // A Mac that hasn't the job has to show it's at home, at that look.
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: false, misses: 0))
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: false, misses: 1))
        // One that has it: a TV slow to answer, the Wi‑Fi not back after waking. Three looks pass; the fourth doesn't.
        XCTAssertTrue(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 1))
        XCTAssertTrue(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 3))
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 4))
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 9))
    }

    func testAMacOnAnotherNetworkIsAwayAtOnce() {
        // The MacBook had the job when its lid was closed, and is opened at the office: on that network at its
        // first look, it isn't waited for.
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 1, elsewhere: true))
        XCTAssertFalse(PushStandIn.countsAsHome(atHome: false, standing: false, misses: 0, elsewhere: true))
        // With no address yet (the Wi‑Fi not back after waking) it can't tell, and that look passes.
        XCTAssertTrue(PushStandIn.countsAsHome(atHome: false, standing: true, misses: 1, elsewhere: false))
        // And it tells the iPhones nothing: from there it knows nothing of the Mac Studio, and at home another Mac
        // may have the job by now.
        XCTAssertNil(PushStandIn.notice(.away, name: "The MacBook Pro"))
    }

    func testAMacCountsAsHeardWhileItMayHaveMissedTwoRenewals() {
        // Each Mac says something new every 120 seconds.
        XCTAssertEqual(PushStandIn.fresh, 270)
        XCTAssertGreaterThan(PushStandIn.fresh, 2 * 120)
    }

    func testTheIPhonesHearThatTheMacStudioIsAwayOnceWithASound() {
        let words = PushStandIn.Notice(title: "The Mac Studio isn’t answering", body: "Mac Studio 2 sends the alerts until it’s back.",
                                       sound: true, passive: false)
        XCTAssertEqual(PushStandIn.notice(.started(told: false), name: "Mac Studio 2"), words)
        // Started again while the Mac Studio is still away (it had stopped: no TV answered for a while): the same
        // words in the first one's place, without a sound.
        var quietly = words
        quietly.sound = false
        quietly.passive = true
        XCTAssertEqual(PushStandIn.notice(.started(told: true), name: "Mac Studio 2"), quietly)
    }

    func testTheMacStudioIsSaidToBeBackOnlyWhenItIs() {
        XCTAssertEqual(PushStandIn.notice(.hubBack, name: "Mac Studio 2"),
                       PushStandIn.Notice(title: "The Mac Studio is back", body: "It sends the alerts again.", sound: false, passive: true))
        // Another Mac has the job: the alerts go on, and there's nothing to say.
        XCTAssertNil(PushStandIn.notice(.anotherMac, name: "Mac Studio 2"))
        // It stopped for another reason (it can't show it's at home any more, or it no longer sends): said plainly,
        // without a sound.
        XCTAssertEqual(PushStandIn.notice(.stopped, name: "The MacBook Pro"),
                       PushStandIn.Notice(title: "The MacBook Pro stopped sending the alerts", body: "The Mac Studio still isn’t answering.",
                                          sound: false, passive: false))
    }
}
