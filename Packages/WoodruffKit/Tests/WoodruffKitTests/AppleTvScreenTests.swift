import XCTest
@testable import WoodruffKit

/// The Apple TV asking which TV it's plugged into: what each TV says of its own screen (`GET /api/appletv`), and which
/// TV the question puts first.
final class AppleTvScreenTests: XCTestCase {
    private func report(_ json: String) throws -> AppleTvScreenReport {
        try JSONDecoder().decode(AppleTvScreenReport.self, from: Data(json.utf8))
    }

    func testReportDecodes() throws {
        XCTAssertEqual(try report(#"{"input": true, "appleTv": false}"#), AppleTvScreenReport(input: true, appleTv: false))
        // Can't tell: null, or not said at all.
        XCTAssertEqual(try report(#"{"input": null, "appleTv": null}"#), AppleTvScreenReport())
        XCTAssertEqual(try report(#"{"ok": true}"#), AppleTvScreenReport())
    }

    func testTheTVOnTheAppleTVsInputGoesFirst() {
        let ids = ["den", "living", "master"]
        let said = ["den": AppleTvScreenReport(input: true, appleTv: false),
                    "master": AppleTvScreenReport(input: true, appleTv: true)]
        XCTAssertEqual(AppleTvScreenReport.likeliest(of: ids, said), "master")
        XCTAssertEqual(AppleTvScreenReport.ordered(ids, said), ["master", "den", "living"])
    }

    func testElseTheOnlyTVOnAnInput() {
        let ids = ["den", "living", "master"]
        let one = ["living": AppleTvScreenReport(input: true, appleTv: nil), "den": AppleTvScreenReport(input: false, appleTv: false)]
        XCTAssertEqual(AppleTvScreenReport.likeliest(of: ids, one), "living")
        XCTAssertEqual(AppleTvScreenReport.ordered(ids, one), ["living", "den", "master"])
        // Two on an input: either could be showing this Apple TV, so neither goes first.
        let two = ["den": AppleTvScreenReport(input: true, appleTv: nil), "living": AppleTvScreenReport(input: true, appleTv: false)]
        XCTAssertNil(AppleTvScreenReport.likeliest(of: ids, two))
        XCTAssertEqual(AppleTvScreenReport.ordered(ids, two), ids)
    }

    func testNothingKnownLeavesTheListAsItIs() {
        let ids = ["den", "living"]
        XCTAssertNil(AppleTvScreenReport.likeliest(of: ids, [:]))
        XCTAssertEqual(AppleTvScreenReport.ordered(ids, [:]), ids)
        // A TV that names the Apple TV's input while saying its screen isn't on an input at all isn't put first.
        XCTAssertNil(AppleTvScreenReport.likeliest(of: ids, ["den": AppleTvScreenReport(input: false, appleTv: true)]))
    }
}
