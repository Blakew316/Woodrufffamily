import Foundation

/// What the Apple apps decide about a camera event Google sends, one rule each: the apps' `NestAlerts.handle` calls
/// them as it goes through a message. They're here, on Foundation alone, so GitHub's quick check tests them before a
/// release ships: a slip in one is double alerts, a second ring unsaid or alerts dropped on every Apple device.
public enum AlertEventRules {
    /// An event that reaches a device more than this many seconds after it happened is old news, and not shown.
    public static let oldAfter = 900

    /// Whether an event that reached this device [late] whole seconds after it happened is old news.
    public static func isOld(late: Int) -> Bool { late > oldAfter }

    /// On an iPhone, an iPad or an Apple TV: whether an event of [age] seconds was caught up with later (the device
    /// was closed or asleep when the Mac's push should have come), so it's shown quietly. One whose time Google
    /// didn't give isn't.
    public static func caughtUpLater(age: TimeInterval?) -> Bool { age.map { $0 > 60 } ?? false }

    /// The order a message's events are gone through in: the ring first, then a person, then motion, then the rest.
    /// One visit is one alert, and the most telling one.
    public static func rank(_ type: String) -> Int {
        type.hasSuffix(".Chime") ? 0 : type.hasSuffix(".Person") ? 1 : type.hasSuffix(".Motion") ? 2 : 3
    }

    /// Whether [type] is a press of the doorbell.
    public static func isRing(_ type: String) -> Bool { type.hasSuffix(".Chime") }

    /// The visit an event belongs to: the event's own session, else the message's event id, else Google's id of the
    /// message. Nil when it has none of them (the app then makes one up, so it's nobody else's).
    public static func session(eventSession: String?, messageEvent: String?, messageID: String?) -> String? {
        eventSession ?? messageEvent ?? messageID
    }

    /// The same event, however often Google sends it, is one key (and one notification). A press of the doorbell is
    /// its own event: a second press in the same visit has its own id, and so its own key and its own alert. Google's
    /// later messages about the same press carry the same id, and stay one alert.
    public static func key(type: String, session: String, eventID: String?) -> String {
        isRing(type) && !(eventID ?? "").isEmpty ? "\(type)|\(session)|\(eventID ?? "")" : "\(type)|\(session)"
    }

    /// How far apart two presses of a doorbell are to be two alerts.
    public static let ringsApart: TimeInterval = 8

    /// Whether a press at [at] is the doorbell pressed again within a few seconds of the ring said at [last] (one alert).
    public static func pressedAgain(_ at: Date, after last: Date?) -> Bool {
        guard let last else { return false }
        return abs(at.timeIntervalSince(last)) < ringsApart
    }

    /// Whether a camera's online or offline message from [at] is newer than the last one applied ([last]): Google
    /// doesn't keep them in order, and an older one that comes later changes nothing.
    public static func newerConnectivity(_ at: Date, than last: Date?) -> Bool {
        guard let last else { return true }
        return at >= last
    }

    /// Whether another event of a visit already alerted for (with the title [was]) is still said. A ring always is
    /// (someone's at the door now), unless it's the doorbell pressed again at once ([pressedAgain]). A person after a
    /// motion alert is (with Motion on, the visit's person was never said). Nothing else is: a person after the ring,
    /// motion after a person.
    public static func tells(type: String, was: String, pressedAgain: Bool) -> Bool {
        isRing(type) ? !pressedAgain
            : type.hasSuffix(".Person") && was.range(of: "motion", options: .caseInsensitive) != nil
    }
}
