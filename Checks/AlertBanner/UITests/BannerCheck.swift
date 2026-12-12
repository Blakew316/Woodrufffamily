import XCTest

/// What an iPhone's screen does with a camera alert's banner when the same alert comes again a moment later (the Mac
/// Studio's update of it with a better picture). Each scenario is `BannerHost`'s: the alert, its update a second and
/// a half after, and the screen read several times a second for which of the two is on a banner. Printed as
/// "CHECK banner …" lines, with one "result" line for each scenario.
final class BannerCheck: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() {
        continueAfterFailure = true
    }

    func test1_theAlertAlone() { XCTAssertGreaterThan(run("bg-alone").first, 0, "The alert's banner was never seen: the check itself didn't work.") }
    func test2_itsUpdateQuiet() { _ = run("bg-passive") }
    func test3_itsUpdateWithoutASound() { _ = run("bg-silent") }
    func test4_appOpenUpdateIntoTheList() { _ = run("fg-list") }
    func test5_appOpenUpdateAsABanner() { _ = run("fg-banner") }

    /// How long each alert was seen on a banner, in seconds.
    @discardableResult
    private func run(_ scenario: String) -> (first: Double, second: Double) {
        let app = XCUIApplication()
        app.launchArguments = ["-bannerScenario", scenario, "-bannerGap", "1.5"]
        app.launch()
        // Asked once, the first time the app opens.
        let allow = springboard.buttons["Allow"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        if scenario.hasPrefix("bg") { XCUIDevice.shared.press(.home) }
        let began = Date()
        var last = ""
        var looks = 0
        var spans: [String: (from: Double, to: Double)] = [:]
        while Date().timeIntervalSince(began) < 14 {
            let what = onBanner()
            let t = Date().timeIntervalSince(began)
            looks += 1
            if what != last {
                say("\(scenario), \(String(format: "%.1f", t)) s: \(what)")
                last = what
            }
            if what != "no banner" {
                let s = spans[what] ?? (t, t)
                spans[what] = (s.from, t)
            }
        }
        func length(_ what: String) -> Double { spans[what].map { max(0.1, $0.to - $0.from) } ?? 0 }
        let first = length("the alert on a banner"), second = length("its update on a banner")
        say("\(scenario) result: the alert on a banner \(String(format: "%.1f", first)) s, its update on a banner "
            + "\(String(format: "%.1f", second)) s (\(looks) looks)")
        app.terminate()
        return (first, second)
    }

    /// Which of the two is on the screen now. (The Home screen, or the app's own page, has neither word anywhere else.)
    private func onBanner() -> String {
        let all = springboard.debugDescription
        if all.contains("ALERTTWO") { return "its update on a banner" }
        if all.contains("ALERTONE") { return "the alert on a banner" }
        return "no banner"
    }

    private func say(_ line: String) {
        print("CHECK banner " + line)
        fflush(stdout)
    }
}
