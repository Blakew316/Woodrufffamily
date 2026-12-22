import SwiftUI
import AuthenticationServices
import WoodruffKit

/// The hub's settings, loaded once and shared by the Settings pages. One for the whole app (`shared`): Settings opened
/// again (a click in the Mac's sidebar makes it afresh) shows what was read last time at once, and reads them again
/// behind it.
@Observable @MainActor final class HubSettings {
    static let shared = HubSettings()

    var s: TVSettings?
    /// A read is under way. Not observed: no page shows it, and it changes with every read (every 20 seconds).
    @ObservationIgnored var loading = false
    /// Why the settings couldn't be read (the pages say so, with Try Again, instead of loading forever).
    var error: String?
    /// How many pages showing them are open, and the one loop that reads them again while any is (`follow`).
    @ObservationIgnored private var followers = 0
    @ObservationIgnored private var following: Task<Void, Never>?

    func load(_ c: TVClient?) async {
        guard let c else { error = TVError.notPaired.localizedDescription; return }
        loading = true
        defer { loading = false }
        do {
            let read = try await c.settings()
            // Only what changed: they're read every 20 seconds, and every page showing them would redraw each time.
            if read != s { s = read }
            if error != nil { error = nil }
        } catch {
            // What was read before stays (a TV that blinked off for a moment doesn't empty every page).
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    /// For a page that shows them: reads them unless they're read already. A read the page it was opened from had
    /// under way stops as that page goes behind this one, so this waits for that read to end first, then reads them
    /// itself if it ended without them (instead of leaving the page empty until the next read, 20 seconds later).
    func loadIfNeeded(_ fleet: Fleet) async {
        while loading {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
        }
        if s == nil { await load(fleet.hubClient()) }
    }

    /// A save the TV answered with its new settings; nothing is changed when it didn't answer.
    func save(_ work: (TVClient) async throws -> TVSettings, on c: TVClient?) async throws {
        guard let c else { throw TVError.notPaired }
        let saved = try await work(c)
        if saved != s { s = saved }
        if error != nil { error = nil }
    }

    /// For a page that shows them, for as long as it's open: they're read again every 20 seconds while any such page
    /// is (another of the family's iPhones or Macs may have saved a key or signed a TV in meanwhile, and that shows
    /// without leaving the page). One loop however many pages are open, kept going from page to page.
    func follow(_ fleet: Fleet) async {
        followers += 1
        if following == nil {
            following = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard let self, !Task.isCancelled else { return }
                    if !self.loading { await self.load(fleet.hubClient()) }
                }
            }
        }
        // Until the page goes (its task is cancelled then).
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 60_000_000_000) }
        followers -= 1
        if followers == 0 {
            following?.cancel()
            following = nil
        }
    }
}

/// In place of a page's rows until the TVs' settings are read: a spinner while they're being read, or why they
/// couldn't be, with Try Again (never a spinner that spins forever).
struct HubSettingsPending: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings

    /// The TV not answering in time (an Apple TV away from home, say): said as the TVs being out of reach, not as a
    /// question about whether the TV is on.
    static func unreachable(_ error: String) -> Bool {
        error.contains("didn't answer in time") || error.contains("didn’t answer in time")
    }

    var body: some View {
        if let e = hub.error, !Self.unreachable(e) {
            Section {
                Text("Can’t Read the Settings").font(.headline)
                Text(e).font(.subheadline).foregroundStyle(.secondary)
                ActionButton(action: { await hub.load(fleet.hubClient()) }) { Text("Try Again") }
            }
        } else if hub.error != nil || !fleet.tvs.contains(where: { $0.online }) {
            // No TV answering (away from home, say): said plainly, not a spinner that never stops.
            Section {
                Text("The TVs can’t be reached from here").font(.headline)
                Text("Their sign-ins (Google Drive, Photos, Calendar, Nest) show here once a TV answers.").font(.subheadline).foregroundStyle(.secondary)
                ActionButton(action: { await hub.load(fleet.hubClient()) }) { Text("Try Again") }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity)
        }
    }
}

/// Settings in six rows, grouped as iOS Settings groups things: TVs (every TV, Notes, Send, Software Update), Smart
/// Home (speakers, lights, cameras, devices, the Wi‑Fi, scenes) and Watch; Notifications (every alert, the cameras'
/// in one page) and Accounts (every sign-in in one list); and General (Shortcuts, Sync Across Devices, the TV's last
/// crash, this build).
struct SettingsView: View {
    @Environment(Fleet.self) private var fleet
    /// The TVs' settings as last read (shown at once), read again as the page opens.
    private let hub = HubSettings.shared
    /// A page to open on: "tvs" or "tv" as the app was launched with, or "tv:" and a TV's id (`alertTV`).
    @State private var route: String? = {
        let r = UserDefaults.standard.string(forKey: "route")
        if r == "tvs" || r == "tv" { return r }
        #if os(iOS)
        // Settings first shown by a tapped TV alert starts on that TV's page.
        if let id = UserDefaults.standard.string(forKey: "settingsTV"), !id.isEmpty { return "tv:" + id }
        #endif
        return nil
    }()
    #if os(iOS)
    /// The TV whose alert was just tapped (`NotificationHandler`): its page opens, and this is emptied.
    @AppStorage("settingsTV") private var alertTV = ""
    #endif
    // Read through UserDefaults, so a switch turned on Notifications (or synced from another device) shows at once.
    @AppStorage("notifyFleet") private var notifyFleet = true
    // The same for the library chosen on Watch: back from that page, the row says the new one.
    @AppStorage("watch.source") private var watchSource = "tv"

    var body: some View {
        Form {
            // Anything not working on this device, with where to fix it (nothing when all is well).
            NeedsAttentionSection(hub: hub)
            Section {
                // Every TV, Software Update and one tap for all of them.
                PageLink("TVs") { TVsView() } label: { TVsSummaryRow() }
                // Speakers, lights, cameras, devices and the Wi‑Fi.
                PageLink("Smart Home") { SmartHomeSettingsView(hub: hub) } label: { SmartHomeSummaryRow() }
                // Where Watch's films and shows come from (the TV, or Google Drive, which works anywhere).
                PageLink("Watch") { WatchSettingsView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Watch", value: watchSource == "drive" && WatchSources.usesDrive ? "Google Drive" : "TV")
                }
            }

            Section {
                // Alert choices, Now Playing on the Lock Screen, the cameras' alerts (on the TVs and here), recent
                // messages, and (on the Macs) Instant iPhone Alerts' push key.
                PageLink("Notifications") { PhoneSettingsView(hub: hub) } label: {
                    IconRow(symbol: "", color: .clear, title: "Notifications", value: notificationsSummary)
                }
                // Every sign-in: what the TVs sign in to (Google Drive, movie posters, the Nest cameras, mail), and
                // what this device signs in to (Govee, SmartThings, Dreo, the Deco).
                PageLink("Accounts") { ConnectionsView(hub: hub) } label: {
                    IconRow(symbol: "", color: .clear, title: "Accounts", value: connectionsSummary)
                }
            }

            Section {
                // Shortcuts, Sync Across Devices, and the TV's last crash. Only a crash report shows
                // beside it: Sync Across Devices, inside, says how syncing is really going (read here, it would redraw
                // Settings at every sync round, every 12 seconds).
                PageLink("General") { GeneralSettingsView(hub: hub) } label: {
                    IconRow(symbol: "", color: .clear, title: "General", value: hasCrash ? "Crash Report" : nil, valueColor: Palette.attention)
                }
            }

            Section {
                // iPhone and iPad: this app's own build (as General shows it), not the version of the TV's app.
                #if os(iOS)
                Text("Woodruff Family · \(AppBuild.label)")
                    .frame(maxWidth: .infinity).font(.footnote).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                #else
                Text("Woodruff Family \(hub.s?.version ?? "")")
                    .frame(maxWidth: .infinity).font(.footnote).foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                #endif
            }
        }
        .familyFormStyle()
        .screenTitle("Settings")
        #if os(iOS) || os(tvOS)
        .navigationDestination(item: $route) { r in
            switch r {
            case "tv": TVDetailView(tvID: "tv-den")
            // "tv:" and a TV's id: that TV's page (its alert was tapped, on iPhone and iPad).
            case _ where r.hasPrefix("tv:"): TVDetailView(tvID: String(r.dropFirst(3)))
            default: TVsView()
            }
        }
        #else
        .onAppear {
            guard let r = route else { return }
            route = nil
            if r == "tv" { MacNav.shared.push(fleet.tv("tv-den")?.name ?? "TV", backTo: "Settings", TVDetailView(tvID: "tv-den")) } else { MacNav.shared.push("TVs", backTo: "Settings", TVsView()) }
        }
        #endif
        #if os(iOS)
        // A tapped TV alert opens that TV's page, not just Settings.
        .onChange(of: alertTV, initial: true) { _, id in
            guard !id.isEmpty else { return }
            alertTV = ""
            route = "tv:" + id
        }
        #endif
        // Reads the TVs' settings, again when the remote moves to a TV with another hub, and every 20 seconds: from
        // behind the page, so the TVs' reports every couple of seconds don't redraw it.
        .background { HubSettingsLoader(hub: hub) }
        .refreshable { await hub.load(fleet.hubClient()); await fleet.refresh() }
    }

    private var notificationsSummary: String { notifyFleet ? "On" : "Off" }

    /// How many of the TVs' accounts are connected: Google Drive, movie posters, the Nest cameras, mail.
    private var connectionsSummary: String? {
        guard let s = hub.s else { return nil }
        let on = [s.google?.connected == true, s.tmdb == true, s.nest?.connected == true, !(s.mail ?? []).isEmpty].filter { $0 }.count
        return on == 0 ? "Not Set Up" : "\(on) Connected"
    }

    /// The TV that holds the settings has a crash report waiting.
    private var hasCrash: Bool { !(hub.s?.crash ?? "").isEmpty }
}

/// Settings' TVs row: one that needs attention, what's playing, or how many there are; and the red count of TVs with
/// an update waiting (or whose updates can't be checked: `Fleet.updatesBadge`). A view of its own: the TVs report every
/// couple of seconds, and only this row redraws then.
struct TVsSummaryRow: View {
    @Environment(Fleet.self) private var fleet
    /// In a narrow list (iPad Settings' left column): the short form of what it says.
    var compact = false
    /// The row is the one a list has lit as picked (iPad's two columns): what it says is light there, to read on the
    /// highlight (the warning colour was orange on blue).
    var picked = false

    var body: some View {
        let warns = fleet.tvs.contains(where: \.needsAttention)
        HStack {
            IconRow(symbol: "", color: .clear, title: "TVs", value: tvsSummary,
                    valueColor: picked ? Palette.onPicked : warns ? Palette.attention : .secondary)
            if fleet.updatesBadge > 0 { UpdateCountBadge(count: fleet.updatesBadge) }
        }
    }

    private var tvsSummary: String {
        let needing = fleet.tvs.filter(\.needsAttention)
        if compact && !needing.isEmpty { return needing.count == 1 ? "1 Needs Attention" : "\(needing.count) Need Attention" }
        if needing.count == 1 { return "\(needing[0].name) needs attention" }
        if needing.count > 1 { return "\(needing.count) TVs need attention" }
        // Only what's really playing now (not a TV that's off, paused, or left paused).
        let playing = fleet.tvs.filter { $0.nowPlaying?.isPlaying == true }
        if playing.count == 1 { return "\(playing[0].name) · Playing" }
        if playing.count > 1 { return "\(playing.count) Playing" }
        return fleet.tvs.count == 1 ? fleet.tvs[0].name : "\(fleet.tvs.count) TVs"
    }
}

// MARK: - This phone

struct PhoneSettingsView: View {
    @Environment(Fleet.self) private var fleet
    /// The TVs' settings (their side of the cameras' alerts).
    var hub = HubSettings.shared
    // Read and written through UserDefaults, so a change synced from another device shows here at once. (The Mac's
    // click sound for the remote's keys is in General.)
    @AppStorage("liveActivity") private var liveActivity = true
    @AppStorage("applianceActivity") private var applianceActivity = true
    @AppStorage("notifyFleet") private var notifyFleet = true
    // This device's camera alerts, as `NestAlerts` keeps them (read here for the row's summary only).
    @AppStorage("nest.alert.doorbell") private var doorbellAlerts = true
    @AppStorage("nest.alert.person") private var personAlerts = true
    @AppStorage("nest.alert.motion") private var motionAlerts = false

    var body: some View {
        Form {
            #if os(macOS)
            // The alerts this Mac shows (TV alerts, the cameras', the vehicles it watches for) are in the Mac's own
            // Settings window, on its Notifications tab: this opens it there.
            Section {
                MacSettingsWindowButton("This Mac’s Alerts…", tab: .notifications)
            }
            #else
            Section {
                #if os(iOS) || os(tvOS)
                Toggle("Now Playing on Lock Screen", isOn: $liveActivity)
                Toggle("Appliances on Lock Screen", isOn: $applianceActivity)
                #endif
                Toggle("TV Alerts", isOn: $notifyFleet)
            } footer: {
                Text("TV alerts tell you when a TV goes off or needs attention.")
            }
            #endif
            #if !os(macOS)
            // The cameras' alerts in one page: this device's and what pops up on every TV. (On the Mac that page is
            // in Settings' list, beside this one.)
            if hub.s?.nest?.connected == true || NestCameras.shared.connected {
                Section {
                    PageLink("Camera Alerts") { CameraAlertsView(hub: hub) } label: {
                        IconRow(symbol: "", color: .clear, title: "Camera Alerts", value: cameraAlertsSummary)
                    }
                }
            }
            #endif
            #if os(macOS)
            // The push key the Macs send the iPhones' alerts with: set up once, so it has a page of its own.
            Section {
                PageLink("Instant iPhone Alerts") {
                    Form { PushSettingsSection() }
                        .familyFormStyle()
                        .navigationTitle("Instant iPhone Alerts")
                        .inlineTitle()
                } label: {
                    IconRow(symbol: "", color: .clear, title: "Instant iPhone Alerts", value: PushRelay.shared.hasKey ? "On" : "Not Set Up")
                }
            }
            #else
            // Not on a copy built without push (it can never have them). On one built with push it shows even before
            // this iPhone has signed up, with why it couldn't when it fails: nowhere else says so.
            if PushRelay.builtWithPush || PushRelay.shared.registered || PushRelay.shared.tokens[DeviceID.value] != nil {
                PushSettingsSection()
            }
            #endif
            Section {
                PageLink("Recent Messages") { RecentMessagesView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Recent Messages", value: fleet.recentMessages.isEmpty ? "None" : "\(fleet.recentMessages.count)")
                }
            }
        }
        .familyFormStyle()
        .navigationTitle("Notifications")
        .inlineTitle()
        #if os(iOS) || os(tvOS)
        // Takes effect at once: the Lock Screen's Now Playing ends (or starts) right away.
        .onChange(of: liveActivity) { _, _ in LiveActivitySync.shared.sync(fleet) }
        .onChange(of: applianceActivity) { _, on in if !on { ApplianceActivitySync.shared.endAll() } }
        #endif
        .onChange(of: notifyFleet) { _, on in if on { Notifier.requestPermission() } }
        .task { await retireNtfyAlerts() }
        // Opened before Settings had read the TVs' settings: read them (their camera alerts show once they're in).
        .task { await hub.loadIfNeeded(fleet) }
    }

    /// The camera alerts that are on: this device's when its cameras are connected, else the TVs'. (On a Mac always
    /// the TVs': the page it opens has only theirs, the Mac's own being in its Settings window.)
    private var cameraAlertsSummary: String {
        #if !os(macOS)
        if NestCameras.shared.connected {
            return Self.summary([("Doorbell", doorbellAlerts), ("Person", personAlerts), ("Motion", motionAlerts)])
        }
        #endif
        return Self.summary([("Person", hub.s?.nest?.person ?? true), ("Motion", hub.s?.nest?.motion ?? false)])
    }

    private static func summary(_ alerts: [(String, Bool)]) -> String {
        let on = alerts.filter { $0.1 }.map { $0.0 }
        if on.isEmpty { return "Off" }
        return on.count == alerts.count ? "All" : on.joined(separator: ", ")
    }

    /// Alerts through the ntfy app are gone (the device's own notifications cover them): a device that still had
    /// them on tells the TVs to stop sending them there.
    private func retireNtfyAlerts() async {
        guard fleet.phone.alerts else { return }
        fleet.phone.alerts = false
        for h in fleet.hubs {
            _ = try? await TVClient(hub: h, routeID: "this").hello(fleet.phone, alerts: false)
        }
    }
}

// MARK: - TVs

/// Every TV: what's playing, off, needs attention, link again. Tap one for its screen, controls and health. Below
/// them, Software Update and one tap for all of them.
struct TVsView: View {
    @Environment(Fleet.self) private var fleet
    @State private var pairing = false

    var body: some View {
        Form {
            Section {
                ForEach(fleet.tvs) { tv in
                    Group {
                        #if os(macOS)
                        // The Mac: just the TV and how it is (it doesn't open anything).
                        TVRow(tv: tv)
                        #else
                        PageLink(tv.name) { TVDetailView(tvID: tv.id) } label: { TVRow(tv: tv) }
                        #endif
                    }
                        .swipeActions {
                            if tv.needsAttention { Button("Hide Alerts") { withAnimation { fleet.hideAlerts(tv) } }.tint(.gray) }
                            else if tv.alertsHidden { Button("Show Alerts") { withAnimation { fleet.showAlerts(tv) } }.tint(.orange) }
                        }
                        .contextMenu {
                            if tv.needsAttention { Button("Hide Alerts") { fleet.hideAlerts(tv) } }
                            if tv.alertsHidden { Button("Show Hidden Alerts") { fleet.showAlerts(tv) } }
                        }
                }
            } footer: {
                #if os(tvOS)
                // Apple TV: the remote selects, and has no swipe (the rows' swipe actions aren't there either).
                Text("Select a TV for its screen, controls and health.")
                #elseif os(macOS)
                // The Mac's rows open nothing and aren't swiped: a right-click hides a TV's alerts.
                Text("Right-click a TV to hide alerts you already know about.")
                #else
                Text("Tap a TV for its screen, controls and health. Swipe left on one to hide alerts you already know about.")
                #endif
            }
            // The family's Apple TVs running Woodruff, and Connect for one not in the family yet.
            AppleTVsSection()
            #if os(tvOS)
            // Apple TV: the speakers are kept with the TVs (no Notes or Send here).
            Section {
                PageLink("Speakers") { SpeakersListView() } label: { Text("Speakers") }
            }
            #elseif os(iOS)
            // (Not on the Mac: Notes and Send are in Settings' list there, beside this page.)
            Section {
                // The notes kept on the TVs (Command Center → Notes there).
                PageLink("Notes") { NotesView() } label: { IconRow(symbol: "", color: .clear, title: "Notes") }
                // Messages, links and files to the TVs and phones.
                PageLink("Send") { SendView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Send", subtitle: "A message, photos, files or a link")
                }
            }
            #endif
            if fleet.attentionCount > 0 {
                Section {
                    Button("Hide All Alerts") { withAnimation { fleet.hideAllAlerts() } }
                } footer: {
                    Text("They come back if something new goes wrong.")
                }
            }
            #if !os(macOS)
            // (On the Mac it's in Settings' list, beside this page.)
            Section {
                PageLink("Software Update") { SoftwareUpdateView() } label: { SoftwareUpdateRow() }
            }
            #endif
            EveryTVSection()
            Section {
                Button("Pair Another TV") { pairing = true }
            } footer: {
                Text("Pairing one TV brings every TV linked to it. Pair a second so the others stay reachable when one is off.")
            }
        }
        .familyFormStyle()
        .navigationTitle("TVs")
        .inlineTitle()
        .refreshable { await fleet.refresh(); await fleet.loadAllHealth() }
        #if os(tvOS)
        // Apple TV has no pull to refresh: every TV is asked again as the page opens.
        .task { await fleet.refresh(); await fleet.loadAllHealth() }
        #endif
        .sheet(isPresented: $pairing) {
            NavigationStack {
                ScrollView { PairPanel().padding() }
                    .navigationTitle("Pair a TV")
                    .inlineTitle()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button(role: .close) { pairing = false } } }
            }
            .sheetBanner()
            #if os(macOS)
            .frame(minWidth: 520, idealWidth: 520, maxWidth: .infinity, minHeight: 600, idealHeight: 600, maxHeight: .infinity)
            #endif
        }
        .closesWhenPageAsked { pairing = false }
    }
}

struct TVRow: View {
    @Environment(Fleet.self) private var fleet
    var tv: FleetTV

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(tv.name)
                    if tv.needsAttention { Circle().fill(Palette.attention).frame(width: 7, height: 7).accessibilityLabel("Needs attention") }
                }
                #if os(tvOS)
                // Apple TV: the row's own colour (as its name has), only dimmer. The grey and accent of the iPhone's
                // row vanished on the Settings backdrop and on the white of the row the remote is on.
                Text(line).font(.callout)
                    .foregroundStyle(tv.needsAttention && tv.link == "refused" ? AnyShapeStyle(Palette.attention) : AnyShapeStyle(.foreground))
                    .opacity(tv.needsAttention && tv.link == "refused" ? 1 : 0.75)
                    .lineLimit(2)
                if let v = tv.version, !tv.isUnpaired {
                    Text("Version \(v)").font(.caption).opacity(0.6).lineLimit(1)
                }
                #else
                Text(line).font(.subheadline).foregroundStyle(tv.needsAttention && tv.link == "refused" ? Palette.attention : tv.isUnpaired ? Color.accentColor : .secondary).lineLimit(1)
                #endif
                // What's playing now (a title left paused reads as nothing playing, as on its Home tile).
                if let p = tv.nowPlaying, let d = p.duration, d > 0 {
                    // Once a second while it plays; paused, it stands still (it was drawn again every second anyway).
                    TimelineView(.animation(minimumInterval: 1, paused: !p.isPlaying)) { ctx in
                        // From when the TV's answer arrived (as the player's bar does), so every screen agrees.
                        let pos = min(d, livePosition(p, at: ctx.date, since: fleet.refreshedAt))
                        GeometryReader { g in
                            Capsule().fill(track)
                                .overlay(alignment: .leading) { Capsule().fill(Color.accentColor).frame(width: g.size.width * pos / d) }
                        }
                        .frame(height: 3)
                    }
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            if fleet.isBehind(tv) {
                #if os(tvOS)
                Text("Update").font(.callout).opacity(0.75)
                #else
                Text("Update").font(.subheadline).foregroundStyle(.secondary)
                #endif
            }
        }
        .padding(.vertical, 2)
    }

    /// The progress bar's track: on Apple TV a light one, which shows on the Settings backdrop.
    private var track: AnyShapeStyle {
        #if os(tvOS)
        return AnyShapeStyle(Color.white.opacity(0.25))
        #else
        return AnyShapeStyle(.quaternary)
        #endif
    }

    private var line: String {
        if tv.isUnpaired { return "Found on Wi‑Fi · Not paired" }
        if tv.link == "refused" { return tv.alertsHidden ? "Off · link stopped working" : "Link again" }
        if tv.pairingRefused == true { return "Pair again" }
        // Not answering (asleep with its Wi‑Fi off, or unplugged): said as it is, not "Off", which can't be known.
        if !tv.online {
            let seen = (tv.seen ?? 0) > 0 ? " · seen \(relative(tv.seen))" : ""
            return "Not answering" + seen
        }
        if let p = tv.nowPlaying { return (p.isPlaying ? "Playing " : "Paused · ") + p.title + (p.app.map { " · \($0)" } ?? "") }
        return tv.onScreen ? "Woodruff on screen" : "Nothing playing"
    }
}

// MARK: - Software Update

/// Like iOS Software Update: the newest Woodruff, every TV's version, and Update All.
struct SoftwareUpdateView: View {
    @Environment(Fleet.self) private var fleet
    @State private var log: [String] = []
    @State private var installing: Set<String> = []
    /// When Update was pressed for each TV (it shows Updating for 15 minutes, or until the TV is up to date).
    @State private var requested: [String: Date] = [:]

    var body: some View {
        Form {
            Section {
                VStack(spacing: 12) {
                    Text(headline).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                    Text(subline).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    // Only with something to install. (Check Now, under Newest Releases, has every TV look for itself.)
                    if fleet.updatesWaiting > 0 {
                        ActionButton(action: { await updateAll() }) {
                            Text("Update All TVs").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        .buttonStyle(.glassProminent)
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }

            Section {
                ForEach(fleet.tvs.filter { !$0.isUnpaired }) { tv in row(tv) }
            } header: { Text("TVs") } footer: {
                Text("Android TVs download the update and install it themselves as soon as nobody’s watching. LG TVs install from the Mac app over SSH.")
            }

            Section {
                ForEach(TVPlatform.allCases, id: \.self) { p in
                    LabeledContent(p.label) {
                        if let r = fleet.latest[p] { Text(r.version?.description ?? r.tag_name) }
                        else if let e = fleet.releaseErrors[p] { Text(e).font(.caption).foregroundStyle(Palette.attention).multilineTextAlignment(.trailing) }
                        else { ProgressView().controlSize(.small) }
                    }
                }
                ActionButton(action: { await checkNow() }) { Text("Check Now") }
            } header: { Text("Newest Releases") }

            Section {
                GitHubTokenField()
            } footer: {
                Text("Only needed for LG TVs: the webOS releases are in a private repository. A fine-grained token with read access to Contents of Blakew316/woodrufffiles-webos.")
            }

            if !log.isEmpty {
                Section("Activity") { ForEach(Array(log.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()) } }
            }
        }
        .familyFormStyle()
        #if os(macOS)
        // The Mac calls the page TV Updates (Settings' list): Software Update there would be the Mac's own.
        .navigationTitle("TV Updates")
        #else
        .navigationTitle("Software Update")
        #endif
        .inlineTitle()
        .task { if fleet.latest.isEmpty { await fleet.checkReleases() }; await fleet.loadAllHealth() }
    }

    private var headline: String {
        if fleet.updatesWaiting == 0 { return fleet.webOSUnchecked > 0 ? "LG Updates Can’t Be Checked" : "Every TV Is Up to Date" }
        return fleet.updatesWaiting == 1 ? "1 TV Has an Update" : "\(fleet.updatesWaiting) TVs Have an Update"
    }

    private var subline: String {
        guard let r = fleet.latest[.android] else { return "Checking GitHub…" }
        return "Woodruff Family \(r.version?.description ?? r.tag_name)" + (r.published_at.map { " · \($0.formatted(.relative(presentation: .named)))" } ?? "")
    }

    @ViewBuilder private func row(_ tv: FleetTV) -> some View {
        let p = fleet.platform(of: tv)
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tv.name)
                Text([tv.version.map { "Version \($0)" } ?? "Version unknown", fleet.healthReports[tv.id]?.updates?.text].compactMap { $0 }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if installing.contains(tv.id) { ProgressView().controlSize(.small) }
            else if fleet.isBehind(tv) {
                if p == .webOS {
                    #if os(macOS)
                    Button("Install") { Task { await installWebOS(tv) } }.buttonStyle(.glass).disabled(fleet.extras[tv.id]?.ssh == nil)
                    #else
                    Text("On the Mac").font(.caption).foregroundStyle(.secondary)
                    #endif
                } else {
                    if let at = requested[tv.id], Date().timeIntervalSince(at) < 900 {
                        // Asked: it downloads and restarts into the new version (a minute or two; later if a film is playing).
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Updating").font(.subheadline).foregroundStyle(.secondary) }
                    } else {
                        ActionButton(action: {
                            try await fleet.pushUpdate(tv, now: true)
                            requested[tv.id] = Date()
                            log.insert("\(tv.name): updating now.", at: 0)
                            followUp()
                        }) { Text("Update") }
                            .buttonStyle(.glass).disabled(!tv.online)
                    }
                }
            } else if p == .webOS && fleet.releasesUnreadable.contains(.webOS) {
                // The webOS releases can't be read (Newest Releases says why): no newer build is seen, so none goes on.
                Text("Can’t Check").font(.subheadline).foregroundStyle(Palette.attention)
            } else if tv.version != nil {
                Text("Up to Date").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }

    /// The newest releases from GitHub; every Android TV that's on looks for an update itself too (it installs one
    /// once nobody's watching), so a TV still finds one when GitHub can't be read from here; then every TV's version.
    private func checkNow() async {
        // Both at once: a TV slow to answer doesn't hold up GitHub.
        async let asked: (Int, [String]) = fleet.pushUpdateToAll()
        await fleet.checkReleases()
        let (_, failed) = await asked
        if !failed.isEmpty { log.insert("Couldn’t ask every TV to look: " + failed.joined(separator: "; "), at: 0) }
        await fleet.loadAllHealth()
    }

    /// Reads every TV's version again for a few minutes after an update was asked for, so the row turns to Up to Date.
    private func followUp() {
        Task {
            for _ in 0..<8 {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                await fleet.refresh()
                await fleet.loadAllHealth()
            }
        }
    }

    private func updateAll() async {
        let (n, failed) = await fleet.pushUpdateToAll(now: true)
        for tv in fleet.tvs where tv.online && !tv.isUnpaired && fleet.platform(of: tv) != .webOS && fleet.isBehind(tv) { requested[tv.id] = Date() }
        followUp()
        log.insert("Asked \(n) Android TV\(n == 1 ? "" : "s") to update." + (failed.isEmpty ? "" : " " + failed.joined(separator: "; ")), at: 0)
        #if os(macOS)
        for tv in fleet.tvs where fleet.platform(of: tv) == .webOS && fleet.isBehind(tv) && fleet.extras[tv.id]?.ssh != nil { await installWebOS(tv) }
        #endif
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        await fleet.loadAllHealth()
    }

    #if os(macOS)
    private func installWebOS(_ tv: FleetTV) async {
        guard let ssh = fleet.extras[tv.id]?.ssh, let release = fleet.latest[.webOS] else { return }
        guard let asset = release.assets.first(where: { $0.name == "woodruff-family.ipk" }) ?? release.assets.first(where: { $0.name.hasSuffix(".ipk") }) else {
            log.insert("The release has no .ipk package.", at: 0); return
        }
        installing.insert(tv.id)
        defer { installing.remove(tv.id) }
        do {
            log.insert("Downloading \(asset.name)…", at: 0)
            let file = try await ReleaseFeed(token: fleet.githubToken).download(asset)
            defer { ReleaseFeed.discard(file) }
            try await WebOSInstaller.install(file, on: ssh) { line in Task { @MainActor in log.insert("\(tv.name): \(line)", at: 0) } }
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            await fleet.refresh()
        } catch { log.insert("\(tv.name): \(error.localizedDescription)", at: 0) }
    }
    #endif
}

// MARK: - Accounts and the other pages

/// Saved when you press Return or leave it (not on every keystroke, which would check releases and sync each letter).
private struct GitHubTokenField: View {
    @Environment(Fleet.self) private var fleet
    @State private var text = ""
    @State private var loaded = false

    var body: some View {
        SecureField("GitHub token", text: $text)
            .onAppear { if !loaded { text = fleet.githubToken ?? ""; loaded = true } }
            .onSubmit { save() }
            .onDisappear { save() }
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t != (fleet.githubToken ?? "") else { return }
        fleet.githubToken = t.isEmpty ? nil : t
    }
}

/// Settings → Accounts: every sign-in in one list. Google (Drive, Photos, Calendar, the Nest cameras) and movie posters
/// and mail, kept on the TVs and copied to every TV linked to them; and what this device signs in to (Govee,
/// SmartThings, Dreo, the Deco, Google Drive for Watch), each opening the page where it's set up. On iPhone and iPad
/// SmartThings and Dreo are one row (Devices, the page both are on), and Google Drive for Watch is left to Settings →
/// Watch.
struct ConnectionsView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    /// This device's sign-ins (their keys are in the Keychain: read as the page opens, and again each time it's back on
    /// screen, not at every redraw).
    @State private var device = DeviceSignIns()
    /// The TV's health report, for its Google Photos and Calendar sign-ins.
    @State private var hubHealth: HealthReport?
    /// Kept out of sight by the Mac (Settings behind Home or Watch): the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden

    var body: some View {
        Form {
            if let s = hub.s {
                Section {
                    PageLink("Google Drive") { DriveView(hub: hub) } label: { IconRow(symbol: "", color: .clear, title: "Google Drive", value: s.google?.statusText) }
                    PageLink("Google Photos") { GoogleGrantView(grant: "photos", title: "Google Photos", about: "Brings the photos and videos you pick into Memories on the TVs.") } label: {
                        IconRow(symbol: "", color: .clear, title: "Google Photos", value: GoogleGrant.photos.signedIn ? "Signed In" : hubHealth?.signIns?.photos?.text)
                    }
                    PageLink("Google Calendar") { GoogleGrantView(grant: "calendar", title: "Google Calendar", about: "Today’s events on the TVs’ Home.") } label: {
                        IconRow(symbol: "", color: .clear, title: "Google Calendar", value: GoogleGrant.calendar.signedIn ? "Signed In" : hubHealth?.signIns?.calendar?.text)
                    }
                    PageLink("Nest Cameras") { CamerasView(hub: hub) } label: { IconRow(symbol: "", color: .clear, title: "Nest Cameras", value: s.nest?.statusText) }
                } header: { Text("Google") }
                Section {
                    PageLink("Movie Posters") { PostersView(hub: hub) } label: { IconRow(symbol: "", color: .clear, title: "Movie Posters", value: s.tmdb == true ? "On" : "Off") }
                    PageLink("Mail") { MailView(hub: hub) } label: { IconRow(symbol: "", color: .clear, title: "Mail", value: mailSummary(s)) }
                } footer: {
                    Text("These are kept on the TVs and shared by every TV linked to \(fleet.hubClient()?.hub.name ?? "this TV").")
                }
                if let e = hub.error {
                    Section { Text(e).font(.footnote).foregroundStyle(Palette.attention) }
                }
            } else {
                HubSettingsPending(hub: hub)
            }
            Section {
                PageLink("Govee") { LightsListView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Govee", value: device.govee ? "Signed In" : "Not Set Up")
                }
                #if os(iOS)
                // SmartThings and Dreo are both signed in on Devices: one row for that page, saying which are.
                PageLink("Devices") { DevicesListView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Devices", value: devicesSummary)
                }
                #else
                PageLink("Samsung SmartThings") { DevicesListView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Samsung SmartThings", value: device.smartThings ? "Signed In" : "Not Set Up")
                }
                PageLink("Dreo") { DevicesListView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Dreo", value: device.dreo ? "Signed In" : "Not Set Up")
                }
                #endif
                PageLink("TP-Link Deco") { WifiView() } label: {
                    IconRow(symbol: "", color: .clear, title: "TP-Link Deco", value: device.deco ? "Signed In" : "Not Set Up")
                }
                // (Not on iPhone and iPad: Google Drive for Watch is Settings → Watch, one level up.)
                #if !os(iOS)
                PageLink("Watch") { WatchSettingsView() } label: {
                    IconRow(symbol: "", color: .clear, title: "Google Drive for Watch", value: device.drive ? "Signed In" : "Not Set Up")
                }
                #endif
            } header: { Text("This Device") }
        }
        .familyFormStyle()
        .navigationTitle("Accounts")
        .inlineTitle()
        .onAppear {
            let now = DeviceSignIns.read()
            if now != device { device = now }
        }
        .task { await hub.loadIfNeeded(fleet) }
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
        .task { hubHealth = try? await fleet.hubClient()?.health() }
    }

    private func mailSummary(_ s: TVSettings) -> String {
        let n = s.mail?.count ?? 0
        return n == 0 ? "Off" : "\(n)"
    }

    #if os(iOS)
    /// Which of the two accounts set up on Devices are signed in.
    private var devicesSummary: String {
        var on: [String] = []
        if device.smartThings { on.append("SmartThings") }
        if device.dreo { on.append("Dreo") }
        return on.isEmpty ? "Not Set Up" : on.joined(separator: " and ")
    }
    #endif
}

/// Which of this device's own accounts are signed in.
struct DeviceSignIns: Equatable {
    var govee = false
    var smartThings = false
    var dreo = false
    var deco = false
    var drive = false

    @MainActor static func read() -> DeviceSignIns {
        DeviceSignIns(govee: SmartHome.shared.goveeKey?.isEmpty == false, smartThings: SmartThings.shared.connected,
                      dreo: Dreo.shared.connected, deco: DecoWifi.shared.connected,
                      drive: GoogleDrive.signedIn)
    }
}

/// Accounts → Google Photos / Google Calendar: signed in here, in the app (kept with the family's keys, synced to every
/// phone and Mac) and given to every TV (`GoogleGrants`), with how the TVs' sign-in stands.
struct GoogleGrantView: View {
    @Environment(Fleet.self) private var fleet
    #if os(tvOS)
    private let webAuth = TVWebAuth()
    #else
    @Environment(\.webAuthenticationSession) private var webAuth
    #endif
    var grant: String
    var title: String
    var about: String
    @State private var health: HealthReport?
    @State private var signedIn = false
    @State private var busy = false
    @State private var message: String?

    private var g: GoogleGrant { grant == "photos" ? .photos : .calendar }

    var body: some View {
        let row = grant == "photos" ? health?.signIns?.photos : health?.signIns?.calendar
        Form {
            Section {
                LabeledContent("This App", value: signedIn ? "Signed In" : "Not Signed In")
                LabeledContent("TVs", value: row?.text ?? (health == nil ? "Checking…" : "Not connected"))
                Button(signedIn ? "Sign In Again" : "Sign In") { Task { await signIn() } }
                    .disabled(busy || !GoogleDrive.hasKeys)
                if signedIn {
                    Button("Sign Out", role: .destructive) { GoogleGrants.signOut(g); signedIn = false }
                }
            } footer: {
                Text(message ?? (GoogleDrive.hasKeys
                    ? "\(about) Signed in here once, it’s kept with the family’s keys and given to every TV."
                    : "Add the Google keys in Settings → Watch first."))
            }
        }
        .familyFormStyle()
        .navigationTitle(title).inlineTitle()
        .task { signedIn = g.signedIn; await load() }
    }

    private func load() async { health = try? await fleet.hubClient()?.health() }

    private func signIn() async {
        busy = true; message = nil
        defer { busy = false }
        do {
            try await GoogleGrants.signIn(g, fleet: fleet) { url in
                try await webAuth.authenticate(using: url, callbackURLScheme: "woodruff")
            }
            signedIn = true
            await load()
        } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
            // Closed without signing in.
        } catch {
            message = error.localizedDescription
        }
    }
}

/// The sign-in for [grant] on the TV that holds the settings (or why there's none).
private struct HubSignIn: View {
    @Environment(Fleet.self) private var fleet
    #if os(macOS)
    @Environment(\.dismiss) private var dismiss
    #endif
    var grant: String

    var body: some View {
        if let tv = fleet.hubClient().flatMap({ fleet.tv($0.hub.id) }) {
            SignInSheet(grant: grant, tv: tv).macResizable()
        } else {
            EmptyState(symbol: "tv.slash", title: "No TV to Sign In", message: "Pair with a TV first, then sign it in from here.")
                .padding(30)
                #if os(macOS)
                // The Mac's sheet had no way out: Done (Esc too).
                .safeAreaInset(edge: .bottom) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.glass).padding(.bottom, 16)
                }
                #endif
        }
    }
}

struct DriveView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    @State private var clientID = ""
    @State private var secret = ""
    @State private var signIn = false
    /// Kept out of sight by the Mac: the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: hub.s?.google?.statusText ?? "")
                if hub.s?.google?.connected != true { Button("Sign In…") { signIn = true } }
            }
            Section {
                TextField("Client ID", text: $clientID).autocorrectionDisabled()
                SecureField("Client secret", text: $secret)
                ActionButton(action: { try await save() }) { Text("Save") }
                    .disabled(clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: { Text("Keys") } footer: {
                Text("From Google Cloud → Credentials → OAuth client (Web application). Its redirect URI must be the one below.")
            }
            if let r = hub.s?.google?.redirectUri, !r.isEmpty {
                Section { Button("Copy Redirect URI") { copyToClipboard(r) } }
            }
        }
        .familyFormStyle()
        .navigationTitle("Google Drive").inlineTitle()
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
        .onAppear { fill() }
        // The settings arrived after the page opened: fill in what was saved (never over what's being typed).
        .onChange(of: hub.s?.google?.clientId) { _, _ in fill() }
        // A finished sign-in shows here (and on Accounts) as soon as the sheet closes.
        .sheet(isPresented: $signIn, onDismiss: { Task { await hub.load(fleet.hubClient()) } }) { HubSignIn(grant: "drive") }
        .closesWhenPageAsked { signIn = false }
    }

    private func fill() { if clientID.isEmpty { clientID = hub.s?.google?.clientId ?? "" } }

    private func save() async throws {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let sec = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        try await hub.save({ try await $0.saveGoogle(clientID: id, secret: sec) }, on: fleet.hubClient())
        secret = ""
        fleet.say("Google Drive", hub.s?.google?.connected == true ? "Saved." : "Saved. Press Sign In… to connect the TV to Google Drive.")
    }
}

struct PostersView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    @State private var key = ""
    /// Kept out of sight by the Mac: the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden
    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: hub.s?.tmdb == true ? "On" : "Off")
                SecureField("TMDB API key or read token", text: $key)
                ActionButton(action: {
                    let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await hub.save({ try await $0.saveTMDB(k) }, on: fleet.hubClient())
                    key = ""
                    fleet.say("Movie Posters", hub.s?.note ?? "Saved. Posters appear as the library refreshes.")
                }) { Text("Save") }
                // A blank Save would erase the key on every TV: only a key that's been typed can be saved.
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: { Text("A free key from themoviedb.org adds official posters, genres and ratings. Your own poster.jpg files always win.") }
        }
        .familyFormStyle()
        .navigationTitle("Movie Posters").inlineTitle()
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
    }
}

struct CamerasView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    @State private var project = ""
    @State private var doorbell = ""
    @State private var signIn = false
    /// Kept out of sight by the Mac: the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden
    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: hub.s?.nest?.statusText ?? "")
                if hub.s?.nest?.connected != true && !(hub.s?.nest?.project ?? "").isEmpty { Button("Connect Cameras…") { signIn = true } }
            }
            Section {
                TextField("Device Access project ID", text: $project).autocorrectionDisabled()
                TextField("Doorbell Pub/Sub subscription", text: $doorbell).autocorrectionDisabled()
                ActionButton(action: {
                    let p = project.trimmingCharacters(in: .whitespacesAndNewlines)
                    let d = doorbell.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await hub.save({ try await $0.saveNest(["project": p, "doorbell": d]) }, on: fleet.hubClient())
                    NestAlerts.shared.familySubscriptionSaved(d)
                    fleet.say("Nest Cameras", hub.s?.nest?.connected == true || p.isEmpty ? "Saved." : "Saved. Press Connect Cameras… to sign in.")
                }) { Text("Save") }
                    // Not before the TVs' settings are read: the fields would still be blank, and saving blanks
                    // clears the project (signing every TV out of the cameras) and the doorbell's subscription.
                    .disabled(hub.s == nil)
            }
        }
        .familyFormStyle()
        .navigationTitle("Nest Cameras").inlineTitle()
        // Opened before the settings were read (the read the page it came from started stops as this one opens).
        .task { await hub.loadIfNeeded(fleet) }
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
        .onAppear { fill() }
        .onChange(of: hub.s?.nest?.project) { _, _ in fill() }
        .onChange(of: hub.s?.nest?.doorbell) { _, _ in fill() }
        .sheet(isPresented: $signIn, onDismiss: { Task { await hub.load(fleet.hubClient()) } }) { HubSignIn(grant: "cameras") }
        .closesWhenPageAsked { signIn = false }
    }

    private func fill() {
        if project.isEmpty { project = hub.s?.nest?.project ?? "" }
        if doorbell.isEmpty { doorbell = hub.s?.nest?.doorbell ?? "" }
    }
}

/// The cameras' alerts on the TVs: Person and Motion, kept on the TVs (Notifications → Camera Alerts).
struct TVCameraAlertsSection: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    var header: String? = nil

    var body: some View {
        Section {
            Toggle("Person Alerts", isOn: Binding(get: { hub.s?.nest?.person ?? true }, set: { setAlert("person", $0) }))
                .disabled(hub.s == nil)
            Toggle("Motion Alerts", isOn: Binding(get: { hub.s?.nest?.motion ?? false }, set: { setAlert("motion", $0) }))
                .disabled(hub.s == nil)
        } header: { if let header { Text(header) } } footer: { Text(doorbellNote) }
    }

    private var doorbellNote: String {
        // The TV's words, pointing at where things are in Settings now (a TV not yet updated names older pages).
        if let s = hub.s?.nest?.doorbellStatus, !s.isEmpty { return currentSettingsPaths(s) }
        return "Rings and people seen pop up on every TV."
    }

    /// Shows the switch's new place at once, and puts it back (saying why) if the TV doesn't take it.
    private func setAlert(_ field: String, _ on: Bool) {
        let before = hub.s
        if field == "person" { hub.s?.nest?.person = on } else { hub.s?.nest?.motion = on }
        Task {
            do { try await hub.save({ try await $0.saveNest([field: on]) }, on: fleet.hubClient()) }
            catch {
                hub.s = before
                fleet.show(error)
            }
        }
    }
}

/// Settings → Notifications → Camera Alerts: this device's alerts (when its cameras are connected) and what pops up
/// on every TV, on one page.
struct CameraAlertsView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    /// Kept out of sight by the Mac: the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden

    var body: some View {
        Form {
            #if os(macOS)
            // This Mac's own camera alerts, and the vehicles it watches for, are in the Mac's Settings window (its
            // Notifications tab): this opens it there. Here, what pops up on the TVs.
            Section {
                MacSettingsWindowButton("This Mac’s Alerts…", tab: .notifications)
            }
            #else
            if NestCameras.shared.connected { AlertsSection(title: "On This Device", showsReconnect: false) }
            #endif
            if hub.s?.nest?.connected == true { TVCameraAlertsSection(hub: hub, header: "On the TVs") }
        }
        .familyFormStyle()
        .navigationTitle("Camera Alerts").inlineTitle()
        .task { await hub.loadIfNeeded(fleet) }
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
    }
}

struct MailView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    @State private var adding = false
    /// Kept out of sight by the Mac: the settings aren't read again meanwhile.
    @Environment(\.pageHidden) private var pageHidden
    var body: some View {
        Form {
            Section {
                ForEach(hub.s?.mail ?? []) { m in
                    LabeledContent(m.email, value: m.provider ?? "")
                        .swipeActions { Button("Remove", role: .destructive) { remove(m) } }
                        .contextMenu { Button("Remove", role: .destructive) { remove(m) } }
                }
                Button("Add Account") { adding = true }
            } footer: { Text("New mail shows up on the TVs. Use an app-specific password.") }
        }
        .familyFormStyle()
        .navigationTitle("Mail").inlineTitle()
        .task(id: pageHidden) { guard !pageHidden else { return }; await hub.follow(fleet) }
        .sheet(isPresented: $adding) { AddMailSheet(providers: hub.s?.providers ?? []) { if let s = $0 { hub.s = s } }.macResizable() }
        .closesWhenPageAsked { adding = false }
    }

    private func remove(_ m: TVSettings.MailAccount) {
        Task {
            do { try await hub.save({ try await $0.deleteMail(m.id) }, on: fleet.hubClient()) }
            catch { fleet.show(error) }
        }
    }
}

struct ShortcutsView: View {
    @Environment(Fleet.self) private var fleet
    var hub: HubSettings
    var body: some View {
        Form {
            if hub.s == nil {
                HubSettingsPending(hub: hub)
            }
            Section {
                if let u = hub.s?.shareUrl { Button("Copy “Share to TV” Link") { copyToClipboard(u) } }
                if let u = hub.s?.notifyUrl { Button("Copy Announcement Link") { copyToClipboard(u) } }
            } footer: {
                Text("In the Shortcuts app, add “Get Contents of URL” with Method POST and one of these links: share what you send to the TV, or announce on every TV (great for “When I get home”).")
            }
        }
        .familyFormStyle()
        .navigationTitle("Shortcuts").inlineTitle()
        // Opened before the settings were read (the read General started stops as this page opens).
        .task { await hub.loadIfNeeded(fleet) }
    }
}

struct CrashView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.macPanePush) private var panePush
    #endif
    var hub: HubSettings
    var body: some View {
        Form {
            Section {
                Text((hub.s?.crash ?? "").split(separator: "\n").prefix(14).joined(separator: "\n")).font(.caption2.monospaced()).textSelection(.enabled)
            }
            #if os(tvOS)
            // Apple TV: no Copy Report. It has no clipboard, and the button did nothing.
            Section { clear } footer: { Text("Copy the report from the iPhone or Mac.") }
            #else
            Section {
                Button("Copy Report") { copyToClipboard(hub.s?.crash ?? "") }
                clear
            }
            #endif
        }
        .familyFormStyle()
        .navigationTitle("Last Crash").inlineTitle()
    }

    private var clear: some View {
        ActionButton(role: .destructive, action: {
            try await hub.save({ try await $0.clearCrash() }, on: fleet.hubClient())
            // Cleared: back to General, where its row has gone. (In Mac Settings' right-hand side this page
            // is the window's own root: `dismiss` there closed the whole window.)
            #if os(macOS)
            if let panePush { panePush.pop() } else { dismiss() }
            #else
            dismiss()
            #endif
        }) { Text("Clear") }
    }
}

struct AddMailSheet: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    var providers: [TVSettings.Provider]
    var done: (TVSettings?) -> Void
    @State private var provider = "ICLOUD"
    @State private var email = ""
    @State private var password = ""
    @State private var host = ""
    @State private var busy = false
    /// Why the TV didn't take the account (shown here, in the sheet, where it was typed).
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Picker("Provider", selection: $provider) { ForEach(providers) { Text($0.label).tag($0.id) } }
                TextField("Email", text: $email).autocorrectionDisabled()
                    #if os(iOS) || os(tvOS)
                    .textInputAutocapitalization(.never).keyboardType(.emailAddress)
                    #endif
                SecureField("App-specific password", text: $password)
                if providers.first(where: { $0.id == provider })?.custom == true { TextField("IMAP server", text: $host).autocorrectionDisabled() }
                if let help = providers.first(where: { $0.id == provider })?.help, !help.isEmpty { Text(help).font(.footnote).foregroundStyle(.secondary) }
                if let problem { Text(problem).font(.footnote).foregroundStyle(Palette.attention) }
            }
            .familyFormStyle()
            .navigationTitle("Add Account").inlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .close) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button { add() } label: { if busy { ProgressView() } else { Text("Add") } }
                        .buttonStyle(.glassProminent)
                        .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty || busy)
                }
            }
        }
        .onAppear {
            // The TV's own list of providers: pick its first if the default isn't one of them.
            if !providers.contains(where: { $0.id == provider }), let first = providers.first { provider = first.id }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 440, maxWidth: .infinity, minHeight: 320, idealHeight: 320, maxHeight: .infinity)
        #endif
    }

    private func add() {
        busy = true
        problem = nil
        let address = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let server = host.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                guard let c = fleet.hubClient() else { throw TVError.notPaired }
                let s = try await c.addMail(provider: provider, email: address, password: password, host: server.isEmpty ? nil : server, port: nil)
                done(s)
                dismiss()
            } catch { problem = error.localizedDescription }
            busy = false
        }
    }
}

/// Settings → TVs → All TVs: one tap for all of them (it used to sit at the bottom of Home). Update All is on
/// Software Update, beside every TV's version.
struct EveryTVSection: View {
    @Environment(Fleet.self) private var fleet
    @State private var busy: String?

    var body: some View {
        Section {
            row("Pause All", "Everything that’s playing") { await keyAll("playpause", onlyPlaying: true) }
            row("Mute All", muteReach) { await keyAll("mute") }
            row("Woodruff Home on All", "Every TV that’s on") { await keyAll("home") }
        } header: {
            Text("All TVs")
        }
    }

    /// Which TVs Mute All reaches: every TV that's on, unless some can't be muted for sure (`RemoteKeys.muteReach`).
    private var muteReach: String {
        RemoteKeys.muteReach(fleet.tvs.filter { $0.online && !$0.isUnpaired }, fleet: fleet)
    }

    private func row(_ title: String, _ detail: String, _ run: @escaping () async -> Void) -> some View {
        Button {
            guard busy == nil else { return }
            busy = title
            Task { await run(); busy = nil }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                if busy == title { ProgressView() }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Not on Apple TV: a row the remote is on that's switched off loses the focus, which jumped to the row
        // beside it while this worked (a press meanwhile does nothing).
        #if !os(tvOS)
        .disabled(busy != nil)
        #endif
    }

    /// [key] on every TV that's on (only those playing, for Pause All), as the remote sends it: LG direct control
    /// where it's connected (it reaches every app), otherwise Woodruff on the TV. Says which ones it didn't reach.
    private func keyAll(_ key: String, onlyPlaying: Bool = false) async {
        // What the TVs are doing now, not a while ago (Pause All must not start a paused one). The TVs are asked
        // every couple of seconds while the app is open, so this only waits after the app has been asleep.
        let fresh = fleet.refreshedAt.map { Date().timeIntervalSince($0) < 3 } ?? false
        if !fresh { await fleet.refresh() }
        // What's really playing (`nowPlaying`, not a TV that only shows an HDMI input); for Mute All, only the TVs
        // that can be muted for sure (`RemoteKeys.canMute`: the mute key flips, and unmuted a TV that was muted).
        let on = fleet.tvs.filter { $0.online && !$0.isUnpaired }
        let targets = on.filter { (!onlyPlaying || $0.nowPlaying?.isPlaying == true) && (key != "mute" || RemoteKeys.canMute($0, fleet: fleet)) }
        guard !targets.isEmpty else {
            if key == "mute" && !on.isEmpty {
                // Every TV that's on needs a newer Woodruff before it can be muted for sure (`RemoteKeys.takesMuteOn`).
                fleet.say("No TV Can Be Muted", RemoteKeys.names(on.map(\.name)) + " can’t be muted from here yet.")
                return
            }
            fleet.say(onlyPlaying ? "Nothing Is Playing" : "No TV Is On", onlyPlaying ? "No TV is playing anything right now." : "Every TV is off or out of reach.")
            return
        }
        let f = fleet
        var failed: [String] = []
        // All at once: a TV that's slow to answer doesn't hold up the others.
        await withTaskGroup(of: String?.self) { g in
            for tv in targets { g.addTask { await EveryTVSection.press(key, on: tv, fleet: f) } }
            for await problem in g { if let problem { failed.append(problem) } }
        }
        if !failed.isEmpty { fleet.alert("Didn’t Reach Every TV", failed.sorted().joined(separator: "\n")) }
    }

    /// Presses [key] on [tv]: nil when it went through, else what went wrong.
    @MainActor private static func press(_ key: String, on tv: FleetTV, fleet: Fleet) async -> String? {
        do {
            // As the remote sends it; Woodruff Home stays Woodruff's (not an Android TV's own home screen). Mute All
            // mutes, never flips.
            if key == "mute" { try await RemoteKeys.mute(tv, fleet: fleet); return nil }
            try await RemoteKeys.press(key, on: tv, fleet: fleet, android: key != "home")
            return nil
        } catch let e as RemoteKeys.Failure {
            return e.localizedDescription
        } catch {
            return "\(tv.name): \(error.localizedDescription)"
        }
    }
}

/// Settings → General → Sync Across Devices: where everything was last saved, and Sync Now.
/// General's one row for Sync Across Devices; everything about it is on its own page.
struct SyncSection: View {
    private let sync = SettingsSync.shared

    var body: some View {
        Section {
            PageLink("Sync Across Devices") { SyncSettingsView() } label: {
                IconRow(symbol: "", color: .clear, title: "Sync Across Devices", value: sync.familyCode == nil ? "Not Set Up" : "On")
            }
        }
    }
}

/// Settings → General → Sync Across Devices: how syncing is going, the family code (hidden until Show), and Sync Now.
struct SyncSettingsView: View {
    private let sync = SettingsSync.shared
    @State private var busy = false
    @State private var codeText = ""
    /// Change Family Code was chosen (a device holding the wrong one).
    @State private var changing = false
    @State private var codeError: String?
    @State private var showCode = false
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 3) {
                    Text(sync.status)
                    if let t = sync.lastSynced {
                        Text(t, style: .relative).font(.footnote).foregroundStyle(.secondary) + Text(" ago").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Button {
                    #if os(tvOS)
                    guard !busy else { return }
                    #endif
                    busy = true
                    Task { await sync.syncNow(); busy = false }
                } label: {
                    HStack { Text("Sync Now"); if busy { Spacer(); ProgressView() } }
                }
                // Not on Apple TV: a button the remote is on that's switched off loses the focus, which jumped
                // somewhere else on the page while it synced (a press meanwhile does nothing).
                #if !os(tvOS)
                .disabled(busy)
                #endif
            }
            if let code = sync.familyCode {
                Section {
                    HStack {
                        Text("Family Code")
                        Spacer()
                        // Hidden unless asked for: anyone holding it can read the family's keys and sign-ins.
                        Text(showCode ? code : String(repeating: "•", count: 10))
                            .font(.body.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .textSelection(.enabled)
                    }
                    Button(showCode ? "Hide Code" : "Show Code") { showCode.toggle() }
                    Button("Change Family Code") { changing = true; codeText = "" }
                    // (Not on Apple TV: it has no clipboard, and the button said Copied with nothing copied. The code
                    // is read off the screen with Show Code.)
                    #if !os(tvOS)
                    Button(copied ? "Copied" : "Copy Code") {
                        copyToClipboard(code)
                        copied = true
                        Task { try? await Task.sleep(nanoseconds: 1_500_000_000); copied = false }
                    }
                    #endif
                } footer: {
                    Text("Enter it once on a new iPhone or Mac to give it the family's settings.")
                }
            }
            if sync.familyCode == nil || sync.otherCode || changing {
                Section {
                    TextField("Enter Family Code", text: $codeText)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        #if os(iOS) || os(tvOS)
                        .textInputAutocapitalization(.characters)
                        #endif
                        .onSubmit(useCode)
                    Button("Use Code", action: useCode)
                        .disabled(codeText.trimmingCharacters(in: .whitespaces).isEmpty)
                    if let codeError { Text(codeError).font(.caption).foregroundStyle(Palette.attention) }
                }
            }
        }
        .familyFormStyle()
        .navigationTitle("Sync Across Devices")
        .inlineTitle()
        .onDisappear { showCode = false }
    }

    private func useCode() {
        codeError = sync.enter(code: codeText)
        if codeError == nil { codeText = ""; changing = false }
    }
}
