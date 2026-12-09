import Foundation

/// Whether a Mac is at home, told by the router it's behind.
///
/// A Mac sends the alerts in the Mac Studio's place only at home (`PushStandIn`), and it used to know it was there
/// only while one of the family's TVs answered it: with every TV off at night, no Mac stood in. So while a Mac hears
/// the Mac Studio on the Wi‑Fi (which only happens at home) it notes the hardware address of the router it's behind,
/// and behind that router again it's at home, TVs or not. The address is read from what two of macOS's own commands
/// print; the Mac app runs them, and these read their answers.
public enum HomeNetwork {
    /// How many routers a Mac keeps (the home's router replaced, or a second way out).
    public static let kept = 3

    /// The router's address, out of what `/sbin/route -n get default` prints (its "gateway:" line). Nil when there's
    /// none, or it isn't a plain IPv4 address: a VPN that has the way out names an interface there ("link#22").
    public static func gateway(route: String) -> String? {
        let digits: ClosedRange<Character> = "0"..."9"
        for line in route.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "gateway" else { continue }
            let address = parts[1].trimmingCharacters(in: .whitespaces)
            let numbers = address.split(separator: ".", omittingEmptySubsequences: false)
            guard numbers.count == 4 else { return nil }
            for n in numbers {
                guard (1...3).contains(n.count), n.allSatisfy({ digits.contains($0) }), let value = Int(n), value <= 255 else {
                    return nil
                }
            }
            return address
        }
        return nil
    }

    /// The router's hardware address, out of what `/usr/sbin/arp -n <gateway>` prints
    /// ("? (192.168.68.1) at 0:1c:b3:9:85:15 on en0 ifscope [ethernet]"), written one way: small letters, two digits
    /// a part ("00:1c:b3:09:85:15"; macOS leaves a leading zero out). Nil when macOS doesn't know it ("(incomplete)",
    /// "no entry"), or it's nobody's (all zeros, or all ff).
    public static func hardware(arp: String) -> String? {
        for line in arp.split(whereSeparator: \.isNewline) {
            let words = line.split(separator: " ")
            guard let at = words.firstIndex(of: "at"), at + 1 < words.count else { continue }
            let parts = words[at + 1].split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 6,
                  parts.allSatisfy({ p in (1...2).contains(p.count) && p.allSatisfy { $0.isASCII && $0.isHexDigit } }) else { continue }
            let written = parts.map { ($0.count == 1 ? "0" : "") + $0.lowercased() }.joined(separator: ":")
            guard written != "00:00:00:00:00:00", written != "ff:ff:ff:ff:ff:ff" else { continue }
            return written
        }
        return nil
    }

    /// The routers known from home with [router] just seen there: the newest first, each once, `kept` at most.
    public static func learned(_ known: [String], _ router: String) -> [String] {
        Array(([router] + known.filter { $0 != router }).prefix(kept))
    }

    /// Whether [router], the one this Mac is behind now, is one known from home. Not when it can't be told (nil).
    public static func isHome(_ known: [String], _ router: String?) -> Bool {
        guard let router else { return false }
        return known.contains(router)
    }
}
