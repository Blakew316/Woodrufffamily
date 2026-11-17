import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What a TV says of its own screen (`GET /api/appletv`), for the Apple TV asking which TV it's plugged into: whether
/// the screen is on one of the TV's inputs right now ([input]), and whether that input is named for an Apple TV
/// ([appleTv]). Each is nil where the TV can't tell.
public struct AppleTvScreenReport: Decodable, Equatable, Sendable {
    public var input: Bool?
    public var appleTv: Bool?

    public init(input: Bool? = nil, appleTv: Bool? = nil) {
        self.input = input
        self.appleTv = appleTv
    }

    /// The TV to put first and focus when the Apple TV asks which TV it's plugged into, of [ids] (in the list's order)
    /// by what each said ([reports], by id; a TV that couldn't tell isn't in it): the first whose screen is on the
    /// input named for an Apple TV, else the only one whose screen is on any of its inputs. Nil when neither: no TV is
    /// put forward (two TVs on an input could be showing either Apple TV).
    public static func likeliest(of ids: [String], _ reports: [String: AppleTvScreenReport]) -> String? {
        // (Not one that says its screen isn't on an input at all.)
        if let named = ids.first(where: { reports[$0]?.appleTv == true && reports[$0]?.input != false }) { return named }
        let onInput = ids.filter { reports[$0]?.input == true }
        return onInput.count == 1 ? onInput[0] : nil
    }

    /// [ids] in the order the question lists them: the likeliest first (`likeliest`), the rest as they were.
    public static func ordered(_ ids: [String], _ reports: [String: AppleTvScreenReport]) -> [String] {
        guard let first = likeliest(of: ids, reports) else { return ids }
        return [first] + ids.filter { $0 != first }
    }
}

/// Woodruff on an Apple TV telling the TV it's plugged into that it's on the Apple TV's screen, and asking that TV what
/// its own screen shows. Straight to a TV paired here; to a TV only linked to one, through that hub
/// (`/api/tvs/appletv`, which the hub passes on with its link key). A TV or hub from before either answers 404 (or
/// turns a link key down): nothing is told, and nothing is known.
public extension TVClient {
    /// Woodruff is on the screen of the Apple TV [from] (its own lasting id), called [name], for the next [seconds];
    /// [on] false: not any more. The TV keeps each Apple TV's newest word apart from the other's, so one's "off" never
    /// ends another's "on". The TV's own Woodruff then leaves the cameras' alerts to the Apple TV's pill instead of
    /// drawing its own card over it.
    func appleTvSays(_ on: Bool, for seconds: Int = 25, from: String, name: String) async throws {
        var word: [String: Any?] = on ? ["on": true, "for": seconds, "from": from, "name": name] : ["on": false, "from": from]
        if isDirect {
            try await t.post("/api/appletv", word, timeout: 4)
        } else {
            // (The hub gives the linked TV about 4 s.)
            word["id"] = routeID
            try await t.post("/api/tvs/appletv", word, timeout: 8)
        }
    }

    /// What the TV says its screen shows now (`AppleTvScreenReport`).
    func appleTvScreen() async throws -> AppleTvScreenReport {
        if isDirect { return try await t.get("/api/appletv", timeout: 4) }
        return try await t.get("/api/tvs/appletv", ["id": routeID], timeout: 8)
    }
}
