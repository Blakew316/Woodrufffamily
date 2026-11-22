import Foundation
import WoodruffKit

/// The Mac Studio's camera share addresses this device should ask, best first. Its home address only while this device
/// is on the home network: on any other Wi‑Fi (a hotel's, a café's, a friend's) a request to that private address,
/// with the family's share key in it, went to whatever device has that address there. Its Tailscale address always
/// (that's the way in from away). What's left over is asked at once, so leaving the other out costs nothing.
enum CameraShareHosts {
    /// [all]: the addresses as kept (`CameraShareKey.hostsKey`, comma-separated), when they're at hand already.
    static func usable(_ all: String? = nil) -> [String] {
        let hosts = (all ?? UserDefaults.standard.string(forKey: CameraShareKey.hostsKey) ?? "")
            .split(separator: ",").map(String.init).filter { !$0.isEmpty }
        let mine = Set(LANScan.recentPrefixes().flatMap(network))
        var home: [String] = [], away: [String] = []
        for h in hosts {
            if isPrivate(h) {
                if let p = prefix(h), mine.contains(p) { home.append(h) }
            } else {
                away.append(h)
            }
        }
        return home + away
    }

    /// An address of a private network (10/8, 172.16/12, 192.168/16): one that means a different machine on every
    /// other network.
    static func isPrivate(_ host: String) -> Bool {
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        return parts[0] == 172 && (16...31).contains(parts[1])
    }

    /// "a.b.c." of an IPv4 address.
    private static func prefix(_ host: String) -> String? {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return nil }
        return parts.prefix(3).joined(separator: ".") + "."
    }

    /// The "a.b.c." prefixes of the network [p] is part of: a Deco's is 192.168.68.0–71.255 (as `Fleet.atHome` and
    /// `LANScan` count it), and its router gives out addresses in all four parts.
    private static func network(_ p: String) -> [String] {
        let parts = p.split(separator: ".")
        guard parts.count == 3, parts[0] == "192", parts[1] == "168", let third = Int(parts[2]), (68...71).contains(third) else { return [p] }
        return (68...71).map { "192.168.\($0)." }
    }
}
