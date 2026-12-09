import XCTest
import AlertRules

/// The Mac's picture message to the TVs (`TVPictureMessage`) against the one message all three repositories keep:
/// `Fixtures/mac-camera-picture.json` is a copy of the Google TV app's (its master) and the LG's, which their own
/// tests read with the code that receives it. A name changed on the Mac alone fails here, before it ships.
final class TVPictureMessageTests: XCTestCase {
    private struct Sent: Decodable, Equatable {
        let camera, name, kind, event, session, picture: String
        let at: Int64
        let cropped: Bool
        let rank: Int
        let taken: Int64?
    }
    private struct Kept: Decodable {
        let alert: Sent
        let vehicle: Sent
    }

    private func kept() throws -> Data {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent("mac-camera-picture.json")
        return try Data(contentsOf: file)
    }

    func testTheMacBuildsBothMessagesUnderTheNamesTheTVsReadThemBy() throws {
        let data = try kept()
        let kept = try JSONDecoder().decode(Kept.self, from: data)
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for (shape, sent) in [("alert", kept.alert), ("vehicle", kept.vehicle)] {
            let names = Set(try XCTUnwrap(raw[shape] as? [String: Any], shape).keys)
            let fields = TVPictureMessage.fields(
                camera: sent.camera, name: sent.name, kind: sent.kind,
                event: sent.event.isEmpty ? nil : sent.event, session: sent.session.isEmpty ? nil : sent.session,
                at: sent.at, cropped: sent.cropped, rank: sent.rank, picture: sent.picture, taken: sent.taken)
            XCTAssertEqual(Set(fields.keys), names, shape)
            // As it goes out (the call the app makes), read back.
            let body = try JSONSerialization.data(withJSONObject: fields)
            XCTAssertEqual(try JSONDecoder().decode(Sent.self, from: body), sent, shape)
        }
    }

    func testTheTwoMessagesAreAnAlertsAndAVehicles() throws {
        let kept = try JSONDecoder().decode(Kept.self, from: try kept())
        // An alert: its event and its visit, and when its picture was taken.
        XCTAssertFalse(kept.alert.event.isEmpty)
        XCTAssertFalse(kept.alert.session.isEmpty)
        XCTAssertNotNil(kept.alert.taken)
        // A vehicle (Google sends no event for one): both as empty text, not left out, and no time of its own.
        XCTAssertEqual([kept.vehicle.kind, kept.vehicle.event, kept.vehicle.session], ["vehicle", "", ""])
        XCTAssertNil(kept.vehicle.taken)
        let vehicle = TVPictureMessage.fields(camera: "c", name: "n", kind: "vehicle", event: nil, session: nil, at: 1,
                                              cropped: false, rank: 0, picture: "", taken: nil)
        XCTAssertEqual(vehicle["event"] as? String, "")
        XCTAssertEqual(vehicle["session"] as? String, "")
        XCTAssertNil(vehicle["taken"])
    }
}
