import SwiftUI
import UserNotifications
import WoodruffKit

/// The top of Settings, only when something isn't working on this device: each sign-in or connection that's failing,
/// a TV that turned this device's pairing down, and (on a Mac) an update or TestFlight upload that went wrong, each
/// with what it says and where to fix it. Nothing shows when all is well.
struct NeedsAttentionSection: View {
    @Environment(Fleet.self) private var fleet
    let hub: HubSettings
    /// Its name above the rows (not on a page that already has it as its title: iPad Settings in two columns).
    var titled = true

    struct Issue: Identifiable {
        var id: String
        var title: String
        var detail: String
        var inAccounts = false
    }

    private var issues: [Issue] { Self.issues(fleet) }

    /// Everything not working on this device right now (none when all is well).
    @MainActor static func issues(_ fleet: Fleet) -> [Issue] {
        var out: [Issue] = []
        func add(_ id: String, _ title: String, _ detail: String?, accounts: Bool = true) {
            guard let d = detail?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return }
            out.append(Issue(id: id, title: title, detail: d, inAccounts: accounts))
        }
        if SmartThings.shared.connected { add("st", "SmartThings", SmartThings.shared.error) }
        if NestCameras.shared.connected { add("nest", "Nest Cameras", NestCameras.shared.error) }
        if Cync.shared.connected { add("cync", "Cync Lights", Cync.shared.error) }
        if Dreo.shared.connected { add("dreo", "Dreo Fans", Dreo.shared.error) }
        if DecoWifi.shared.connected { add("deco", "Deco Wi‑Fi", DecoWifi.shared.error) }
        for tv in fleet.tvs where tv.link == "refused" {
            add("tv-\(tv.id)", tv.name, "Turned down this device’s link. Link it again with the code the TV shows.", accounts: false)
        }
        #if !os(tvOS)
        if NestCameras.shared.connected {
            // The system's own switches for Woodruff's alerts on this device (read as the app comes to the front).
            let alerts = NestAlerts.shared
            if alerts.person || alerts.motion || alerts.doorbell { add("notify", "Notifications", AlertPermission.shared.problem, accounts: false) }
            if alerts.onGooglesTopic {
                add("topic", "Camera Alerts", "The family listens on Google’s own topic, which Google stopped sending camera events to on 30 November 2026. "
                    + "Make a topic in your Google Cloud project and set it in the Device Access console.", accounts: false)
            }
        }
        #endif
        #if os(iOS)
        // The Mac Studio's pushes have stopped reaching this iPhone (not said while notifications are off here: no
        // push is noted then either, and the row above says that).
        if NestCameras.shared.connected, AlertPermission.shared.problem == nil {
            add("push-missing", "Camera Alerts", PushMissing.problem, accounts: false)
        }
        if !PushRelay.builtWithPush {
            add("build-push", "Camera Alerts", "This copy of Woodruff was built without push: alerts come only while it’s open. The next update puts it right.", accounts: false)
        } else if !(Bundle.main.builtInPlugInsURL.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("WoodruffNotifications.appex").path) } ?? false) {
            add("build-pictures", "Camera Alerts", "This copy of Woodruff was built without the alerts’ picture step: alerts come with a small picture only. The next update puts it right.", accounts: false)
        }
        #endif
        #if os(macOS)
        add("alerts", "Camera Alerts", AlertWatchdog.shared.problem, accounts: false)
        add("connections", "Network", NetworkExhaustion.problem, accounts: false)
        // The Mac that sends the family's alerts, when its last push to the iPhones didn't go (the push key turned down,
        // say): said on its Notifications page alone, the iPhones' alerts stopped with nothing else saying so.
        if PushRelay.shared.isSender { add("push", "Instant iPhone Alerts", PushRelay.shared.lastError, accounts: false) }
        let u = UpdaterStatus.shared
        if u.hasProblem { add("updates", "Updates", u.detail ?? u.summary, accounts: false) }
        if let tf = u.testFlight, tf.problem { add("testflight", "TestFlight", tf.detail ?? tf.value, accounts: false) }
        #endif
        return out
    }

    var body: some View {
        let list = issues
        if !list.isEmpty {
            Section {
                ForEach(list) { issue in
                    if issue.inAccounts {
                        #if os(tvOS)
                        // Apple TV has no Accounts page to open: it can't sign in (each sign-in comes to it from the
                        // family's iPhones and Macs), so the row says where it's put right. The remote can still land
                        // on it (a page of nothing else leaves it nowhere to be); a click does nothing.
                        Button {} label: {
                            VStack(alignment: .leading, spacing: 3) {
                                row(issue)
                                Text("Managed from the iPhone or Mac.").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        #else
                        PageLink("Accounts") { ConnectionsView(hub: hub) } label: { row(issue) }
                        #endif
                    } else {
                        row(issue)
                    }
                }
            } header: {
                if titled { Text("Needs Attention") }
            }
        }
    }

    private func row(_ issue: Issue) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(issue.title).foregroundStyle(Palette.attention)
            Text(issue.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(4)
        }
        .padding(.vertical, 2)
    }
}

#if !os(tvOS)
/// Whether this device can show Woodruff's alerts at all, as the system's own settings have it: read when the app
/// comes to the front. Nothing checked it, and a device with them switched off simply never showed a camera alert.
@Observable @MainActor
final class AlertPermission {
    static let shared = AlertPermission()
    /// Said in Needs Attention (on this device only: not in the Sunday note).
    private(set) var problem: String?

    func refresh() {
        Task {
            let s = await UNUserNotificationCenter.current().notificationSettings()
            var said: String?
            if s.authorizationStatus == .denied {
                said = "Notifications are off for Woodruff on this device, so no camera alert shows here. Turn them on in the system’s Settings, under Notifications."
            }
            #if os(iOS)
            if said == nil, s.authorizationStatus == .authorized {
                if s.alertSetting == .disabled, s.lockScreenSetting == .disabled, s.notificationCenterSetting == .disabled {
                    said = "Woodruff’s alerts are switched off everywhere on this device (Lock Screen, Notification Centre and Banners). Turn them on in Settings, under Notifications."
                } else if s.timeSensitiveSetting == .disabled {
                    said = "Time Sensitive Notifications are off for Woodruff, so camera alerts don’t come through a Focus. Turn them on in Settings, under Notifications."
                }
            }
            #endif
            if problem != said { problem = said }
        }
    }
}
#endif
