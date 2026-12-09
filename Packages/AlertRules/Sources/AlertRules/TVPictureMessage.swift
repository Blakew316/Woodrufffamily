import Foundation

/// What the family's Mac posts to a TV for a camera alert's card (POST /api/camera-picture; `TVCameraPicture.send`
/// in the apps builds its message here). The Google TVs and the LG read it by these names, and take one whose
/// `session` or `event` they don't find without a word: the card then simply never gets its picture. So the names
/// are tested against the one message all three repositories keep (`mac-camera-picture.json`).
public enum TVPictureMessage {
    /// [at] and [taken]: milliseconds since 1970. [event] and [session]: sent as empty text when there's none (a
    /// vehicle, which Google sends no event for). [picture]: the JPEG in base64. [taken] is left out when not known.
    public static func fields(camera: String, name: String, kind: String, event: String?, session: String?, at: Int64,
                              cropped: Bool, rank: Int, picture: String, taken: Int64?) -> [String: Any] {
        var fields: [String: Any] = [
            "camera": camera, "name": name, "kind": kind, "event": event ?? "", "session": session ?? "",
            "at": at, "cropped": cropped, "rank": rank, "picture": picture,
        ]
        if let taken { fields["taken"] = taken }
        return fields
    }
}
