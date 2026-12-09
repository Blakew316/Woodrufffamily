import SwiftUI
import UIKit
import WoodruffKit

/// Woodruff Family on Apple TV: the iPhone app itself (its Home, Remote, Watch and Settings, App/Shared), laid out for
/// the TV and the Siri Remote. It starts the same things the iPhone app starts, minus what an Apple TV doesn't have
/// (Live Activities, widgets, live camera video).
@main
struct WoodruffTVApp: App {
    @State private var fleet = Fleet.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // The screenshot run (-tvTab home) opens a given tab.
        if let tab = UserDefaults.standard.string(forKey: "tvTab") { UserDefaults.standard.set(tab, forKey: "section") }
        // Watch plays right here on the Apple TV (no TV to pick).
        UserDefaults.standard.set("here", forKey: "watch.playOn")
        // The family's code and each TV's key first: the settings sync reads them before the TVs are first asked.
        let keys = ["family.code"] + Fleet.shared.hubs.map { "family.hub.\($0.id)" }
            + SettingsSync.keychainKeys + Fleet.shared.tvs.map { "lg.\($0.id)" }
        Task.detached(priority: .userInitiated) { for k in keys { _ = Keychain.read(k) } }
        // Watch's saved library and TMDB's answers start being read now, in the background: opened on Watch, the
        // first frame needs them, and read then they were decoded on the main thread.
        DriveLibrary.prewarm()
        TMDB.prewarm()
    }

    var body: some Scene {
        WindowGroup {
            TVRoot()
                .environment(fleet)
                .preferredColorScheme(.dark)
                // How long from launch until the screen first showed (Settings → General → Speed), as on the Mac.
                .onAppear { Timings.note("Open", since: Timings.processStart) }
                .task {
                    // Home's slideshow from the first moment, so a photo is there when Home opens.
                    HomeSlideshow.shared.start()
                    // Announced on the Wi‑Fi from the start, so the iPhone app can find and connect it.
                    TVJoin.shared.start()
                    StallMonitor.start()
                    DriveLibrary.prewarm()
                    TMDB.prewarm()
                    SettingsSync.shared.prepare(fleet)
                    await fleet.start()
                    // How long until the TVs first answered (Settings → General → Speed).
                    Task {
                        for _ in 0..<600 where fleet.refreshedAt == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
                        if fleet.refreshedAt != nil { Timings.note("TVs", since: Timings.processStart) }
                    }
                    // What Home shows besides the TVs comes a moment later, so the first screen isn't held up.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    SmartHome.shared.start()
                    SmartThings.shared.start()
                    Dreo.shared.start()
                    Cync.shared.start()
                    // On screen already (the phase doesn't always change as the app opens): Cync's connection is held
                    // from now if Home is showing.
                    TVCyncUse.appActive(UIApplication.shared.applicationState != .background)
                    // Apple Home (the home this Apple TV belongs to): its lights, thermostat, locks and sensors.
                    HomeKitLights.shared.start()
                    NestCameras.shared.start()
                    // Behind-the-scenes work about a second in: Watch's first pictures, the weather, the sync.
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    WatchPrefetch.start(fleet)
                    // A film the app was ended in the middle of last time: said in the Macs' log (nothing else reports
                    // it from an Apple TV).
                    PlayCrumb.reportLast()
                    // Woodruff is on screen: noted for the Mac Studio's updater, which opens it again after an update.
                    // Unless it was put away in the second since it opened: the note, written after that, read as fresh
                    // for a minute, and an update then opened Woodruff again over what the family had gone to.
                    if UIApplication.shared.applicationState != .background { OpenCrumb.set(true) }
                    // The Top Shelf's album, its newest photos ready for the slideshow.
                    Task { await TopShelfAlbum.shared.refresh() }
                    // The weather from where this Apple TV is (asked once), whether or not its TVs are paired yet.
                    if !Demo.isOn { LocationWeather.shared.start(fleet) }
                    HomeWeather.shared.refresh()
                    SettingsSync.shared.start(fleet)
                    NestAlerts.shared.start(fleet)
                    // The cameras' alerts, from the Mac Studio, as the pill at the top right.
                    TVAlerts.shared.start()
                    // Which TV this Apple TV is plugged into, asked once where it isn't chosen yet.
                    TVScreenQuestion.shared.start(fleet)
                    // Continue Watching kept current with the family's devices, whichever page is open.
                    DriveLibrary.shared.keepSynced()
                    // A film played by the app itself, when it was opened with -phoneFilmCheck (see `PhoneFilmCheck`).
                    PhoneFilmCheck.startIfAsked()
                    DecoWifi.shared.start()
                    Task.detached(priority: .background) { await ImageStore.shared.trim() }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { fleet.setActive(true) } else if phase == .background { fleet.setActive(false) }
            // On screen, or put away (the screen saver over the app leaves it as it was): `OpenCrumb`.
            if phase == .active { OpenCrumb.set(true) } else if phase == .background { OpenCrumb.set(false) }
            // Cync keeps one connection for the whole account: this Apple TV holds it while its Home is on screen.
            if phase == .active { TVCyncUse.appActive(true) } else if phase == .background { TVCyncUse.appActive(false) }
            if phase == .background {
                AppWake.wentAway = true
                TVAlerts.shared.pause()
                CameraStreams.shared.background()
                DriveLibrary.shared.flush()
                // Pictures not on screen are let go (they're on disk), as the iPhone does: a smaller app in the
                // background is less likely to be closed, so it opens at once next time.
                ImageStore.shared.memory.empty()
                BlurStore.empty()
            }
            // The screen saver (or Control Center) over the app only makes it inactive, and the cameras on screen kept
            // sending pictures nobody saw (the open one eight a second) for as long as it ran: they stop after half a
            // minute of it, and start again on the way back (`foreground` below). Not on the way back from the
            // background, which passes through inactive too.
            if phase == .inactive, !AppWake.wentAway {
                CameraStreams.shared.background(after: 30)
                TVIdle.began(fleet)
            } else {
                TVIdle.ended()
            }
            // The screen saver over the app: camera alerts wait for it to go, then come up (one shown under it was
            // over before anybody saw it).
            if phase == .inactive { TVAlerts.shared.onScreen(false) }
            if phase == .active {
                CameraStreams.shared.foreground()
                // Asking the Mac Studio for alerts again (only once the launch has started everything else).
                if AppWake.wentAway { TVAlerts.shared.start() }
                TVAlerts.shared.onScreen(true)
                TVScreenQuestion.shared.start(fleet)
                // Back on screen: what the other devices played meanwhile, now.
                DriveLibrary.shared.keepSynced()
                let woke = AppWake.wentAway
                if woke {
                    AppWake.wentAway = false
                    HomeWeather.shared.refresh()
                    HomeGreeting.shared.refresh()
                    // The Top Shelf's photos picked again from the album (new ones in it show up).
                    Task { await TopShelfAlbum.shared.refresh() }
                    SettingsSync.shared.wake()
                    if !Demo.isOn && !fleet.hubs.isEmpty { LocationWeather.shared.start(fleet) }
                    // Apple Home read again (a light switched from the Home app meanwhile shows as it is).
                    HomeKitLights.shared.refresh()
                }
                // The TVs were asked again by `setActive`; the lights, speakers, Samsung, the fans, Cync, the Wi‑Fi
                // and the cameras now too, so Home's tiles are right as soon as it shows.
                TVFreshness.foreground(woke: woke)
            }
        }
    }
}

/// Apple TV under the screen saver (or Control Center), which only make the app inactive: after half a minute of it
/// the TVs stop being asked, as the cameras stop sending (nobody is looking). `setActive(true)` on the way back asks
/// them all afresh.
@MainActor
enum TVIdle {
    private static var round = 0

    static func began(_ fleet: Fleet) {
        round += 1
        let mine = round
        Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard mine == round else { return }
            fleet.setActive(false)
            TVCyncUse.screenSaver(true)
        }
    }

    static func ended() {
        round += 1
        TVCyncUse.screenSaver(false)
    }
}

/// Cync keeps one connection for the whole account, and this Apple TV holds it only while its Home (which shows the
/// lights) is on screen: not during a film, on another page, or half a minute into the screen saver. It held it
/// whenever Woodruff was on screen, so all through a film it took the connection back from an iPhone with Home open
/// every five minutes, and the iPhone showed its lights as they had been. A change made here takes it back at once.
@MainActor
enum TVCyncUse {
    private static var onScreen = false
    private static var saver = false
    private static var film = false
    private static var page = UserDefaults.standard.string(forKey: "tv.tab") ?? "home"
    private static var letGo: Task<Void, Never>?
    private static var filmClosing: Task<Void, Never>?

    /// Woodruff came to the front (true) or went to the background.
    static func appActive(_ on: Bool) {
        onScreen = on
        saver = false
        if !on {
            letGo?.cancel(); letGo = nil
            // Given up at once, as it always was.
            Cync.shared.active(false)
            return
        }
        update(again: true)
    }

    /// The sidebar's page ("home", "movies", "shows", "search", "settings").
    static func showing(_ tab: String) {
        guard tab != page else { return }
        page = tab
        update()
    }

    /// A film opened or closed (`PlayCrumb`).
    static func filmOpen(_ open: Bool) {
        filmClosing?.cancel(); filmClosing = nil
        if open {
            guard !film else { return }
            film = true
            update()
        } else if film {
            // A moment first: one player handing the film to the other closes it and opens it again.
            filmClosing = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                filmClosing = nil
                film = false
                update()
            }
        }
    }

    /// The screen saver (or Control Center) has been over the app for half a minute (true), or has gone.
    static func screenSaver(_ on: Bool) {
        guard on != saver else { return }
        saver = on
        update(soon: !on)
    }

    /// [again]: back at the front, so it's told even if it holds the connection (one gone quiet meanwhile is opened
    /// anew). [soon]: given up after 20 seconds rather than at once, so going to Movies and straight back doesn't
    /// open it again.
    private static func update(again: Bool = false, soon: Bool = true) {
        guard onScreen else { return }
        if !saver && !film && page == "home" {
            letGo?.cancel(); letGo = nil
            if again || !Cync.shared.isInUse { Cync.shared.active(true) }
        } else if Cync.shared.isInUse, letGo == nil {
            letGo = Task { @MainActor in
                if soon { try? await Task.sleep(nanoseconds: 20_000_000_000) }
                guard !Task.isCancelled else { return }
                letGo = nil
                Cync.shared.active(false)
            }
        }
    }
}

/// Apple TV: everything besides the TVs asked again when the app comes to the front: back from the background, and
/// back from the screen saver or the Control Center, which only make it inactive (the iPhone app asks on its return
/// from the background only, and its loops carry on from there). Not more than every 30 seconds, and the cameras not
/// more than every 5 minutes (as often as their own loop), so flicking in and out doesn't ask the clouds over and over.
@MainActor
enum TVFreshness {
    /// Since launch: the launch itself asks everything once.
    private static var askedAt = Date()
    private static var camerasAt = Date()

    static func foreground(woke: Bool) {
        guard !Demo.isOn else { return }
        let now = Date()
        // Back from the background: the lamps' listener opened again and every lamp and speaker asked, as on iPhone.
        if woke { SmartHome.shared.wake() }
        guard now.timeIntervalSince(askedAt) >= 30 else { return }
        askedAt = now
        if !woke { SmartHome.shared.wake() }
        Task {
            async let samsung: Void = SmartThings.shared.refresh(full: false)
            async let fans: Void = Dreo.shared.refresh(full: false)
            async let cync: Bool = Cync.shared.refresh()
            async let wifi: Void = DecoWifi.shared.refresh()
            _ = await (samsung, fans, cync, wifi)
        }
        if now.timeIntervalSince(camerasAt) >= 300 {
            camerasAt = now
            Task { await NestCameras.shared.load() }
        }
    }
}

/// The app's own root (the tabs, the family's alerts, the thermostat), with what only an Apple TV needs: a device
/// asking to connect it to the family, and the QR code until it's in the family.
struct TVRoot: View {
    @Environment(Fleet.self) private var fleet
    private let join = TVJoin.shared
    private let question = TVScreenQuestion.shared

    var body: some View {
        // Read here, as the iPhone's root does, so the screen notices the moment either changes.
        let banner = fleet.banner
        let thermostatOpen = ThermostatUI.shared.open
        let asking = question.showing
        Group {
            if fleet.hubs.isEmpty && !Demo.isOn {
                ZStack {
                    HomeBackdrop()
                    ConnectPhoneCard().padding(80)
                }
            } else {
                TVMacRoot()
            }
        }
        // What the app says back (a film that can't play here, a scene that didn't fully run, a TV it can't reach), as
        // on iPhone. Nothing showed it here, so those presses seemed to do nothing. A title's card or a TV's Now
        // Playing shows it over itself while it's open (`sheetBanner`).
        .alert(item: Binding(get: { banner }, set: { fleet.banner = $0 })) { b in
            Alert(title: Text(b.title), message: Text(b.message), dismissButton: .default(Text("OK")))
        }
        // The thermostat's controls, from its pill on Home (nothing showed them here, so the pill did nothing).
        .sheet(isPresented: Binding(get: { thermostatOpen }, set: { ThermostatUI.shared.open = $0 })) {
            ThermostatPanel()
        }
        // A camera alert's pill, over every page (in its own window over a video or an open camera).
        .overlay { TVAlertLayer() }
        // While its card is up, Play/Pause opens its camera from wherever the remote is.
        .modifier(TVAlertPlayPause())
        // The pill selected: its camera, opened with the event's picture.
        .cameraPresenter(Binding(
            get: {
                CameraStreams.shared.requested.map { id in
                    NestCameras.shared.cameras.first { $0.id == id }
                        ?? NestCameras.Camera(id: id, name: "Camera", room: nil, doorbell: false, webRTC: true)
                }
            },
            set: { if $0 == nil { CameraStreams.shared.requested = nil } }
        ))
        .alert("Connect to the Family?", isPresented: Binding(get: { join.asking != nil }, set: { if !$0 { join.answer(false) } })) {
            Button("Allow") { join.answer(true) }
            Button("Don’t Allow", role: .cancel) { join.answer(false) }
        } message: {
            Text("\(join.asking ?? "A device") wants to give this Apple TV the family’s TVs, keys and settings.")
        }
        // Asked where it isn't chosen yet (`TVScreenQuestion`): the likeliest TV first, where the remote starts. A TV
        // or None of These is the answer; Not Now, which Menu presses too, asks again at the next launch, three times
        // at most.
        .alert("Which TV is this Apple TV plugged into?", isPresented: Binding(get: { asking }, set: { if !$0 { question.dismissed() } })) {
            ForEach(question.choices) { c in
                Button(c.name) { question.answer(c.id) }
            }
            Button("None of These") { question.answer(nil) }
            Button("Not Now", role: .cancel) { question.notNow() }
        } message: {
            Text("That TV’s own alerts then stay off Woodruff’s screen. You can change it in Settings > Watch.")
        }
    }
}
