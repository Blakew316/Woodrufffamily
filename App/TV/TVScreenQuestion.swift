import SwiftUI
import UIKit
import WoodruffKit

/// The TV this Apple TV is plugged into (Settings → Watch → This Apple TV's Screen, `TVHandOff.screenKey`), which is
/// told while Woodruff is on screen here (`TVAlerts.tellScreen`) and then keeps its own alerts off Woodruff's.
@MainActor
enum TVScreen {
    /// The way to TV [id]: straight to it when it's paired here, else through the hub it's linked to (which passes the
    /// word on). Never the hub itself in its place: it's that TV's own alerts that wait. Nil when no way is known (yet).
    static func client(_ id: String) -> TVClient? {
        let fleet = Fleet.shared
        if let hub = fleet.hubs.first(where: { $0.id == id }) { return TVClient(hub: hub, routeID: "this") }
        guard let tv = fleet.tv(id), !tv.isUnpaired, let c = fleet.client(for: tv), !c.isDirect else { return nil }
        return c
    }
}

/// Which TV this Apple TV is plugged into, asked on an Apple TV where it isn't chosen yet: with the family's TVs, None
/// of These, and Not Now. Nothing is guessed (the family has two Apple TVs, one on a computer monitor, and every Apple
/// TV gives a TV the same name), but the TV most likely to be it is put first, where the remote starts: one whose
/// screen is on its input named for an Apple TV right now, else the only one on any input (`AppleTvScreenReport`).
///
/// A TV, or None of These, is the answer for good. Not Now (Menu does the same: a reflex press must not answer it)
/// chooses nothing, and it's asked again the next time the app opens, until Not Now has been said three times.
///
/// Asked only on Woodruff's own screens (never over a film, a camera, a sheet or another question), once the TVs have
/// answered, and only on an Apple TV paired with a TV; never in Demo. The answer, the Not Nows and a choice made in
/// Settings are kept on this Apple TV alone, and Settings → Watch → This Apple TV's Screen changes the choice later.
@MainActor
@Observable
final class TVScreenQuestion {
    static let shared = TVScreenQuestion()
    /// The question has been answered here, or This Apple TV's Screen chosen in Settings. Each Apple TV keeps its own:
    /// it isn't one of the settings the family's devices share.
    static let askedKey = "watch.screenAsked"
    /// How many times Not Now has been said here (kept on each Apple TV, not shared), and after how many it isn't asked
    /// any more.
    static let notNowKey = "watch.screenNotNow"
    static let notNowMost = 3

    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
    }

    /// The TVs offered, the likeliest first.
    private(set) var choices: [Choice] = []
    /// The question is on screen.
    private(set) var showing = false
    /// Not Now (or put away without an answer): not asked again until the app next opens.
    @ObservationIgnored private(set) var putOff = false
    @ObservationIgnored private var looking: Task<Void, Never>?

    /// Still to be asked on this Apple TV.
    static var due: Bool {
        let kept = UserDefaults.standard
        return !Demo.isOn && !TVHandOff.chosen && !kept.bool(forKey: askedKey) && kept.integer(forKey: notNowKey) < notNowMost
    }

    /// Waits for a quiet moment to ask, when it's still to be asked: as the app opens, and whenever it's back on
    /// screen (not after Not Now until the app next opens).
    func start(_ fleet: Fleet) {
        guard Self.due, !putOff, looking == nil, !showing else { return }
        looking = Task {
            // Not while the app is still coming up.
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            while !Task.isCancelled, Self.due, !self.putOff, !self.showing {
                if Self.quiet(fleet) {
                    let offered = await self.offer(fleet)
                    // Still nothing over the app once the TVs have said (a few seconds at most), and still not chosen.
                    if !offered.isEmpty, Self.due, Self.quiet(fleet) {
                        self.choices = offered
                        self.showing = true
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
            self.looking = nil
        }
    }

    /// The answer, for good: the TV this Apple TV is plugged into ([id]), or none of the family's.
    func answer(_ id: String?) {
        if let id { UserDefaults.standard.set(id, forKey: TVHandOff.screenKey) }
        UserDefaults.standard.set(true, forKey: Self.askedKey)
        showing = false
    }

    /// Not Now (and Menu): nothing chosen, asked again the next time the app opens, and not after the third time.
    func notNow() {
        let kept = UserDefaults.standard
        kept.set(kept.integer(forKey: Self.notNowKey) + 1, forKey: Self.notNowKey)
        putOff = true
        showing = false
    }

    /// The question went away (with whichever button, or none): nothing more is asked until the app next opens. Counts
    /// for nothing by itself: a button's own action says what it was.
    func dismissed() {
        putOff = true
        showing = false
    }

    /// The family's TVs as Settings lists them, the likeliest first by what each says of its own screen (`GET
    /// /api/appletv`, a few seconds at most; a TV from before says nothing).
    private func offer(_ fleet: Fleet) async -> [Choice] {
        let tvs = fleet.tvs.filter { !$0.isUnpaired }
        var ways: [(id: String, client: TVClient)] = []
        for tv in tvs {
            if let c = TVScreen.client(tv.id) { ways.append((id: tv.id, client: c)) }
        }
        let said = await withTaskGroup(of: (String, AppleTvScreenReport?).self, returning: [String: AppleTvScreenReport].self) { group in
            for way in ways {
                let id = way.id, client = way.client
                group.addTask { (id, try? await client.appleTvScreen()) }
            }
            var out: [String: AppleTvScreenReport] = [:]
            for await (id, report) in group {
                if let report { out[id] = report }
            }
            return out
        }
        let names = Dictionary(tvs.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return AppleTvScreenReport.ordered(tvs.map(\.id), said).map { Choice(id: $0, name: names[$0] ?? $0) }
    }

    /// Woodruff's own screens with nothing over them: the app in front (not under the screen saver), paired with a TV
    /// and its TVs heard from, and no film, camera, sheet or other question up.
    private static func quiet(_ fleet: Fleet) -> Bool {
        guard UIApplication.shared.applicationState == .active, !fleet.hubs.isEmpty, fleet.refreshedAt != nil,
              fleet.banner == nil, TVJoin.shared.asking == nil, !ThermostatUI.shared.open,
              !NativePlayer.shared.isOpen, CameraStreams.shared.requested == nil else { return false }
        for scene in UIApplication.shared.connectedScenes {
            guard let s = scene as? UIWindowScene else { continue }
            for w in s.windows where !w.isHidden && w.rootViewController?.presentedViewController != nil { return false }
        }
        return true
    }
}
