import XCTest
@testable import WoodruffKit

final class WebOSAutoUpdateTests: XCTestCase {
    func testABuildIsTriedAtOnceThenHourlyThenTwiceADayForEver() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(WebOSAutoUpdate.due(nil, tag: "webos-33", now: now))
        let once = WebOSAutoUpdate.Tried(tag: "webos-33", tries: 1, at: now)
        XCTAssertFalse(WebOSAutoUpdate.due(once, tag: "webos-33", now: now.addingTimeInterval(600)))
        XCTAssertTrue(WebOSAutoUpdate.due(once, tag: "webos-33", now: now.addingTimeInterval(3600)))
        // A newer build starts afresh.
        XCTAssertTrue(WebOSAutoUpdate.due(once, tag: "webos-34", now: now.addingTimeInterval(60)))
        let spent = WebOSAutoUpdate.Tried(tag: "webos-33", tries: 4, at: now)
        XCTAssertFalse(WebOSAutoUpdate.due(spent, tag: "webos-33", now: now.addingTimeInterval(3600)))
        XCTAssertTrue(WebOSAutoUpdate.due(spent, tag: "webos-33", now: now.addingTimeInterval(12 * 3600)))
        // One the TV said it installed isn't put on again, whatever version the TV goes on reporting.
        let done = WebOSAutoUpdate.Tried(tag: "webos-33", tries: 1, at: now, done: true)
        XCTAssertFalse(WebOSAutoUpdate.due(done, tag: "webos-33", now: now.addingTimeInterval(7 * 86_400)))
        XCTAssertTrue(WebOSAutoUpdate.due(done, tag: "webos-34", now: now))
    }

    func testATryIsCountedOnTopOfThoseBeforeForTheSameBuild() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // Never tried: the first.
        XCTAssertEqual(WebOSAutoUpdate.counted(nil, tag: "webos-62", now: now), WebOSAutoUpdate.Tried(tag: "webos-62", tries: 1, at: now))
        // Tried for an older build only: a newer build starts afresh.
        let older = WebOSAutoUpdate.Tried(tag: "webos-61", tries: 3, at: now.addingTimeInterval(-86_400))
        XCTAssertEqual(WebOSAutoUpdate.counted(older, tag: "webos-62", now: now), WebOSAutoUpdate.Tried(tag: "webos-62", tries: 1, at: now))
        // The same build again: one more, from now.
        let third = WebOSAutoUpdate.Tried(tag: "webos-62", tries: 3, at: now.addingTimeInterval(-3600))
        XCTAssertEqual(WebOSAutoUpdate.counted(third, tag: "webos-62", now: now), WebOSAutoUpdate.Tried(tag: "webos-62", tries: 4, at: now))
    }

    func testATryPutBackForAFilmLeavesTheTVDueAtTheNextLook() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        // The next look, ten minutes on.
        let next = now.addingTimeInterval(600)
        // Never tried: the try counted before the install holds the TV off for an hour.
        let first = WebOSAutoUpdate.counted(nil, tag: "webos-62", now: now)
        XCTAssertFalse(WebOSAutoUpdate.due(first, tag: "webos-62", now: next))
        // A film started while the package came down, and the TV was left alone: what was there before (nothing) is
        // put back, and the TV is due.
        XCTAssertTrue(WebOSAutoUpdate.due(nil, tag: "webos-62", now: next))
        // Three tries before, the last an hour ago: a fourth would hold it off for twelve hours.
        let before = WebOSAutoUpdate.Tried(tag: "webos-62", tries: 3, at: now.addingTimeInterval(-3600))
        let fourth = WebOSAutoUpdate.counted(before, tag: "webos-62", now: now)
        XCTAssertFalse(WebOSAutoUpdate.due(fourth, tag: "webos-62", now: now.addingTimeInterval(3600)))
        XCTAssertTrue(WebOSAutoUpdate.due(fourth, tag: "webos-62", now: now.addingTimeInterval(12 * 3600)))
        // Put back, it's due at the next look.
        XCTAssertTrue(WebOSAutoUpdate.due(before, tag: "webos-62", now: next))
    }

    func testATVWhoseWoodruffDoesntAnswerIsLookedAtOverSSHOnceAnHourForEachBuild() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertTrue(WebOSAutoUpdate.lookDue(nil, now: now))
        XCTAssertFalse(WebOSAutoUpdate.lookDue(now, now: now.addingTimeInterval(600)))
        XCTAssertTrue(WebOSAutoUpdate.lookDue(now, now: now.addingTimeInterval(3600)))
        // A clock that went back doesn't hold it off.
        XCTAssertTrue(WebOSAutoUpdate.lookDue(now, now: now.addingTimeInterval(-60)))
    }

    func testATVThatDoesntAnswerIsTakenForBehindFromTheVersionLastSeenOrLookedAtWhenNoneWas() {
        let newest = WoodruffVersion("webos-62")
        // This app is opened again with every release: a TV that hasn't answered since has no version here.
        XCTAssertTrue(WebOSAutoUpdate.mayBeBehind(lastKnown: "2.0.61", newest: newest))
        XCTAssertFalse(WebOSAutoUpdate.mayBeBehind(lastKnown: "2.0.62", newest: newest))
        XCTAssertFalse(WebOSAutoUpdate.mayBeBehind(lastKnown: "2.0.63", newest: newest))
        // Never seen: it may be, so it's looked at over SSH, where its version is read.
        XCTAssertTrue(WebOSAutoUpdate.mayBeBehind(lastKnown: nil, newest: newest))
        XCTAssertTrue(WebOSAutoUpdate.mayBeBehind(lastKnown: "", newest: newest))
        // No release read: nothing to be behind.
        XCTAssertFalse(WebOSAutoUpdate.mayBeBehind(lastKnown: "2.0.1", newest: nil))
    }

    func testTheVersionOnTheTVIsReadFromItsAppInfo() {
        let appInfo = """
        {
          "id": "com.woodruff.family",
          "version": "2.0.61",
          "vendor": "Woodruff",
          "title": "Woodruff Family"
        }
        """
        XCTAssertEqual(WebOSAutoUpdate.version(inAppInfo: appInfo), "2.0.61")
        XCTAssertEqual(WebOSAutoUpdate.version(inAppInfo: #"{"id":"x","version":"2.0.7"}"#), "2.0.7")
        XCTAssertNil(WebOSAutoUpdate.version(inAppInfo: ""))
        XCTAssertNil(WebOSAutoUpdate.version(inAppInfo: "cat: can't open appinfo.json"))
        XCTAssertNil(WebOSAutoUpdate.version(inAppInfo: #"{"version": "next"}"#))
    }

    func testDraftsPreReleasesAndFilesStillUploadingArePassedBy() throws {
        func release(_ tag: String, _ extra: String = "", state: String? = "uploaded") -> String {
            let file = #"{"name":"woodruff-family.ipk","url":"https://api.github.com/a/1","browser_download_url":"https://github.com/d/1","size":10"#
                + (state.map { #","state":"\#($0)""# } ?? "") + "}"
            return #"{"tag_name":"\#(tag)","assets":[\#(file)]\#(extra)}"#
        }
        let all = try JSONDecoder().decode([Release].self, from: Data(("[" + [
            release("webos-41", #","draft":true"#), release("webos-40", #","prerelease":true"#),
            release("webos-39", state: "open"), release("webos-38"), release("v2.0.402", #","prerelease":true"#), release("v2.0.401", state: nil),
        ].joined(separator: ",") + "]").utf8))
        let lg = try XCTUnwrap(ReleaseFeed.newest(in: all, for: .webOS))
        XCTAssertEqual(lg.tag_name, "webos-39")
        // Its package is still uploading: none yet (the LG isn't tried, so no hour is lost on a download that fails).
        XCTAssertTrue(lg.assets.isEmpty)
        let android = try XCTUnwrap(ReleaseFeed.newest(in: all, for: .android))
        XCTAssertEqual(android.tag_name, "v2.0.401")
        // A file GitHub gives no state for counts as there.
        XCTAssertEqual(android.assets.count, 1)
    }

    #if os(macOS)
    func testEachMacPutsThePackageOnTheTVUnderItsOwnName() {
        let dev = WebOSInstaller.destination(WebOSSSH(host: "10.0.0.9", mode: .developerMode))
        let root = WebOSInstaller.destination(WebOSSSH(host: "10.0.0.9", mode: .root))
        XCTAssertTrue(dev.hasPrefix("/media/developer/temp/woodruff-") && dev.hasSuffix(".ipk"), dev)
        XCTAssertTrue(root.hasPrefix("/tmp/woodruff-") && root.hasSuffix(".ipk"), root)
        XCTAssertNotEqual(dev, "/media/developer/temp/woodruff.ipk")
        // The same name each time on this Mac, so a copy left behind is replaced by its next one.
        XCTAssertEqual(dev, WebOSInstaller.destination(WebOSSSH(host: "10.0.0.12")))
        let script = WebOSInstaller.installScript(dest: dev, launch: false)
        XCTAssertTrue(script.contains("L=" + String(dev.dropLast(4)) + "-install.log;"), script)
        // The service's name is put together on the TV: the script's own shell is never taken for the service.
        XCTAssertFalse(script.contains("com.woodruff.family.service"))
    }
    #endif

    func testTheSavedWayInComesFirstThenEachAddressBothWays() {
        let saved = WebOSSSH(host: "10.0.0.9", mode: .developerMode, keyPath: "~/.ssh/k")
        let ways = WebOSAutoUpdate.ways(saved: saved, hosts: ["10.0.0.9", nil, " ", "10.0.0.12", "10.0.0.12"])
        XCTAssertEqual(ways.map { "\($0.user)@\($0.host):\($0.port)" },
                       ["prisoner@10.0.0.9:9922", "root@10.0.0.9:22", "root@10.0.0.12:22", "prisoner@10.0.0.12:9922"])
        XCTAssertEqual(ways[1].keyPath, "~/.ssh/k")
        XCTAssertTrue(WebOSAutoUpdate.ways(saved: nil, hosts: [nil, ""]).isEmpty)
    }

    // MARK: A TV coming on (the half-minute look)

    func testEachSSHPortIsKnockedAtOnce() {
        let ways = WebOSAutoUpdate.ways(saved: WebOSSSH(host: "10.0.0.9", mode: .root), hosts: ["10.0.0.9", "10.0.0.12"])
        XCTAssertEqual(WebOSAutoUpdate.knocks(ways).map { "\($0.host):\($0.port)" },
                       ["10.0.0.9:22", "10.0.0.9:9922", "10.0.0.12:22", "10.0.0.12:9922"])
        // The same address saved twice over (another key) is one knock; a way with no address is none.
        let twice = [WebOSSSH(host: "10.0.0.9", mode: .root, keyPath: "a"), WebOSSSH(host: "10.0.0.9", mode: .root, keyPath: "b"), WebOSSSH(host: "")]
        XCTAssertEqual(WebOSAutoUpdate.knocks(twice), [WebOSAutoUpdate.Knock(host: "10.0.0.9", port: 22)])
        XCTAssertTrue(WebOSAutoUpdate.knocks([]).isEmpty)
    }

    func testATVFoundOnThatWasntBeforeHasJustComeOn() {
        // The first look: everything that's on has "come on" (nothing was remembered).
        var seen = WebOSAutoUpdate.cameOn(["lg"], remembered: [:])
        XCTAssertEqual(seen.came, ["lg"])
        XCTAssertEqual(seen.remembered, ["lg": 0])
        // Still on: nothing new, look after look.
        seen = WebOSAutoUpdate.cameOn(["lg"], remembered: seen.remembered)
        XCTAssertTrue(seen.came.isEmpty)
        XCTAssertEqual(seen.remembered, ["lg": 0])
        // A second TV comes on beside it.
        seen = WebOSAutoUpdate.cameOn(["lg", "den"], remembered: seen.remembered)
        XCTAssertEqual(seen.came, ["den"])
    }

    func testOneMissedKnockIsntSwitchedOffAndOn() {
        var seen = WebOSAutoUpdate.cameOn(["lg"], remembered: [:])
        // Two looks miss it (its Wi‑Fi lost the knocks), then it answers: not a TV coming on.
        seen = WebOSAutoUpdate.cameOn([], remembered: seen.remembered)
        XCTAssertEqual(seen.remembered, ["lg": 1])
        seen = WebOSAutoUpdate.cameOn([], remembered: seen.remembered)
        XCTAssertEqual(seen.remembered, ["lg": 2])
        seen = WebOSAutoUpdate.cameOn(["lg"], remembered: seen.remembered)
        XCTAssertTrue(seen.came.isEmpty)
        XCTAssertEqual(seen.remembered, ["lg": 0])
    }

    func testThreeMissesInARowAndItsOffSoItsNextAnswerIsItComingOn() {
        var seen = WebOSAutoUpdate.cameOn(["lg"], remembered: [:])
        for _ in 0..<3 { seen = WebOSAutoUpdate.cameOn([], remembered: seen.remembered) }
        XCTAssertTrue(seen.remembered.isEmpty)
        seen = WebOSAutoUpdate.cameOn(["lg"], remembered: seen.remembered)
        XCTAssertEqual(seen.came, ["lg"])
    }

    func testTheMacStudioSeesToATVJustOnAtOnceAndAnyOtherMacTwoMinutesLater() {
        // Every Mac that could get into the TV put the waiting build on within the same half minute.
        XCTAssertEqual(WebOSAutoUpdate.justOnWait(hub: true), 0)
        XCTAssertEqual(WebOSAutoUpdate.justOnWait(hub: false), 120)
    }
}
