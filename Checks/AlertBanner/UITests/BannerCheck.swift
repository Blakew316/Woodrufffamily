import XCTest

/// What an iPhone's screen does with a camera alert when the same alert comes again a moment later (the Mac Studio's
/// update of it with a better picture). Each scenario is `BannerHost`'s: the alert (a red picture) and its update a
/// second and a half after (a blue one). The check only sets each one going and says when, by the clock ("CHECK
/// banner …" lines): what the screen did is in the pictures GitHub takes of the simulator's screen meanwhile (the
/// workflow's), each named for the clock's time.
final class BannerCheck: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = true
    }

    /// First, and the one the others are read against: the app open, one alert, nothing after it.
    func test0_appOpenTheAlertAlone() { run("fg-alone") }
    func test1_theAlertAlone() { run("bg-alone") }
    func test2_itsUpdateQuiet() { run("bg-passive") }
    func test3_itsUpdateWithoutASound() { run("bg-silent") }
    func test4_appOpenUpdateIntoTheList() { run("fg-list") }
    func test5_appOpenUpdateAsABanner() { run("fg-banner") }
    func test6_lockedUpdateQuiet() { run("lock-passive") }
    func test7_lockedUpdateWithoutASound() { run("lock-silent") }

    private func run(_ scenario: String) {
        let app = XCUIApplication()
        app.launchArguments = ["-bannerScenario", scenario, "-bannerGap", "1.5"]
        app.launch()
        // Asked once, the first time the app opens.
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        let locked = scenario.hasPrefix("lock")
        if locked {
            XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        } else if scenario.hasPrefix("bg") {
            XCUIDevice.shared.press(.home)
        }
        let began = Date()
        say("\(scenario) began at \(String(format: "%.2f", began.timeIntervalSince1970))")
        // Nothing is asked of the screen meanwhile: reading it several times a second kept the simulator so busy that
        // the alerts came ten seconds late and GitHub's pictures of the screen came one in ten seconds.
        Thread.sleep(forTimeInterval: 14)
        say("\(scenario) ended at \(String(format: "%.2f", Date().timeIntervalSince1970))")
        if locked {
            // Awake, then past the lock screen (no passcode).
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 1)
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 1)
        }
        app.terminate()
    }

    private func say(_ line: String) {
        print("CHECK banner " + line)
        fflush(stdout)
    }
}
