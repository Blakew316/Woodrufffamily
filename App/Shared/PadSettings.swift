import SwiftUI
import WoodruffKit

// MARK: - Settings on iPad
//
// An iPad wide enough for two columns shows Settings as the system's own Settings does: the list down the left, and
// the page picked there on the right, where everything opened from it stays. iPhone, and an iPad window too narrow
// for two columns (Slide Over, a small window), keep the one list that pushes its pages (`SettingsView`), unchanged.
//
// The two columns are the page's own (a list beside a navigation stack), not a split view: the app has one sidebar,
// the tabs', and one button for it, in the tab bar. A split view here was a second sidebar under the first, and
// Settings had to swap to its single list whenever the tabs' sidebar came out: the swap left the old page drawn
// under the new one. Now the tabs' sidebar slides out beside Settings, which stays as it is.
//
// The pages need nothing new: a `PageLink` on iPhone and iPad is a plain navigation link, so on the right it pushes
// onto that column's own stack. (The Mac's Settings opens pages through `macPanePush` because its right-hand side
// isn't a navigation stack; here it is one, with the system's Back.)

#if os(iOS) || os(tvOS)
/// One tab's pages: a navigation stack of its own, except Settings on iPad, which lays itself out (`PadSettingsTab`).
struct PhoneTabStack: View {
    let section: AppSection

    var body: some View {
        #if os(iOS)
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        // An iPad only: a large iPhone on its side is regular width too, and keeps its single list.
        if section == .settings && pad {
            PadSettingsTab()
        } else {
            NavigationStack { section.view }
        }
        #else
        NavigationStack { section.view }
        #endif
    }
}
#endif

#if os(iOS)
/// Settings on an iPad: two columns while there's room for them (the tabs along the top or in their sidebar, either
/// way), and the iPhone's single list in a window too narrow for both.
private struct PadSettingsTab: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var phase
    /// How wide Settings' own room is (beside the tabs' sidebar, when that's out). 0 until it's measured.
    @State private var width: CGFloat = 0
    /// In two columns, as last decided with the app in front. Away from the front it stays as it was: iPadOS lays
    /// the app out at other widths there (for the pictures the app switcher shows), and following those would swap
    /// the two layouts back and forth, closing whatever page was open.
    @State private var split: Bool?
    /// The page picked in the list. Kept here, so it's still the one picked after a while in the single list, and from
    /// one launch to the next, as on the Mac (it opened on TVs every time).
    @AppStorage("pad.settingsPage") private var picked = PadSettingsPage.tvs

    /// The narrowest Settings that still has two columns: the list and a page no narrower than an iPhone's.
    private static let twoColumns: CGFloat = PadSettingsSplit.listWidth + 340

    var body: some View {
        let roomy = sizeClass == .regular && (width == 0 || width >= Self.twoColumns)
        let front = phase == .active
        let two = front ? roomy : (split ?? roomy)
        Group {
            if two {
                PadSettingsSplit(picked: $picked)
            } else {
                // The iPhone's Settings, as it is.
                NavigationStack { AppSection.settings.view }
            }
        }
        // One takes the other's place at once: nothing of the old one left fading under the new.
        .animation(nil, value: two)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width.rounded() }) { width = $0 }
        .onChange(of: roomy, initial: true) { _, now in if front { split = now } }
        .onChange(of: front) { _, now in if now { split = roomy } }
    }
}

/// The pages in the list on the left: the iPhone list's six, and Needs Attention above them while there's something
/// in it. (Each by its name, so the one picked is kept from launch to launch.)
private enum PadSettingsPage: String, Hashable {
    case attention, tvs, smartHome, watch, notifications, accounts, general

    /// The page itself: the one its row opens on iPhone (`SettingsView`).
    @MainActor @ViewBuilder var view: some View {
        switch self {
        case .attention: PadAttentionPage()
        case .tvs: TVsView()
        case .smartHome: SmartHomeSettingsView(hub: HubSettings.shared)
        case .watch: WatchSettingsView()
        case .notifications: PhoneSettingsView(hub: HubSettings.shared)
        case .accounts: ConnectionsView(hub: HubSettings.shared)
        case .general: GeneralSettingsView(hub: HubSettings.shared)
        }
    }
}

/// Settings in two columns: the list on the left, its rows picked by the system, and the page picked there on the
/// right in a navigation stack of its own, so whatever a page opens is pushed there, beside the list.
private struct PadSettingsSplit: View {
    @Environment(Fleet.self) private var fleet
    @Binding var picked: PadSettingsPage
    /// The page kept from the last launch has been looked at (`onAppear`).
    @MainActor private static var launchLooked = false
    /// A TV's page open over TVs: the TV whose alert was tapped (or the den's, as the app was launched with).
    @State private var tv: String? = UserDefaults.standard.string(forKey: "route") == "tv" ? "tv-den" : nil
    /// Goes up as a TV's alert is tapped: its page opens over TVs afresh, whatever was open on the right.
    @State private var visit = 0
    /// The TV whose alert was just tapped (`NotificationHandler`): its page opens, and this is emptied.
    @AppStorage("settingsTV") private var alertTV = ""

    /// How wide the list on the left is.
    static let listWidth: CGFloat = 320

    var body: some View {
        // What the list goes by: this page's row is the one lit, and a tap on another row shows that page.
        // (Always one of them: there is never nothing picked.)
        let selection = Binding<PadSettingsPage?>(get: { picked }, set: { page in
            guard let page, page != picked else { return }
            tv = nil
            picked = page
        })
        // Both columns, side by side: the list, and the page picked there in a navigation stack of its own.
        HStack(spacing: 0) {
            NavigationStack { PadSettingsList(picked: selection) }
                .frame(width: Self.listWidth)
            Divider().ignoresSafeArea()
            NavigationStack {
                picked.view
                    // A tapped TV alert opens that TV's page, not just TVs (as on iPhone).
                    .navigationDestination(item: $tv) { TVDetailView(tvID: $0) }
            }
            // A page picked in the list starts at its first page: nothing opened from the last one is left on top.
            .id("\(picked.rawValue)|\(visit)")
            // The new page takes the old one's place at once.
            .transition(.identity)
        }
        .onAppear {
            if tv != nil { picked = .tvs }
            // Needs Attention, kept from the last launch with nothing in it now: TVs instead, as on the Mac. Only as
            // Settings first shows: while its page is open, it stays as the last thing on it is put right.
            if !Self.launchLooked {
                Self.launchLooked = true
                if picked == .attention && NeedsAttentionSection.issues(fleet).isEmpty { picked = .tvs }
            }
        }
        .onChange(of: alertTV, initial: true) { _, id in
            guard !id.isEmpty else { return }
            alertTV = ""
            picked = .tvs
            tv = id
            visit += 1
        }
    }
}

/// The list on the left: Settings' rows as the iPhone's list has them (`SettingsView`), each with what it says beside
/// its name. Here a row is picked, not pushed: it's lit and its page shows on the right.
private struct PadSettingsList: View {
    @Environment(Fleet.self) private var fleet
    @Binding var picked: PadSettingsPage?
    /// The TVs' settings as last read (shown at once), read again while the list shows.
    private let hub = HubSettings.shared
    // Read through UserDefaults, so a switch turned on Notifications, or the library chosen on Watch, shows at once.
    @AppStorage("notifyFleet") private var notifyFleet = true
    @AppStorage("watch.source") private var watchSource = "tv"

    var body: some View {
        List {
            // (What a row says beside its name is light on the row that's picked, to read on the highlight.)
            PadAttentionRow(showing: picked == .attention) { picked = .attention }
            Section {
                row(.tvs) { TVsSummaryRow(compact: true, picked: picked == .tvs) }
                row(.smartHome) { SmartHomeSummaryRow(picked: picked == .smartHome) }
                row(.watch) {
                    IconRow(symbol: "", color: .clear, title: "Watch", value: watchSource == "drive" && WatchSources.usesDrive ? "Google Drive" : "TV",
                            valueColor: said(.watch))
                }
            }
            Section {
                row(.notifications) {
                    IconRow(symbol: "", color: .clear, title: "Notifications", value: notifyFleet ? "On" : "Off", valueColor: said(.notifications))
                }
                row(.accounts) {
                    IconRow(symbol: "", color: .clear, title: "Accounts", value: accounts, valueColor: said(.accounts))
                }
            }
            Section {
                row(.general) {
                    IconRow(symbol: "", color: .clear, title: "General", value: crashed ? "Crash Report" : nil, valueColor: said(.general, Palette.attention))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Settings")
        .inlineTitle()
        // Reads the TVs' settings from behind the list, as the iPhone's list does.
        .background { HubSettingsLoader(hub: hub) }
        .refreshable { await hub.load(fleet.hubClient()); await fleet.refresh() }
    }

    /// One row of the list: a tap picks its page, and the row of the page showing is lit.
    private func row<Label: View>(_ page: PadSettingsPage, @ViewBuilder label: @escaping () -> Label) -> some View {
        PadSettingsRow(lit: picked == page, pick: { picked = page }, label: label)
    }

    /// The colour of what a row says beside its name: light on the row that's picked, else [other].
    private func said(_ page: PadSettingsPage, _ other: Color = .secondary) -> Color {
        picked == page ? Palette.onPicked : other
    }

    /// How many of the TVs' accounts are connected, counted as the iPhone's list counts them.
    private var accounts: String? {
        guard let s = hub.s else { return nil }
        let on = [s.google?.connected == true, s.tmdb == true, s.nest?.connected == true, !(s.mail ?? []).isEmpty].filter { $0 }.count
        return on == 0 ? "Not Set Up" : "\(on) Connected"
    }

    /// The TV that holds the settings has a crash report waiting.
    private var crashed: Bool { !(hub.s?.crash ?? "").isEmpty }
}

/// A row of Settings' list on iPad: the whole row is the button, and the one whose page is showing is lit in the
/// app's colour, its words white.
private struct PadSettingsRow<Label: View>: View {
    var lit: Bool
    var pick: () -> Void
    @ViewBuilder var label: () -> Label

    var body: some View {
        Button(action: pick) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .environment(\.colorScheme, lit ? .dark : scheme)
        }
        .buttonStyle(.plain)
        .listRowBackground(lit ? Color.accentColor : nil)
        .accessibilityAddTraits(lit ? .isSelected : [])
    }

    @Environment(\.colorScheme) private var scheme
}

/// "Needs Attention" at the top of the list, with how many things: only while something isn't working on this
/// device, and for as long as its page is the one showing (so the page isn't taken away as the last one is put
/// right). A view of its own: what it reads changes as the TVs report, and only this row redraws then.
private struct PadAttentionRow: View {
    @Environment(Fleet.self) private var fleet
    var showing: Bool
    var pick: () -> Void

    var body: some View {
        let count = NeedsAttentionSection.issues(fleet).count
        if count > 0 || showing {
            Section {
                PadSettingsRow(lit: showing, pick: pick) {
                    // In the warning colour; on the row that's picked, the row's own colour (it was orange on the highlight).
                    Text("Needs Attention").foregroundStyle(showing ? AnyShapeStyle(.primary) : AnyShapeStyle(Palette.attention))
                        .badge(count)
                }
            }
        }
    }
}

/// Needs Attention's page: everything not working on this device, each with where to fix it.
private struct PadAttentionPage: View {
    @Environment(Fleet.self) private var fleet

    var body: some View {
        Form {
            NeedsAttentionSection(hub: HubSettings.shared, titled: false)
            if NeedsAttentionSection.issues(fleet).isEmpty {
                Section { Text("Nothing needs attention.").foregroundStyle(.secondary) }
            }
        }
        .familyFormStyle()
        .navigationTitle("Needs Attention")
        .inlineTitle()
    }
}
#endif
