import XCTest
import AlertRules

/// The router a Mac is behind, read from what macOS's `route` and `arp` print (`HomeNetwork`). The addresses are
/// made up.
final class HomeNetworkTests: XCTestCase {
    /// `/sbin/route -n get default` on the home Wi‑Fi.
    private let atHome = """
           route to: default
        destination: default
               mask: default
            gateway: 192.168.68.1
          interface: en0
              flags: <UP,GATEWAY,DONE,STATIC,PRCLONING,GLOBAL>
         recvpipe  sendpipe  ssthresh  rtt,msec    rttvar  hopcount      mtu     expire
               0         0         0         0         0         0      1500         0
        """

    /// The same with a VPN that has the way out: an interface where the router's address would be.
    private let onVPN = """
           route to: default
        destination: default
               mask: default
            gateway: link#22
          interface: utun3
              flags: <UP,DONE,CLONING,STATIC,GLOBAL>
         recvpipe  sendpipe  ssthresh  rtt,msec    rttvar  hopcount      mtu     expire
               0         0         0         0         0         0      1380         0
        """

    func testTheRoutersAddressIsReadFromTheGatewayLine() {
        XCTAssertEqual(HomeNetwork.gateway(route: atHome), "192.168.68.1")
        XCTAssertEqual(HomeNetwork.gateway(route: "gateway: 10.0.0.1\n"), "10.0.0.1")
        XCTAssertEqual(HomeNetwork.gateway(route: "    gateway: 172.20.10.1   \r\n  interface: en0\r\n"), "172.20.10.1")
    }

    func testAVPNThatHasTheWayOutNamesNoRouter() {
        XCTAssertNil(HomeNetwork.gateway(route: onVPN))
        // Some name no gateway at all.
        XCTAssertNil(HomeNetwork.gateway(route: "   route to: default\n  interface: utun3\n      flags: <UP,DONE,CLONING,STATIC>\n"))
    }

    func testOnlyAPlainIPv4AddressIsARoutersAddress() {
        // No network: route says so on its error output, and prints nothing.
        XCTAssertNil(HomeNetwork.gateway(route: ""))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: fe80::1%en0\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: router.lan\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: 192.168.68\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: 192.168.68.1.5\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: 192.168..1\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: 192.168.68.256\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway: 192.168.68.1a\n"))
        XCTAssertNil(HomeNetwork.gateway(route: "gateway:\n"))
    }

    func testTheHardwareAddressIsWrittenOneWay() {
        // macOS leaves a leading zero out of each part.
        XCTAssertEqual(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:15 on en0 ifscope [ethernet]\n"), "00:1c:b3:09:85:15")
        XCTAssertEqual(HomeNetwork.hardware(arp: "? (192.168.68.1) at 5c:a6:e6:4f:10:c2 on en0 ifscope [ethernet]\n"), "5c:a6:e6:4f:10:c2")
        XCTAssertEqual(HomeNetwork.hardware(arp: "? (10.0.0.1) at A4:2B:B0:C:D:EF on en1 ifscope permanent [ethernet]"), "a4:2b:b0:0c:0d:ef")
        // The same router, however it was printed, is the same text.
        XCTAssertEqual(HomeNetwork.hardware(arp: "? (192.168.68.1) at 00:1C:B3:09:85:15 on en0 ifscope [ethernet]"),
                       HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:15 on en0 ifscope [ethernet]"))
    }

    func testARouterMacOSDoesNotKnowHasNoHardwareAddress() {
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at (incomplete) on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "192.168.68.1 (192.168.68.1) -- no entry\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: ""))
        // Nobody's: all zeros, and the address everything on the network hears.
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:0:0:0:0:0 on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]\n"))
        // Not a hardware address.
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85 on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:15:7 on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:1g on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:150 on en0 ifscope [ethernet]\n"))
        XCTAssertNil(HomeNetwork.hardware(arp: "? (192.168.68.1) at"))
    }

    func testTheNewestRouterIsKeptFirstEachOnceThreeAtMost() {
        XCTAssertEqual(HomeNetwork.kept, 3)
        let a = "00:1c:b3:09:85:15", b = "5c:a6:e6:4f:10:c2", c = "a4:2b:b0:0c:0d:ef", d = "d8:47:32:01:9e:70"
        XCTAssertEqual(HomeNetwork.learned([], a), [a])
        XCTAssertEqual(HomeNetwork.learned([a], a), [a])
        XCTAssertEqual(HomeNetwork.learned([a], b), [b, a])
        XCTAssertEqual(HomeNetwork.learned([a, b], b), [b, a])
        // A fourth: the one seen longest ago goes.
        XCTAssertEqual(HomeNetwork.learned([a, b, c], d), [d, a, b])
        XCTAssertEqual(HomeNetwork.learned([a, b, c], c), [c, a, b])
    }

    func testAMacIsAtHomeBehindARouterItKnowsFromThere() {
        let a = "00:1c:b3:09:85:15", b = "5c:a6:e6:4f:10:c2"
        XCTAssertTrue(HomeNetwork.isHome([a], a))
        XCTAssertTrue(HomeNetwork.isHome([b, a], a))
        // Another router (a hotel's, a café's), none known yet, or one that can't be told (a VPN, no network).
        XCTAssertFalse(HomeNetwork.isHome([a], b))
        XCTAssertFalse(HomeNetwork.isHome([], a))
        XCTAssertFalse(HomeNetwork.isHome([a], nil))
        XCTAssertFalse(HomeNetwork.isHome([], nil))
    }

    func testWhatTheTwoCommandsPrintGivesTheRouterThisMacIsBehind() {
        // As the Mac app does it: the router's address from `route`, its hardware address from `arp` asked for that
        // address, and that against the routers kept from home.
        XCTAssertEqual(HomeNetwork.gateway(route: atHome), "192.168.68.1")
        let router = HomeNetwork.hardware(arp: "? (192.168.68.1) at 0:1c:b3:9:85:15 on en0 ifscope [ethernet]\n")
        XCTAssertTrue(HomeNetwork.isHome(HomeNetwork.learned([], "00:1c:b3:09:85:15"), router))
        XCTAssertFalse(HomeNetwork.isHome(["5c:a6:e6:4f:10:c2"], router))
    }
}
