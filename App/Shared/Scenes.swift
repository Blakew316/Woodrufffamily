import SwiftUI
import AppIntents
import WoodruffKit

// Scenes: several things at once ("Movie Night", "Bedtime") from Home, Siri, Shortcuts and Control Center.

/// A scene: which TVs to turn on or off, how bright each room's lights should be, the thermostat, and Sonos.
struct HomeScene: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    var tvsOn: [String] = []          // TV ids
    var tvsOff: [String] = []         // TV ids
    var allTVsOff = false
    /// Room name → 0 (off) or a brightness 1–100; the room "" is every light.
    var lights: [String: Int] = [:]
    /// The thermostat's temperature (°F): the heat or the cool setting, whichever it's on.
    var thermostat: Double?
    var pauseSonos = false
    /// Shown as a button on Home (only when added there; missing from scenes saved before it was asked).
    var onHome: Bool? = nil

    var showsOnHome: Bool { onHome ?? false }

    static let movieNight = "movie-night"
    static let bedtime = "bedtime"
}

/// The family's scenes, kept on this device.
@Observable @MainActor
final class SceneStore {
    static let shared = SceneStore()

    private(set) var scenes: [HomeScene]

    /// The two scenes a new install starts with.
    static let builtIn = [
        HomeScene(id: HomeScene.movieNight, name: "Movie Night", lights: ["Living Room": 15]),
        HomeScene(id: HomeScene.bedtime, name: "Bedtime", allTVsOff: true, lights: ["": 0], pauseSonos: true),
    ]

    private init() {
        scenes = Saved.load("scenes", as: [HomeScene].self) ?? SceneStore.builtIn
    }

    func scene(_ id: String) -> HomeScene? { scenes.first { $0.id == id } }

    /// Puts [builtIn] (one of the two, deleted since) back as a new install has it: Movie Night with the living room's
    /// TV, now or once that TV is known (`fillDefaults`). Already here, it's left as it is.
    func putBack(_ builtIn: HomeScene) {
        guard scene(builtIn.id) == nil else { return }
        // The button can have started Woodruff just now, where the settings sync isn't running. It takes its starting
        // point first (safe to do again), so the scene counts as put back here: taken after it, the family's copy, which
        // still has it as deleted, took it away again.
        if !Demo.isOn {
            #if os(macOS)
            MacPairingBackup.attach(Fleet.shared)   // before the sync's starting point, as at launch
            #endif
            SettingsSync.shared.prepare(Fleet.shared)
        }
        save(builtIn)
        if builtIn.id == HomeScene.movieNight {
            UserDefaults.standard.set(false, forKey: "scenes.filled")
            fillDefaults()
        }
        if !Demo.isOn { Task { await SettingsSync.shared.syncNow() } }
    }

    /// The scenes came from another device.
    func reload() {
        guard let list = Saved.load("scenes", as: [HomeScene].self), list != scenes else { return }
        scenes = list
        WoodruffShortcuts.updateAppShortcutParameters()
    }

    func save(_ s: HomeScene) {
        if let i = scenes.firstIndex(where: { $0.id == s.id }) {
            guard scenes[i] != s else { return }
            scenes[i] = s
        } else {
            scenes.append(s)
        }
        persist()
    }

    func delete(_ id: String) {
        scenes.removeAll { $0.id == id }
        persist()
    }

    func move(from: IndexSet, to: Int) {
        scenes.move(fromOffsets: from, toOffset: to)
        persist()
    }

    /// Movie Night starts with no TV until the TVs are known: the living room's, once there is one.
    func fillDefaults() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "scenes.filled"),
              var s = scene(HomeScene.movieNight), s.tvsOn.isEmpty,
              let tv = Fleet.shared.tvs.first(where: { !$0.isUnpaired && $0.name.localizedCaseInsensitiveContains("living") })
        else { return }
        s.tvsOn = [tv.id]
        // No scenes saved here yet (a new install, or one still waiting for the family code): these are this device's
        // built-in two, and the family's may not have come yet. Filled in here only: saved, they were the newest
        // change and replaced the family's scenes on every device. Saved with the first change made to a scene.
        guard d.object(forKey: "scenes") != nil else {
            if let i = scenes.firstIndex(where: { $0.id == s.id }) { scenes[i] = s }
            return
        }
        save(s)
        d.set(true, forKey: "scenes.filled")
    }

    private func persist() {
        Saved.save("scenes", scenes)
        WoodruffShortcuts.updateAppShortcutParameters()   // Siri learns the scenes' names
    }
}

// MARK: - Running a scene

@MainActor
enum SceneRunner {
    /// Runs the scene with [id] (Control Center's buttons). What didn't work; empty when everything did.
    @discardableResult
    static func run(id: String) async -> [String] {
        guard let s = scene(for: id) else { return ["That scene isn’t here any more."] }
        return await run(s)
    }

    /// The scene [id] stands for. Control Center's two buttons and the widget's carry the built-in ids, and so does a
    /// shortcut made with one of those scenes. One of them deleted and made again has an id of its own: the scene of
    /// its name is the one meant. With none of its name either, the built-in one is put back, in Scenes again to
    /// change or delete (the button was still there, and did nothing).
    static func scene(for id: String) -> HomeScene? {
        let store = SceneStore.shared
        if let s = store.scene(id) { return s }
        guard let builtIn = SceneStore.builtIn.first(where: { $0.id == id }) else { return nil }
        if let s = store.scenes.first(where: { $0.name.caseInsensitiveCompare(builtIn.name) == .orderedSame }) { return s }
        store.putBack(builtIn)
        return store.scene(id)
    }

    /// Everything in [s] at once. What didn't work; empty when everything did.
    static func run(_ s: HomeScene) async -> [String] {
        let fleet = Fleet.shared
        let home = SmartHome.shared
        SceneStore.shared.fillDefaults()
        var problems: [String] = []

        // The lights and speakers, Apple Home and Cync, in case this started Woodruff just now: from Control Center, a
        // widget, Siri or Shortcuts it starts in the background, where the launch's own steps don't run (without Cync,
        // its lights counted as offline and were passed over, and the scene still said it was done).
        HomeStart.now()
        let usesTVs = !s.tvsOn.isEmpty || !s.tvsOff.isEmpty || s.allTVsOff
        if usesTVs, fleet.refreshedAt.map({ Date().timeIntervalSince($0) > 5 }) ?? true { await fleet.refresh() }

        // TVs
        for id in s.tvsOn {
            guard let tv = fleet.tvs.first(where: { $0.id == id }) else { continue }
            if !tv.online { fleet.wake(tv) }
        }
        let off = fleet.tvs.filter { tv in
            tv.online && !tv.isUnpaired && !s.tvsOn.contains(tv.id) && (s.allTVsOff || s.tvsOff.contains(tv.id))
        }
        problems += await turnOffAll(off).problems

        // Lights
        var cyncSent = false
        if !s.lights.isEmpty {
            if home.lights.isEmpty { try? await Task.sleep(nanoseconds: 1_500_000_000) }   // just started: a moment to find them
            // Apple Home and Cync, if this only just started them, list their lights first: a change sent before then
            // went nowhere.
            await HomeStart.listed(within: 4)
            let homeListed = HomeStart.homeListed, cyncListed = HomeStart.cyncListed
            var homeMissed = false
            // Every light's room worked out once (not looked up afresh for each light in each room).
            let roomOf = home.roomIndex
            for (room, level) in s.lights.sorted(by: { $0.key < $1.key }) {
                let list = room.isEmpty ? home.lights : home.lights.filter { l in
                    roomOf[l.id].map { $0.caseInsensitiveCompare(room) == .orderedSame } ?? false
                }
                for l in list {
                    // Apple Home still hasn't listed its lights: it would turn the change away.
                    if l.isHome && !homeListed { homeMissed = true; continue }
                    // Offline, unless it's a Cync light not heard from yet (it shows as it was left): that one is tried.
                    if l.isOffline && !(l.isCync && !cyncListed) { continue }
                    if level <= 0 {
                        // Always sent: what's known here can be from before this started Woodruff (Cync's lights all
                        // read as off until its connection says otherwise), and a light seen as off stayed on.
                        home.setOn(l, false)
                    } else {
                        // One change: a brightness turns a light that's off on at that level (a separate "on" first
                        // raced it, and was a second command to every light).
                        home.setBrightness(l, min(100, level))
                    }
                    if l.isCync { cyncSent = true }
                }
            }
            if homeMissed { problems.append("Apple Home didn’t answer, so its lights didn’t change.") }
        }

        // Thermostat
        if let temp = s.thermostat {
            // Apple Home's (the ecobee), if this only just started it: listed first, or the change is turned away.
            if AccessoryStore.shared.thermostat?.source != "smartthings" { await HomeStart.listed(within: 4, cync: false) }
            if let t = AccessoryStore.shared.thermostat {
                // The scene keeps °F; the thermostat controls take °C (70 °F was being sent as 70 °C).
                let c = (temp - 32) * 5 / 9
                if !t.reachable {
                    problems.append("\(t.name) isn’t responding.")
                } else {
                    AccessoryStore.shared.send(t, t.thermostatMode == "cool" ? .coolTo(c) : .heatTo(c))
                }
            } else {
                problems.append("The thermostat isn’t connected.")
            }
        }

        // Sonos
        if s.pauseSonos {
            if home.speakers.isEmpty { await home.findSonos() }
            // What's playing now, not as it was when Woodruff was last open.
            await home.refreshSpeakers()
            for r in home.speakers where r.isCoordinator && r.isPlaying {
                // Paused, never toggled: a room that stopped meanwhile would have started playing.
                await home.sonos(r, expect: "PAUSED_PLAYBACK") { try await Sonos.pause($0) }
                if let e = home.speakerErrors[r.id] { problems.append(e) }
            }
        }

        // Cync's changes wait for its connection, a second or two after it starts: they've gone before this answers,
        // since Woodruff can be suspended as soon as it has.
        if cyncSent, !(await Cync.shared.settle(within: 5)) { problems.append(Cync.notAnswering) }

        if usesTVs {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await fleet.refresh()
        }
        return problems
    }

    /// Turns every one of [tvs] off at once (one after another, a house of TVs took seconds), in their order: the
    /// names of those that went off, and what went wrong with the rest.
    static func turnOffAll(_ tvs: [FleetTV]) async -> (done: [String], problems: [String]) {
        var results: [Int: String?] = [:]
        await withTaskGroup(of: (Int, String?).self) { group in
            for (i, tv) in tvs.enumerated() {
                group.addTask {
                    let p = await SceneRunner.turnOff(tv)
                    return (i, p)
                }
            }
            for await (i, p) in group { results[i] = p }
        }
        var done: [String] = [], problems: [String] = []
        for (i, tv) in tvs.enumerated() {
            if let p = results[i] ?? nil { problems.append(p) } else { done.append(tv.name) }
        }
        return (done, problems)
    }

    /// Turns [tv] off: LG TVs through their own remote connection, the others through the TV's server.
    static func turnOff(_ tv: FleetTV) async -> String? {
        let fleet = Fleet.shared
        if let lg = fleet.lg(for: tv) {
            do { try await lg.turnOff(); return nil } catch { return "Couldn’t turn off \(tv.name)." }
        }
        if let c = fleet.client(for: tv) {
            do { try await c.key("power"); return nil } catch { return "Couldn’t turn off \(tv.name)." }
        }
        return "Couldn’t reach \(tv.name)."
    }
}

// MARK: - Home's scene buttons

/// One glass button per scene, under Home's greeting. A tap runs it; a touch and hold edits it.
struct ScenesStrip: View {
    private let store = SceneStore.shared
    @Environment(Fleet.self) private var fleet
    @State private var running: String?
    @State private var done: String?
    @State private var editing: HomeScene?

    var body: some View {
        // (And the one whose editor is open: its sheet hangs on this strip, and with Add to Home switched off in it for
        // the last scene here, the strip went, and the editor shut under the switch.)
        let shown = store.scenes.filter { $0.showsOnHome || $0.id == editing?.id }
        if !shown.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(shown) { s in
                        Button { run(s) } label: {
                            HStack(spacing: 6) {
                                if running == s.id {
                                    ProgressView().controlSize(.small)
                                } else if done == s.id {
                                    Image(systemName: "checkmark").font(.footnote.weight(.bold))
                                }
                                Text(s.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .glass(Capsule(), interactive: true)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        // Not on Apple TV: a button the remote is on that's switched off loses the focus, which jumped
                        // somewhere else on Home while the scene ran (a press meanwhile does nothing; see `run`).
                        #if !os(tvOS)
                        .disabled(running != nil)
                        #endif
                        .contextMenu {
                            Button("Edit Scene") { editing = s }
                            Button("Remove from Home") {
                                var changed = s
                                changed.onHome = false
                                withAnimation(.smooth(duration: 0.3)) { store.save(changed) }
                            }
                        }
                        .accessibilityHint("Runs the scene")
                    }
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
            #if os(tvOS)
            // The whole width is the scenes', so Up and Down stop at them from anywhere (they sit at the left, and from
            // the right the remote went straight past them).
            .focusSection()
            #endif
            .sheet(item: $editing) { s in
                NavigationStack {
                    SceneEditor(scene: s, isNew: false)
                        #if os(iOS)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { editing = nil } } }
                        #elseif os(macOS)
                        // The Mac's sheet had no way out. (Changes keep as they're made.)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(role: .close) { editing = nil }.keyboardShortcut(.cancelAction) } }
                        #endif
                }
                    #if os(macOS)
                    .frame(minWidth: 460, minHeight: 560)
                    #endif
            }
            .closesWhenPageAsked { editing = nil }
        }
    }

    private func run(_ s: HomeScene) {
        // One scene at a time.
        guard running == nil else { return }
        #if os(iOS) || os(tvOS)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
        withAnimation(.smooth(duration: 0.25)) { running = s.id; done = nil }
        Task {
            let problems = await SceneRunner.run(s)
            withAnimation(.smooth(duration: 0.25)) { running = nil; done = s.id }
            if !problems.isEmpty { fleet.alert(s.name, problems.joined(separator: " ")) }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if done == s.id { withAnimation(.smooth(duration: 0.3)) { done = nil } }
        }
    }
}

// MARK: - Settings → Scenes

/// The scenes, to add, change, reorder or delete.
struct ScenesSettingsView: View {
    private let store = SceneStore.shared
    @State private var adding: HomeScene?

    var body: some View {
        Form {
            Section {
                ForEach(store.scenes) { s in
                    PageLink(s.name, named: true) { SceneEditor(scene: s, isNew: false) } label: {
                        IconRow(symbol: "", color: .clear, title: s.name, value: SceneSummary.text(s))
                    }
                }
                // The ids first: deleting one moves the rest up, so indexes read after it point at the wrong scene.
                .onDelete { idx in
                    let ids = idx.compactMap { store.scenes.indices.contains($0) ? store.scenes[$0].id : nil }
                    for id in ids { store.delete(id) }
                }
                .onMove { store.move(from: $0, to: $1) }
                Button("Add a Scene") {
                    adding = HomeScene(id: UUID().uuidString, name: "")
                }
            } footer: {
                Text("Scenes run from Control Center, Shortcuts, or Siri: “Movie Night with Woodruff”. Turn on Add to Home in a scene to show it on Home.")
            }
        }
        .familyFormStyle()
        .navigationTitle("Scenes")
        .inlineTitle()
        .sheet(item: $adding) { s in
            NavigationStack { SceneEditor(scene: s, isNew: true) }
                #if os(macOS)
                .frame(minWidth: 460, minHeight: 560)
                #endif
        }
        .closesWhenPageAsked { adding = nil }
        .onAppear { store.fillDefaults() }
    }
}

enum SceneSummary {
    /// "2 TVs · Lights · Thermostat".
    static func text(_ s: HomeScene) -> String {
        var parts: [String] = []
        let tvs = s.tvsOn.count + s.tvsOff.count
        if s.allTVsOff { parts.append("TVs Off") } else if tvs > 0 { parts.append(tvs == 1 ? "1 TV" : "\(tvs) TVs") }
        if !s.lights.isEmpty { parts.append("Lights") }
        if s.thermostat != nil { parts.append("Thermostat") }
        if s.pauseSonos { parts.append("Sonos") }
        return parts.isEmpty ? "Nothing yet" : parts.joined(separator: " · ")
    }
}

/// One scene's settings. Changes keep as they're made; a new scene is kept with Add.
struct SceneEditor: View {
    @State var scene: HomeScene
    var isNew: Bool
    @Environment(\.dismiss) private var dismiss
    #if os(macOS)
    @Environment(\.macPanePush) private var panePush
    #endif
    @Environment(Fleet.self) private var fleet
    private let store = SceneStore.shared
    private let home = SmartHome.shared

    private enum TVChoice: String, CaseIterable { case leave = "Leave", on = "Turn On", off = "Turn Off" }
    private struct Level: Identifiable { var name: String; var value: Int?; var id: String { name } }
    private static let levels = [Level(name: "Leave", value: nil), Level(name: "Off", value: 0), Level(name: "10%", value: 10),
                                 Level(name: "25%", value: 25), Level(name: "50%", value: 50), Level(name: "75%", value: 75),
                                 Level(name: "100%", value: 100)]

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $scene.name)
                Toggle("Add to Home", isOn: Binding(get: { scene.showsOnHome }, set: { scene.onHome = $0 }))
            } footer: {
                Text("Shows the scene as a button on Home.")
            }
            Section("TVs") {
                Toggle("Turn Off Every TV", isOn: $scene.allTVsOff)
                ForEach(fleet.tvs.filter { !$0.isUnpaired }) { tv in
                    Picker(tv.name, selection: tvChoice(tv.id)) {
                        ForEach(TVChoice.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
            }
            Section("Lights") {
                Picker("Every Light", selection: level("")) { levelOptions(scene.lights[""]) }
                ForEach(rooms, id: \.self) { room in
                    Picker(room, selection: level(room)) { levelOptions(scene.lights[room]) }
                }
            }
            Section("Thermostat") {
                Toggle("Set the Temperature", isOn: Binding(
                    get: { scene.thermostat != nil },
                    set: { scene.thermostat = $0 ? (scene.thermostat ?? 70) : nil }))
                if let t = scene.thermostat {
                    Stepper(value: Binding(get: { t }, set: { scene.thermostat = $0 }), in: 55...85, step: 1) {
                        LabeledContent("Temperature", value: "\(Int(t))°")
                    }
                }
            }
            Section("Sonos") {
                Toggle("Pause Sonos", isOn: $scene.pauseSonos)
            }
            if !isNew {
                Section {
                    Button("Delete Scene", role: .destructive) {
                        store.delete(scene.id)
                        #if os(macOS)
                        // In Mac Settings' right-hand side this page is the window's own root: `dismiss` there
                        // closed the whole window. It goes back to Scenes instead.
                        if let panePush { panePush.pop() } else { dismiss() }
                        #else
                        dismiss()
                        #endif
                    }
                }
            }
        }
        .familyFormStyle()
        .navigationTitle(isNew ? "New Scene" : (scene.name.isEmpty ? "Scene" : scene.name))
        .inlineTitle()
        .toolbar {
            if isNew {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { store.save(trimmed); dismiss() }
                        .disabled(scene.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .onChange(of: scene) { _, now in
            if !isNew, !now.name.trimmingCharacters(in: .whitespaces).isEmpty { store.save(trimmed) }
            #if os(macOS)
            // In Mac Settings the heading over this page is the scene's name as it was when opened: it follows the
            // name as it's typed, as the title does on iPhone.
            if !isNew { panePush?.retitle(now.name.isEmpty ? "Scene" : now.name) }
            #endif
        }
    }

    private var trimmed: HomeScene {
        var s = scene
        s.name = s.name.trimmingCharacters(in: .whitespaces)
        return s
    }

    /// [now]: the level the picker is on. One that's none of the levels to choose from (Movie Night as it's first made
    /// sets Living Room to 15%) is listed with them, in its place: with no choice of its own, its row showed no value.
    @ViewBuilder private func levelOptions(_ now: Int?) -> some View {
        ForEach(Self.choices(with: now)) { Text($0.name).tag($0.value) }
    }

    private static func choices(with now: Int?) -> [Level] {
        guard let now, !levels.contains(where: { $0.value == now }) else { return levels }
        var all = levels
        let at = all.firstIndex(where: { ($0.value ?? -1) > now }) ?? all.count
        all.insert(Level(name: "\(now)%", value: now), at: at)
        return all
    }

    /// The rooms that have lights, by name.
    private var rooms: [String] {
        let roomOf = home.roomIndex
        return Array(Set(home.lights.compactMap { roomOf[$0.id] })).sorted()
    }

    private func level(_ room: String) -> Binding<Int?> {
        Binding(get: { scene.lights[room] }, set: { scene.lights[room] = $0 })
    }

    private func tvChoice(_ id: String) -> Binding<TVChoice> {
        Binding(get: {
            scene.tvsOn.contains(id) ? .on : (scene.tvsOff.contains(id) ? .off : .leave)
        }, set: { choice in
            scene.tvsOn.removeAll { $0 == id }
            scene.tvsOff.removeAll { $0 == id }
            if choice == .on { scene.tvsOn.append(id) }
            if choice == .off { scene.tvsOff.append(id) }
        })
    }
}

// MARK: - Siri and Shortcuts

/// A scene, as Siri and Shortcuts see it.
struct SceneEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Scene"
    static let defaultQuery = SceneQuery()
    var id: String
    var name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct SceneQuery: EntityQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [SceneEntity] {
        let store = SceneStore.shared
        // A built-in scene deleted since is still found by its id: a shortcut made with it puts it back as it runs.
        let deleted = SceneStore.builtIn.filter { store.scene($0.id) == nil }
        return (store.scenes + deleted).filter { identifiers.contains($0.id) }.map { SceneEntity(id: $0.id, name: $0.name) }
    }
    @MainActor func suggestedEntities() async throws -> [SceneEntity] {
        SceneStore.shared.scenes.map { SceneEntity(id: $0.id, name: $0.name) }
    }
}

struct RunSceneIntent: AppIntent {
    static let title: LocalizedStringResource = "Run a Scene"
    static let description = IntentDescription("Runs a Woodruff scene, like Movie Night or Bedtime.")
    @Parameter(title: "Scene") var scene: SceneEntity

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let s = SceneRunner.scene(for: scene.id) else { return .result(dialog: "I can’t find \(scene.name).") }
        let problems = await SceneRunner.run(s)
        return .result(dialog: "\(problems.isEmpty ? "\(s.name) is set." : problems.joined(separator: " "))")
    }
}

/// "Play The Office on the Living Room with Woodruff": the family's library, on a TV.
struct PlayOnTVIntent: AppIntent {
    static let title: LocalizedStringResource = "Play on a TV"
    static let description = IntentDescription("Finds a movie or show in the family’s library and plays it on a TV.")
    @Parameter(title: "Movie or Show", requestValueDialog: "What do you want to watch?") var name: String
    @Parameter(title: "TV") var tv: TVEntity

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let fleet = Fleet.shared
        if fleet.refreshedAt == nil { await fleet.refresh() }
        guard let target = fleet.tvs.first(where: { $0.id == tv.id }), !target.isUnpaired,
              let c = fleet.hubClient(for: target) ?? fleet.hubClient() else {
            return .result(dialog: "I can’t reach \(tv.name).")
        }
        guard let found = try? await c.search(name) else { return .result(dialog: "I couldn’t search the library just now.") }
        let all = found.movies + found.shows
        let want = name.lowercased()
        let hit = all.first { $0.title.lowercased() == want } ?? all.first { $0.title.lowercased().hasPrefix(want) } ?? all.first
        guard let title = hit, let action = title.play else { return .result(dialog: "I couldn’t find \(name) in the library.") }
        if !target.online { fleet.wake(target) }
        do {
            let r = try await c.start(action, on: target.id == c.hub.id ? "this" : target.id)
            if r.started?.bool == false { return .result(dialog: "\(title.title) is ready on \(target.name). Open Woodruff on the TV to start it.") }
        } catch {
            return .result(dialog: "Couldn’t start \(title.title) on \(target.name).")
        }
        return .result(dialog: "Playing \(title.title) on \(target.name).")
    }
}

/// "Turn off the Living Room with Woodruff", or every TV that's on.
struct TurnOffTVsIntent: AppIntent {
    static let title: LocalizedStringResource = "Turn Off a TV"
    static let description = IntentDescription("Turns off a TV, or every TV that’s on.")
    @Parameter(title: "TV") var tv: TVEntity?

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let fleet = Fleet.shared
        await fleet.refresh()
        let list = fleet.tvs.filter { t in !t.isUnpaired && (tv.map { $0.id == t.id } ?? t.online) }
        guard !list.isEmpty else { return .result(dialog: tv == nil ? "Every TV is already off." : "I can’t find \(tv?.name ?? "that TV").") }
        let (done, problems) = await SceneRunner.turnOffAll(list)
        var said: [String] = []
        if !done.isEmpty { said.append("Turned off \(done.joined(separator: ", ")).") }
        said += problems
        return .result(dialog: "\(said.joined(separator: " "))")
    }
}
