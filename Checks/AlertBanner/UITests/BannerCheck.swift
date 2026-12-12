import XCTest

/// What an iPhone's screen does with a camera alert when the same alert comes again a moment later (the Mac Studio's
/// update of it with a better picture). Each scenario is `BannerHost`'s: the alert (a red picture), its update a
/// second and a half after (a blue one), and the screen read several times a second for which of the two is on it.
/// Printed as "CHECK banner …" lines with the clock's time, so the pictures GitHub takes of the simulator's screen
/// meanwhile (the workflow's) can be laid beside them.
final class BannerCheck: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = true
    }

    func test1_theAlertAlone() { XCTAssertGreaterThan(run("bg-alone").first, 0, "The alert was never seen: the check itself didn't work.") }
    func test2_itsUpdateQuiet() { _ = run("bg-passive") }
    func test3_itsUpdateWithoutASound() { _ = run("bg-silent") }
    func test4_appOpenUpdateIntoTheList() { _ = run("fg-list") }
    func test5_appOpenUpdateAsABanner() { _ = run("fg-banner") }
    func test6_lockedUpdateQuiet() { _ = run("lock-passive") }
    func test7_lockedUpdateWithoutASound() { _ = run("lock-silent") }

    /// How long each was seen on the screen, in seconds.
    @discardableResult
    private func run(_ scenario: String) -> (first: Double, second: Double) {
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
        var last = ""
        var looks = 0
        var spans: [String: (from: Double, to: Double)] = [:]
        while Date().timeIntervalSince(began) < 16 {
            let what = onScreen()
            let t = Date().timeIntervalSince(began)
            looks += 1
            if what != last {
                say("\(scenario), \(String(format: "%.1f", t)) s: \(what)")
                last = what
            }
            if what != "neither" {
                let s = spans[what] ?? (t, t)
                spans[what] = (s.from, t)
            }
        }
        func length(_ what: String) -> Double { spans[what].map { max(0.1, $0.to - $0.from) } ?? 0 }
        let first = length("the alert on screen"), second = length("its update on screen")
        say("\(scenario) result: the alert on screen \(String(format: "%.1f", first)) s, its update on screen "
            + "\(String(format: "%.1f", second)) s (\(looks) looks)")
        if locked {
            // Awake, then past the lock screen (no passcode).
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 1)
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 1)
        }
        app.terminate()
        return (first, second)
    }

    /// Which of the two is on the screen now. (The Home screen, the lock screen or the app's own page has neither
    /// word anywhere else.)
    private func onScreen() -> String {
        let all = springboard.debugDescription
        if all.contains("ALERTTWO") { return "its update on screen" }
        if all.contains("ALERTONE") { return "the alert on screen" }
        return "neither"
    }

    private func say(_ line: String) {
        print("CHECK banner " + line)
        fflush(stdout)
    }
}
