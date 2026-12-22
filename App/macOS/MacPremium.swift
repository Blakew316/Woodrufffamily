import SwiftUI
import AppKit
import MediaPlayer
import WidgetKit
import WoodruffKit

// MARK: - Ambient artwork

/// The window takes on a soft blur of what the remote's TV is playing now, like Music's full-screen player.
struct AmbientArtwork: View {
    @Environment(Fleet.self) private var fleet
    var body: some View {
        let p = fleet.selected?.nowPlaying
        ZStack {
            if p != nil, fleet.artwork(for: p) != nil {
                GeometryReader { g in
                    if let url = backdropURL(p) {
                        // Blurred once, off the main thread (`BlurredArtwork`), not live on every frame the window draws.
                        BlurredArtwork(url: url, radius: 90, opaque: true, maxPixel: 1024)
                            .frame(width: g.size.width, height: g.size.height)
                            .saturation(1.3)
                            .clipped()
                    } else {
                        NowPlayingArt(playing: p, backdrop: true)
                            .frame(width: g.size.width, height: g.size.height)
                            .blur(radius: 90, opaque: true)
                            .saturation(1.3)
                            .clipped()
                    }
                }
                .opacity(0.28)
                .transition(.opacity)
                .id(p?.title)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: 1.2), value: p?.title)
    }

    /// The picture `NowPlayingArt` shows for [p] as a backdrop: the title's backdrop, else its poster.
    private func backdropURL(_ p: NowPlaying?) -> URL? {
        let art = fleet.artwork(for: p)
        guard let path = art?.backdrop ?? art?.poster else { return nil }
        return fleet.hubClient()?.art(path)
    }
}

// MARK: - Mini player

/// A small always-on-top player (⌘⇧M), like Music's mini player. Its window is plain (no title bar, no background of
/// its own), so the player draws its own panel, is moved by dragging it anywhere, and has a close button of its own
/// where a window's is. (The button is always there, not only under the pointer, and it's the way to close it: a
/// plain window never has the keyboard, so ⌘W isn't its to take, and hover can't be counted on in it.)
struct MiniPlayerView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        let tv = fleet.selected
        // What's on now only: once it's stopped, off or left paused, no picture and no old title.
        let p = tv?.nowPlaying
        HStack(spacing: 14) {
            Group {
                // Decoded for its 64 points (256 pixels, as the other small pictures of what's playing), not 1024.
                if let p { NowPlayingArt(playing: p, maxPixel: 256) } else { Color.secondary.opacity(0.18) }
            }
            .frame(width: 64, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
            VStack(alignment: .leading, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(p?.title ?? "Nothing Playing").font(.headline).lineLimit(1)
                    Menu {
                        ForEach(fleet.tvs.filter { !$0.isUnpaired }) { t in
                            Button(t.name) { fleet.remoteAll = false; fleet.selectedID = t.id }
                        }
                    } label: {
                        Text(tv?.name ?? "No TV").font(.caption).foregroundStyle(.secondary)
                    }
                    .menuStyle(.button).buttonStyle(.plain).fixedSize()
                }
                if let tv, let p {
                    HStack(spacing: 10) {
                        LiveProgress(playing: p, times: false)
                        Transport(tv: tv, playing: p, compact: true)
                    }
                }
            }
        }
        .padding(14)
        // The window takes its size from this: as tall as what it shows, and no wider than a long title needs.
        .frame(minWidth: 320, idealWidth: 380, maxWidth: 560)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.separator))
        // Close, where a window's close button is: small, in the corner, clear of the picture.
        .overlay(alignment: .topLeading) {
            Button { dismissWindow(id: "mini") } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Close")
            .accessibilityLabel("Close")
        }
        // Moved by dragging anything that isn't a button. (The scene asks for a window dragged by its background;
        // the panel covers that background, so the panel takes the drag itself.) Also from behind another app's
        // windows, without a click to bring Woodruff forward first.
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
    }
}

// MARK: - Media keys and the Mac's Now Playing

/// Makes the remote's TV the Mac's "now playing": its title shows in Control Center's Now Playing, and the
/// keyboard's play/pause and skip keys (and headphone buttons) control the TV.
@MainActor
final class NowPlayingBridge {
    static let shared = NowPlayingBridge()
    private var wired = false
    /// The title whose poster was asked for last, and that poster once it has loaded: every update puts it back, since
    /// each one replaces all of Control Center's Now Playing.
    private var lastTitle: String?
    private var art: (title: String, artwork: MPMediaItemArtwork)?
    /// What Control Center was last given (nil: nothing yet), and where the title was then: it's given again only when
    /// that changes, or the title has got more than 2 seconds away from where Control Center's own clock has it.
    /// (Every update replaced it all before, several times a minute while anything played.)
    private var shown: Shown?
    private var shownElapsed: TimeInterval = 0
    private var shownAt = Date.distantPast
    private var shownPlaying = false

    private enum Shown: Equatable {
        case nothing
        case idle(tv: String, name: String)
        case title(tv: String, name: String, title: String, app: String?, playing: Bool, duration: Double?)
    }

    func wire() {
        guard !wired else { return }
        wired = true
        let c = MPRemoteCommandCenter.shared()
        // None of macOS's play and pause reach the TV: macOS sends them by itself (an app starting the microphone
        // on this Mac or, through AirPods and Handoff, on the iPhone), and they paused the TV with no one pressing
        // anything. The TV is played and paused from Woodruff's own controls.
        c.togglePlayPauseCommand.isEnabled = false
        c.playCommand.isEnabled = false
        c.pauseCommand.isEnabled = false
        c.skipBackwardCommand.preferredIntervals = [10]
        c.skipForwardCommand.preferredIntervals = [30]
        // With a film open on this Mac these are that film's, as play and pause are, and the TV is left alone: they
        // skipped the TV while the Mac's film stayed where it was. The film steps as far as Control Center's buttons
        // say. (Apple's player has no step to ask for, and Next means nothing to a film here: nothing is done.)
        c.skipBackwardCommand.addTarget { _ in
            if MacOwnPlayer.shared.isOpen || MacPlayer.shared.isOpen { return MacOwnPlayer.shared.step(-10) ? .success : .commandFailed }
            self.media("back10"); return .success
        }
        c.skipForwardCommand.addTarget { _ in
            if MacOwnPlayer.shared.isOpen || MacPlayer.shared.isOpen { return MacOwnPlayer.shared.step(30) ? .success : .commandFailed }
            self.media("fwd30"); return .success
        }
        c.nextTrackCommand.addTarget { _ in
            if MacOwnPlayer.shared.isOpen || MacPlayer.shared.isOpen { return .commandFailed }
            self.media("next"); return .success
        }
    }

    func update(_ fleet: Fleet) {
        wire()
        let info = MPNowPlayingInfoCenter.default()
        // Only what's playing now: a TV that's off, or has nothing playing, clears Control Center.
        guard let tv = fleet.selected, tv.online, !tv.isUnpaired, tv.playing != nil else {
            if shown != .nothing {
                info.nowPlayingInfo = nil
                info.playbackState = .stopped
                shown = .nothing
            }
            lastTitle = nil
            art = nil
            return
        }
        guard let p = tv.nowPlaying else {
            // Left paused so long it no longer counts as playing: no old title or picture, only the TV, paused, so the
            // Mac's play/pause key still reaches it (with nothing here, macOS hands that key to Music instead).
            let idle = Shown.idle(tv: tv.id, name: tv.name)
            if shown != idle {
                let d: [String: Any] = [MPMediaItemPropertyTitle: tv.name, MPNowPlayingInfoPropertyPlaybackRate: 0.0]
                info.nowPlayingInfo = d
                info.playbackState = .paused
                shown = idle
            }
            lastTitle = nil
            art = nil
            return
        }
        let now = Date()
        let elapsed = p.estimatedPosition(at: now) / 1000
        let next = Shown.title(tv: tv.id, name: tv.name, title: p.title, app: p.app, playing: p.isPlaying, duration: p.duration)
        // Where Control Center has it by now (its clock runs on by itself while it plays).
        let expected = shownElapsed + (shownPlaying ? now.timeIntervalSince(shownAt) : 0)
        if next != shown || abs(elapsed - expected) > 2 {
            var d: [String: Any] = [
                MPMediaItemPropertyTitle: p.title,
                MPMediaItemPropertyArtist: tv.name,
                MPMediaItemPropertyAlbumTitle: p.app ?? "Woodruff Family",
                MPNowPlayingInfoPropertyPlaybackRate: p.isPlaying ? 1.0 : 0.0,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            ]
            if let dur = p.duration, dur > 0 { d[MPMediaItemPropertyPlaybackDuration] = dur / 1000 }
            // The poster stays: each write replaces everything.
            if let art, art.title == p.title { d[MPMediaItemPropertyArtwork] = art.artwork }
            info.nowPlayingInfo = d
            info.playbackState = p.isPlaying ? .playing : .paused
            shown = next
            shownElapsed = elapsed
            shownAt = now
            shownPlaying = p.isPlaying
        }
        if lastTitle != p.title, let path = fleet.artwork(for: p)?.poster, let url = fleet.hubClient()?.art(path, small: true) {
            lastTitle = p.title
            let title = p.title
            Task {
                // The small poster, through the app's picture cache (decoded off the main thread, kept for next time).
                guard let img = await ImageStore.shared.image(url, maxPixel: 600) else { return }
                // Still that title (not cleared, nor moved on, while the poster loaded): kept for every update after.
                guard self.lastTitle == title else { return }
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                self.art = (title, artwork)
                guard var cur = MPNowPlayingInfoCenter.default().nowPlayingInfo,
                      cur[MPMediaItemPropertyTitle] as? String == title else { return }
                cur[MPMediaItemPropertyArtwork] = artwork
                // Where Control Center's own clock has the title by now: what `cur` holds is from the last full write,
                // and giving it again would set the clock back by however long the poster took to load.
                cur[MPNowPlayingInfoPropertyElapsedPlaybackTime] = self.shownElapsed + (self.shownPlaying ? Date().timeIntervalSince(self.shownAt) : 0)
                MPNowPlayingInfoCenter.default().nowPlayingInfo = cur
            }
        }
    }

    /// Something else had Control Center's Now Playing and has emptied it (a film closing in the app's own player):
    /// the TV's is given again as it stands. `update` alone wouldn't: to it, nothing has changed since its last write.
    func giveAgain() {
        shown = nil
        update(Fleet.shared)
    }

    private func media(_ a: String) {
        Task { @MainActor in
            let f = Fleet.shared
            if let tv = f.selected { _ = try? await f.client(for: tv)?.media(a) }
            try? await Task.sleep(nanoseconds: 600_000_000)
            await f.refresh()
        }
    }
}

// MARK: - Desktop widgets

/// Shares the paired TVs with the desktop widgets and refreshes them when something changes.
@MainActor
enum WidgetSync {
    private static var lastKey = ""
    /// What the snapshot was last saved from (`snapshotKey(_:_:)`).
    private static var savedKey: Int?
    /// The save waiting to go: changes within a second of each other go as one.
    private static var pending: Task<Void, Never>?

    /// Called for every change to the TVs, the remote's TV, the speakers and the lights: saved a second after the first
    /// of a burst (as things are then), and only when something the widgets use changed.
    static func update(_ fleet: Fleet) {
        watchLights(fleet)
        guard pending == nil else { return }
        pending = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            WidgetSync.pending = nil
            WidgetSync.write(fleet)
        }
    }

    /// Everything the snapshot holds that a widget uses, hashed: the pairings (each hub's id, name, address and key, so
    /// the pairing backup is saved whenever they change), the remote's TV, every TV's name, state and what it plays, and
    /// the speakers and lights. Where a title has got to counts only by the minute: it moves all the time, and the
    /// widgets ask the TVs for it themselves.
    private static func snapshotKey(_ fleet: Fleet, _ home: SmartHome) -> Int {
        var h = Hasher()
        for hub in fleet.hubs {
            h.combine(hub.id)
            h.combine(hub.name)
            h.combine(hub.connection.base)
            h.combine(hub.connection.key)
        }
        h.combine(fleet.selectedID)
        for t in fleet.tvs {
            h.combine(t.id)
            h.combine(t.name)
            h.combine(t.link)
            h.combine(t.online)
            h.combine(t.hubID)
            h.combine(t.routeID)
            let p = t.nowPlaying
            h.combine(p?.title)
            h.combine(p?.subtitle)
            h.combine(p?.app)
            h.combine(p?.key)
            h.combine(p?.isPlaying)
            h.combine(p?.duration)
            h.combine(p.map { (($0.position ?? 0) / 60_000).rounded(.down) })
        }
        h.combine(home.speakers)
        h.combine(home.lights)
        return h.finalize()
    }

    private static func write(_ fleet: Fleet) {
        let home = SmartHome.shared
        let saving = snapshotKey(fleet, home)
        if saving != savedKey {
            savedKey = saving
            save(fleet, home)
        }
        // Reload only when what a widget shows changes (titles, play state, on/off), not every refresh.
        let key = fleet.tvs.map { "\($0.id)|\($0.name)|\($0.link)|\($0.online)|\($0.nowPlaying?.title ?? "")|\($0.nowPlaying?.isPlaying ?? false)" }.joined(separator: ";") + "#\(fleet.selectedID ?? "")"
            + home.speakers.map { "\($0.name)|\($0.title ?? "")|\($0.isPlaying)" }.joined() + home.lights.map { "\($0.name)|\($0.on)" }.joined()
        if key != lastKey {
            lastKey = key
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    /// Looks every 20 seconds at the lamps the widgets were handed.
    private static var lightsLook: Task<Void, Never>?

    /// The Speakers & Lights widget switches a lamp with a message over the Wi‑Fi that nothing confirms, and writes it
    /// as switched straight away. The app hears from each lamp every five to fifteen seconds: when what the widgets
    /// were handed still differs from what it hears at the next look, twenty seconds on, the switch never got there,
    /// and the widget is put right. (The app saved only when its own lamps changed, so a lamp that didn't switch
    /// showed lit in the widget for hours.)
    private static func watchLights(_ fleet: Fleet) {
        guard lightsLook == nil else { return }
        lightsLook = Task { @MainActor in
            var differed = false
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                let home = SmartHome.shared
                guard let handed = SharedStore.load()?.lights else { differed = false; continue }
                let differs = switches(handed) != switches(home.lights)
                if differs && differed {
                    save(fleet, home)
                    WidgetCenter.shared.reloadTimelines(ofKind: "com.woodruff.family.widget.home")
                    differed = false
                } else {
                    differed = differs
                }
            }
        }
    }

    /// Each lamp, on or off, by its id.
    private static func switches(_ lights: [GoveeLight]) -> [String: Bool] {
        Dictionary(lights.map { ($0.id, $0.on) }, uniquingKeysWith: { a, _ in a })
    }

    private static func save(_ fleet: Fleet, _ home: SmartHome) {
        let names = Dictionary(fleet.tvs.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
        // Never write an empty list over the backup: it's what restores the pairings if the app's own are lost.
        let hubs = fleet.hubs.isEmpty ? (SharedStore.load()?.hubs ?? [])
            : fleet.hubs.map { SharedStore.HubLink(id: $0.id, name: $0.name, base: $0.connection.base, key: $0.connection.key) }
        // What each TV plays now (nothing for one that's off or left paused), so a widget drawn from this never shows
        // an old title.
        let tvs = fleet.tvs.filter { !$0.isUnpaired }.map {
            SharedStore.TVInfo(id: $0.id, name: $0.name, online: $0.online, playing: $0.nowPlaying, hubID: $0.hubID, routeID: $0.routeID)
        }
        SharedStore.save(.init(hubs: hubs, selectedID: fleet.selectedID, names: names, speakers: home.speakers, lights: home.lights, tvs: tvs))
    }
}

// MARK: - Feedback

/// A soft click for remote keys (Settings → General can turn it off) and trackpad haptics.
@MainActor
enum MacFeedback {
    static var soundOn: Bool { UserDefaults.standard.object(forKey: "remoteClick") as? Bool ?? true }
    private static let click: NSSound? = {
        let s = NSSound(named: NSSound.Name("Tink"))
        s?.volume = 0.18
        return s
    }()

    static func key() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        if soundOn, let click { click.stop(); click.play() }
    }

    static func snap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}

// MARK: - Welcome

/// The first time the Mac app opens with TVs: three short pages, like Apple's own welcome screens.
struct MacWelcome: View {
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0

    private let pages: [(String, String, String)] = [
        ("tv.and.mediabox", "Every TV, at Home", "Home shows each TV with what it’s playing. Click one for its screen, health and updates."),
        ("appletvremote.gen4", "The Remote, When You Want It", "Click the remote in the toolbar, or press ⌥⌘R. The keyboard drives it too: arrows, Return, Esc, Space."),
        // (Nothing about the media keys: play and pause from macOS don't reach the TV, see `NowPlayingBridge.wire`.)
        ("rectangle.on.rectangle", "Always Within Reach", "The menu bar and the mini player (⌘⇧M) keep what’s playing in view. Add Woodruff widgets to your desktop."),
    ]

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 10)
            Image(systemName: pages[page].0)
                .font(.system(size: 54, weight: .light))
                .foregroundStyle(Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
                .frame(height: 70)
            Text(pages[page].1).font(.title.bold()).multilineTextAlignment(.center)
            Text(pages[page].2).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
            Spacer(minLength: 10)
            HStack(spacing: 6) {
                ForEach(pages.indices, id: \.self) { i in
                    Circle().fill(i == page ? Color.primary : Color.secondary.opacity(0.35)).frame(width: 6, height: 6)
                }
            }
            Button(page == pages.count - 1 ? "Get Started" : "Continue") {
                if page == pages.count - 1 { UserDefaults.standard.set(true, forKey: "macWelcomeShown"); dismiss() }
                else { withAnimation(.smooth) { page += 1 } }
            }
            .buttonStyle(.glassProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
        .padding(36)
        .frame(width: 520, height: 420)
    }
}

// MARK: - Pairing backup

/// The Mac keeps a copy of the pairings in its app group (shared with the widgets): if the app's own copy is
/// ever gone (a new bundle id, a reset), the TVs come back from there instead of having to be paired again.
@MainActor
enum MacPairingBackup {
    static func attach(_ fleet: Fleet) {
        fleet.pairingsChanged = { hubs in
            var snap = SharedStore.load() ?? SharedStore.Snapshot(hubs: [], selectedID: nil, names: [:])
            snap.hubs = hubs.map { .init(id: $0.id, name: $0.name, base: $0.connection.base, key: $0.connection.key) }
            SharedStore.save(snap)
        }
        if let snap = SharedStore.load() {
            fleet.restorePairings(snap.hubs.map { Hub(id: $0.id, name: $0.name, connection: TVConnection(base: $0.base, key: $0.key)) })
        }
    }
}

// MARK: - Status

/// What the app says back when it only confirms ("Sent", "Paired", "Updating"), on the Mac: a line at the foot of the
/// window that shows for a few seconds and goes by itself, in place of an alert to answer. (What went wrong is still
/// an alert: `SheetBanner`.) On a material, not glass: it's something to read, not a control.
struct MacStatusLine: View {
    var banner: Banner

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(banner.title).font(.subheadline.weight(.semibold))
            if !banner.message.isEmpty {
                Text(banner.message).font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 18).padding(.vertical, 9)
        .background { RoundedRectangle(cornerRadius: 20, style: .continuous).fill(.regularMaterial) }
        .overlay { RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.12)) }
        .shadow(color: .black.opacity(0.22), radius: 12, y: 5)
        // As wide as what it says, up to this (longer wraps).
        .frame(maxWidth: 460)
        .padding(.horizontal, 20)
        // Nothing to click: what's under it stays in reach.
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    /// How long it shows: long enough to read, the longer the more it says.
    static func seconds(_ b: Banner) -> Double {
        min(9, max(3.5, 2 + Double(b.title.count + b.message.count) / 18))
    }

    /// Read out by VoiceOver as it shows (it's gone again in seconds).
    static func announce(_ b: Banner) {
        guard let window = MainWindow.current else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: b.message.isEmpty ? b.title : "\(b.title). \(b.message)",
                                        .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

// MARK: - Popovers

extension View {
    /// [content] in a popover pointing at this view while [item] is the one with [id]: a tile's controls open from the
    /// tile that was clicked, not as a sheet over the whole window. (Esc, or a click anywhere else, closes it.)
    func macPopover<Item: Identifiable, Content: View>(
        _ item: Binding<Item?>, for id: Item.ID, arrowEdge: Edge = .trailing, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(MacTilePopover(isOpen: item.wrappedValue?.id == id, arrowEdge: arrowEdge, close: {
            // Only its own closing clears it: a click on another tile may already have opened that one's.
            if item.wrappedValue?.id == id { item.wrappedValue = nil }
        }, content: content))
    }
}

/// A popover pointing at the view while [isOpen]; [close] is called when it's closed from the popover's side (Esc, a
/// click elsewhere, its own close button). A click on the view itself while its popover is open closes it, as a click
/// anywhere else does, and then asks for it again: that one is turned down, so a second click closes it and it stays
/// closed.
struct MacTilePopover<PopoverContent: View>: ViewModifier {
    var isOpen: Bool
    var arrowEdge: Edge
    var close: () -> Void
    var popoverContent: () -> PopoverContent
    @State private var shown = false
    /// When the popover was last closed from its own side.
    @State private var closedAt = Date.distantPast

    init(isOpen: Bool, arrowEdge: Edge = .trailing, close: @escaping () -> Void, @ViewBuilder content: @escaping () -> PopoverContent) {
        self.isOpen = isOpen
        self.arrowEdge = arrowEdge
        self.close = close
        self.popoverContent = content
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: isOpen, initial: true) { _, open in
                if !open { shown = false }
                else if Date().timeIntervalSince(closedAt) < 0.35 { close() }
                else { shown = true }
            }
            .popover(isPresented: Binding(get: { shown }, set: { on in
                guard !on, shown else { return }
                shown = false
                closedAt = Date()
                close()
            }), arrowEdge: arrowEdge) {
                // Esc closes it whatever in it has the focus, or nothing (a sheet's close button took Esc).
                popoverContent().background { MacPopoverEsc() }
            }
            // The view going (scrolled out of a long page) takes its popover with it: not open again when it's back.
            .onDisappear { if isOpen { close() } }
    }
}

/// Esc closes the popover this is in, wherever the focus is. (What closes a popover by itself isn't promised: a click
/// elsewhere does, a key may not.)
private struct MacPopoverEsc: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Close") { dismiss() }
            .keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

extension View {
    /// What a popover opened from one of Home's tiles has: dark like Home (its frame and arrow too), whatever the
    /// Mac's appearance.
    func homePopover() -> some View {
        environment(\.colorScheme, .dark).preferredColorScheme(.dark)
    }
}

/// A thing's controls in a popover: its name at the top (a sheet had it in its title bar) and its page under it, at a
/// size that suits a popover. The pages are the dark ones, with their own backdrop behind them.
struct MacControls<Content: View>: View {
    var title: String
    var width: CGFloat = 420
    var height: CGFloat = 600
    @ViewBuilder var content: Content

    var body: some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) {
                Text(title).font(.headline).lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)
            }
            .frame(width: width, height: height)
            .homePopover()
    }
}

/// A speaker's controls, as its tile's popover shows them.
struct SpeakerPopover: View {
    var room: SonosRoom
    var body: some View {
        MacControls(title: room.name, width: 440, height: 640) { SpeakerDetailView(speakerID: room.id) }
    }
}

/// A light's controls, as its tile's popover shows them (its name and its close button are its own), over the dark
/// backdrop the speakers' and devices' pages have.
struct LightPopover: View {
    var light: GoveeLight
    var body: some View {
        LightSheet(lightID: light.id)
            .frame(width: 400, height: 620)
            .background { ArtBackdrop(url: nil) }
            .homePopover()
    }
}

/// A device's controls, as its tile's popover shows them.
struct DevicePopover: View {
    var device: HomeDevice
    var body: some View {
        MacControls(title: device.name) { DeviceDetailView(deviceID: device.id) }
    }
}

/// Esc goes back a page, on a page that used to be a sheet (a title in Watch, a TV's page from All Devices, Wi-Fi from
/// Home), as it closed the sheet: wherever the focus is, but not while a camera fills the window (it takes Esc first)
/// or the keyboard is in the remote (there Esc is the TV's Back).
struct MacEscBack: View {
    @Environment(Fleet.self) private var fleet

    var body: some View {
        if CameraStreams.shared.full == nil && !fleet.remoteHasKeys {
            Button("Back") { MacNav.shared.pop() }
                .keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }
}

/// A popover shown from the window's root that points at a control anywhere in the window. A popover attached to the
/// control itself closes whenever the control is made anew, and one in the window's toolbar is made anew every time
/// the toolbar redraws (the thermostat's flashed open and vanished there). So the control only marks where it is
/// (`MacAnchor`), and when it's clicked the root is told where that is in its own space.
@MainActor
enum MacPopoverRoot {
    /// The window's root view, as AppKit has it (a `MacAnchor` behind it).
    static weak var view: NSView?

    /// Where [control] is in the root's own space, measured from its top left as SwiftUI measures; nil when either
    /// isn't in the window.
    static func rect(of control: NSView?) -> CGRect? {
        guard let control, let root = view, let window = root.window, control.window === window else { return nil }
        return root.convert(control.bounds, from: control)
    }
}

/// Marks where a view is in the window, for `MacPopoverRoot`: an empty AppKit view behind it, handed to [found].
struct MacAnchor: NSViewRepresentable {
    var found: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = Mark()
        found(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) { found(nsView) }

    /// Measured from its top left, as SwiftUI measures, and never in the way of a click.
    private final class Mark: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// The view a `MacAnchor` found, kept in `@State` (nothing redraws for it).
final class MacAnchorBox {
    weak var view: NSView?
}
