import Foundation
import ActivityKit

/// The doorbell ringing, as a Live Activity on the Lock Screen and in the Dynamic Island for a minute: the ring's
/// picture and Open. Started by the Mac's push (the iPhone app needn't be running), ended by the iPhone a
/// minute in (`DoorbellActivitySync`: in the background, iOS may give Woodruff only half of that, and it then leaves
/// the Dynamic Island early, the Lock Screen still at the minute). Shared by the app and the widgets extension.
struct DoorbellAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When it rang.
        var at: Date
        /// The Mac's small picture of the ring (base64 JPEG or HEIC, as in its alert), when its push had room for it.
        var thumb: String? = nil
        /// Counted up by the app each time it has the activity drawn again with a better kept picture (the same state
        /// twice isn't drawn again).
        var rev: Int? = nil
    }
    var camera: String
    var name: String
    /// The ring's alert (its event's short id), so a tap on the activity replays the ring. Optional: a push that starts
    /// one without it (a Mac from before) still starts it.
    var key: String? = nil
}
