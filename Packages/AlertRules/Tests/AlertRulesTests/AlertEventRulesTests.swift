import XCTest
import AlertRules

/// What the Apple apps decide about a camera event Google sends (`AlertEventRules`), with the event names Google
/// sends them under.
final class AlertEventRulesTests: XCTestCase {
    private let chime = "sdm.devices.events.DoorbellChime.Chime"
    private let person = "sdm.devices.events.CameraPerson.Person"
    private let motion = "sdm.devices.events.CameraMotion.Motion"
    private let clip = "sdm.devices.events.CameraClipPreview.ClipPreview"
    private let sound = "sdm.devices.events.CameraSound.Sound"

    private func key(_ type: String, _ session: String, _ event: String? = nil) -> String {
        AlertEventRules.key(type: type, session: session, eventID: event)
    }

    func testAnEventAQuarterOfAnHourOldIsShownAndOneASecondOlderIsNot() {
        XCTAssertFalse(AlertEventRules.isOld(late: 0))
        XCTAssertFalse(AlertEventRules.isOld(late: 900))
        XCTAssertTrue(AlertEventRules.isOld(late: 901))
        // Google's clock a little behind what its last answer told: an event "from the future" is not old.
        XCTAssertFalse(AlertEventRules.isOld(late: -5))
    }

    func testAnEventOverAMinuteOldIsCaughtUpWithQuietly() {
        XCTAssertFalse(AlertEventRules.caughtUpLater(age: 3))
        XCTAssertFalse(AlertEventRules.caughtUpLater(age: 60))
        XCTAssertTrue(AlertEventRules.caughtUpLater(age: 60.5))
        // Google gave no time: it isn't taken for late.
        XCTAssertFalse(AlertEventRules.caughtUpLater(age: nil))
    }

    func testTheRingIsGoneThroughFirstThenAPersonThenMotionThenTheRest() {
        let order = [clip, motion, sound, person, chime].sorted { AlertEventRules.rank($0) < AlertEventRules.rank($1) }
        XCTAssertEqual(Array(order.prefix(3)), [chime, person, motion])
        XCTAssertEqual(Set(order.suffix(2)), [clip, sound])
        XCTAssertTrue(AlertEventRules.isRing(chime))
        XCTAssertFalse(AlertEventRules.isRing(person))
    }

    func testASecondPressInOneVisitIsItsOwnAlertAndGooglesRepeatOfAPressIsNot() {
        let first = key(chime, "visit", "press-1")
        XCTAssertEqual(first, "sdm.devices.events.DoorbellChime.Chime|visit|press-1")
        // Google's later message about the same press.
        XCTAssertEqual(first, key(chime, "visit", "press-1"))
        // A second press in the same visit.
        XCTAssertNotEqual(first, key(chime, "visit", "press-2"))
        // A ring whose id Google left out, or sent empty, goes by its visit.
        XCTAssertEqual(key(chime, "visit"), "sdm.devices.events.DoorbellChime.Chime|visit")
        XCTAssertEqual(key(chime, "visit", ""), key(chime, "visit"))
    }

    func testAPersonOrMotionIsOneAlertAVisitWhateverGooglesIdForIt() {
        XCTAssertEqual(key(person, "visit", "e-1"), "sdm.devices.events.CameraPerson.Person|visit")
        XCTAssertEqual(key(person, "visit", "e-1"), key(person, "visit", "e-2"))
        XCTAssertNotEqual(key(person, "visit"), key(motion, "visit"))
        XCTAssertNotEqual(key(person, "visit-a"), key(person, "visit-b"))
    }

    func testTheVisitIsTheEventsSessionThenTheMessagesEventThenGooglesIdOfTheMessage() {
        XCTAssertEqual(AlertEventRules.session(eventSession: "s", messageEvent: "e", messageID: "m"), "s")
        XCTAssertEqual(AlertEventRules.session(eventSession: nil, messageEvent: "e", messageID: "m"), "e")
        XCTAssertEqual(AlertEventRules.session(eventSession: nil, messageEvent: nil, messageID: "m"), "m")
        XCTAssertNil(AlertEventRules.session(eventSession: nil, messageEvent: nil, messageID: nil))
    }

    func testTheDoorbellPressedTwiceAtOnceIsOneRing() {
        let said = Date(timeIntervalSince1970: 1_796_800_000)
        XCTAssertFalse(AlertEventRules.pressedAgain(said, after: nil))
        XCTAssertTrue(AlertEventRules.pressedAgain(said.addingTimeInterval(7.9), after: said))
        XCTAssertFalse(AlertEventRules.pressedAgain(said.addingTimeInterval(8), after: said))
        XCTAssertFalse(AlertEventRules.pressedAgain(said.addingTimeInterval(30), after: said))
        // Google's messages aren't in order: the earlier of two quick presses can come second.
        XCTAssertTrue(AlertEventRules.pressedAgain(said.addingTimeInterval(-3), after: said))
    }

    func testAnOlderOnlineOrOfflineMessageThatComesLaterChangesNothing() {
        let last = Date(timeIntervalSince1970: 1_796_800_000)
        XCTAssertTrue(AlertEventRules.newerConnectivity(last, than: nil))
        XCTAssertTrue(AlertEventRules.newerConnectivity(last.addingTimeInterval(1), than: last))
        XCTAssertTrue(AlertEventRules.newerConnectivity(last, than: last))
        XCTAssertFalse(AlertEventRules.newerConnectivity(last.addingTimeInterval(-1), than: last))
    }

    func testWhatIsStillSaidInAVisitAlreadyAlertedFor() {
        // A ring always is, after a person or motion alert and after an earlier ring.
        XCTAssertTrue(AlertEventRules.tells(type: chime, was: "Person seen", pressedAgain: false))
        XCTAssertTrue(AlertEventRules.tells(type: chime, was: "Motion seen", pressedAgain: false))
        XCTAssertTrue(AlertEventRules.tells(type: chime, was: "Someone’s at the door", pressedAgain: false))
        // Unless it's the doorbell pressed twice at once.
        XCTAssertFalse(AlertEventRules.tells(type: chime, was: "Someone’s at the door", pressedAgain: true))
        // A person after a motion alert is said; after the ring, or after a person, it isn't.
        XCTAssertTrue(AlertEventRules.tells(type: person, was: "Motion seen", pressedAgain: false))
        XCTAssertFalse(AlertEventRules.tells(type: person, was: "Someone’s at the door", pressedAgain: false))
        XCTAssertFalse(AlertEventRules.tells(type: person, was: "Person seen", pressedAgain: false))
        // Motion never is.
        XCTAssertFalse(AlertEventRules.tells(type: motion, was: "Person seen", pressedAgain: false))
        XCTAssertFalse(AlertEventRules.tells(type: motion, was: "Motion seen", pressedAgain: false))
    }
}
