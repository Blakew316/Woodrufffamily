import SwiftUI
import WoodruffKit

/// How Home is arranged: which sections show and in what order, and the order of the tiles in each. Each device keeps
/// its own (it isn't one of the settings that travel): moving, resizing, starring or hiding something on one device
/// changes nothing on the family's other devices.
@Observable @MainActor
final class HomeLayout {
    static let shared = HomeLayout()
    /// The Rooms & Sections sheet is open (from the room bar's More menu).
    var editing = false
    /// Home's tiles are being arranged, like app icons: they jiggle, drag one to move it (the rest move out of its
    /// way), drag its corner to resize it. Not saved: it's just this moment on this device.
    var arranging = false
    /// The tile being dragged right now (Home's scrolling holds still meanwhile).
    var draggingTile: String?
    /// A press and hold just started arranging: the release that ends that same press isn't also a tap on the tile.
    @ObservationIgnored private var quietUntil = Date.distantPast
    /// A tap on a tile does its action (not while arranging, nor as the end of the hold that started arranging).
    var tapsAllowed: Bool { !arranging && Date() > quietUntil }
    /// The Home tab showing has tiles to arrange (Home says, as its tab changes). All Devices has none, nor the
    /// sections by kind without Favorites: arranging there only hid the scenes and stopped the tiles answering.
    @ObservationIgnored var canArrange = true

    func startArranging() {
        guard !arranging, canArrange else { return }
        quietUntil = Date().addingTimeInterval(0.8)
        withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { arranging = true }
    }

    func stopArranging() {
        guard arranging || draggingTile != nil else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            arranging = false
            draggingTile = nil
        }
    }
    /// Several parts are being set at once (Reset): it's saved once at the end, not once for each.
    @ObservationIgnored private var applying = false

    static let allSections = ["rooms", "cameras", "tvs", "speakers", "lights", "devices", "wifi"]
    static func title(_ key: String) -> String {
        switch key {
        case "status": return "Status"
        case "rooms": return "Rooms"
        case "tvs": return "TVs"
        case "speakers": return "Speakers"
        case "lights": return "Lights"
        case "cameras": return "Cameras"
        case "devices": return "Devices"
        case "wifi": return "Wi‑Fi"
        default: return key
        }
    }

    var sections: [String] { didSet { save() } }
    var hiddenSections: Set<String> { didSet { save() } }
    /// Section → tile ids, in the order chosen.
    var order: [String: [String]] { didSet { save() } }
    var hiddenItems: Set<String> { didSet { save() } }
    /// Home split up by room, like the Home app (otherwise by kind: Cameras, TVs, Speakers…).
    var groupByRoom: Bool { didSet { save() } }
    /// The rooms that get their own button in Home's room bar (the rest are under More).
    var pinnedRooms: [String] { didSet { save() } }

    /// The pinned rooms that exist, by their real names, in the pinned order.
    func pinned(in rooms: [String]) -> [String] {
        var seen = Set<String>()
        return pinnedRooms.compactMap { p in rooms.first { $0.caseInsensitiveCompare(p) == .orderedSame } }.filter { seen.insert($0).inserted }
    }

    func togglePinned(_ room: String) {
        if let i = pinnedRooms.firstIndex(where: { $0.caseInsensitiveCompare(room) == .orderedSame }) { pinnedRooms.remove(at: i) }
        else { pinnedRooms.append(room) }
    }

    /// Starred things (any kind), in the order shown under Favorites.
    var favorites: [String] { didSet { save() } }

    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }
    /// When each favourite was last added (positive) or removed (negative). Nothing reads them while each device keeps
    /// its own Home; they're kept up so favourites could be merged one by one again.
    var favoriteStamps: [String: Double] { didSet { save() } }
    /// Each Home tab's tiles (Favorites, a room) in the order they were arranged.
    var boards: [String: [String]] { didSet { save() } }
    /// Each tile's size on each tab: "tab|tile" → [columns, rows].
    var spans: [String: [Int]] { didSet { save() } }

    func toggleFavorite(_ id: String) {
        let now = SyncMerge.stampNow()
        if let i = favorites.firstIndex(of: id) { favorites.remove(at: i); favoriteStamps[id] = -now }
        else { favorites.append(id); favoriteStamps[id] = now }
    }
    /// Just the favourites from [items], in the favourites' order.
    func favoritesOnly<T: Identifiable>(_ items: [T]) -> [T] where T.ID == String {
        items.filter { favorites.contains($0.id) }.sorted { (favorites.firstIndex(of: $0.id) ?? 0) < (favorites.firstIndex(of: $1.id) ?? 0) }
    }
    /// The favourites in Home's usual order: cameras first, then TVs, then the rest, each as they were starred
    /// (`boardOrder` then puts them as the Favorites tab was arranged). Home and Rooms & Sections both ask here, so
    /// the two can't list them differently.
    func favoritesByKind(isCamera: (String) -> Bool, isTV: (String) -> Bool) -> [String] {
        var cameras: [String] = [], tvs: [String] = [], rest: [String] = []
        for id in favorites {
            if isCamera(id) { cameras.append(id) } else if isTV(id) { tvs.append(id) } else { rest.append(id) }
        }
        return cameras + tvs + rest
    }

    private struct Stored: Codable, Equatable {
        var sections: [String]
        var hiddenSections: [String]
        var order: [String: [String]]
        var hiddenItems: [String]
        var version: Int?
        var groupByRoom: Bool?
        var favorites: [String]?
        var pinnedRooms: [String]?
        var favoriteStamps: [String: Double]?
        var boards: [String: [String]]?
        var spans: [String: [Int]]?
    }

    init() {
        let s = Saved.load("homeLayout", as: Stored.self)
        var secs = s?.sections ?? Self.allSections
        for k in Self.allSections where !secs.contains(k) { secs.append(k) }
        // Cameras go first, right under the status and room bars.
        if (s?.version ?? 1) < 2 {
            secs.removeAll { $0 == "cameras" }
            let at = (secs.lastIndex { $0 == "status" || $0 == "rooms" }).map { $0 + 1 } ?? 0
            secs.insert("cameras", at: at)
        }
        sections = secs.filter { Self.allSections.contains($0) }
        hiddenSections = Set(s?.hiddenSections ?? [])
        order = s?.order ?? [:]
        hiddenItems = Set(s?.hiddenItems ?? [])
        groupByRoom = s?.groupByRoom ?? true
        var starred = s?.favorites ?? []
        #if os(tvOS)
        // The sample family on Apple TV (-demo YES, the screenshot run): three of its TVs are favourites, so Home's
        // first row shows TVs' tiles as the family's own Apple TVs do (one playing, one on YouTube, one off).
        if Demo.isOn, starred.isEmpty { starred = [Demo.hub.id, "tv-den", "tv-kitchen"] }
        #endif
        favorites = starred
        pinnedRooms = s?.pinnedRooms ?? ["Kitchen", "Front Yard", "Living Room", "Backyard"]
        favoriteStamps = s?.favoriteStamps ?? [:]
        boards = s?.boards ?? [:]
        spans = s?.spans ?? [:]
        if (s?.version ?? 1) < 2 { save() }
        #if os(tvOS)
        shareTVHome()
        #endif
    }

    /// Home as it's kept.
    private var stored: Stored {
        Stored(sections: sections, hiddenSections: hiddenSections.sorted(), order: order, hiddenItems: hiddenItems.sorted(), version: 2, groupByRoom: groupByRoom, favorites: favorites, pinnedRooms: pinnedRooms, favoriteStamps: favoriteStamps, boards: boards, spans: spans)
    }

    private func save() {
        guard !applying else { return }
        Saved.save("homeLayout", stored)
        #if os(tvOS)
        shareTVHome()
        #endif
    }

    #if os(tvOS)
    // MARK: The family's Apple TV Home

    /// The Home of the family's Apple TV that has Favorites of its own, as it's laid out there: its Favorites, their
    /// order and sizes (it travels: `SettingsSync.dataKeys`). Each Apple TV still keeps its own Home; one that's never
    /// been arranged (a second Apple TV, just added) takes this, so it opens on the same Favorites and camera row as the
    /// first, and is its own from the first change made on it.
    static let familyTVKey = "tvHomeLayout"
    /// What this Apple TV last took (it doesn't travel): while its Home is still just that, a newer one is taken too.
    private static let takenKey = "tvHomeTaken"

    /// Nothing starred, unstarred or arranged here yet.
    private var untouched: Bool { favorites.isEmpty && favoriteStamps.isEmpty && boards.isEmpty && spans.isEmpty }

    /// Still what this Apple TV took, unchanged since.
    private var stillTaken: Bool { Saved.load(Self.takenKey, as: Stored.self) == stored }

    /// This Apple TV's Home, for the family's other Apple TVs: only one arranged here, with Favorites. (One taken from
    /// another Apple TV isn't passed back.)
    private func shareTVHome() {
        guard !Demo.isOn, !favorites.isEmpty, !stillTaken else { return }
        let mine = stored
        if Saved.load(Self.familyTVKey, as: Stored.self) != mine { Saved.save(Self.familyTVKey, mine) }
    }

    /// An Apple TV whose Home is its own keeps it. One never arranged takes the family's Apple TV Home; until that has
    /// come, it starts with the family's cameras [cameras] as its Favorites (the other Apple TV's camera row).
    func takeTVHome(cameras: [String]) {
        guard !Demo.isOn, untouched || stillTaken else { return }
        var next: Stored?
        if let family = Saved.load(Self.familyTVKey, as: Stored.self), !(family.favorites ?? []).isEmpty {
            next = family
        } else if untouched, !cameras.isEmpty {
            var s = stored
            s.favorites = cameras
            next = s
        }
        guard let next, next != stored else { return }
        // Noted as taken first, so the save below doesn't pass it on as this Apple TV's own.
        Saved.save(Self.takenKey, next)
        applying = true
        sections = next.sections.filter { Self.allSections.contains($0) }
        for k in Self.allSections where !sections.contains(k) { sections.append(k) }
        hiddenSections = Set(next.hiddenSections)
        order = next.order
        hiddenItems = Set(next.hiddenItems)
        groupByRoom = next.groupByRoom ?? true
        favorites = next.favorites ?? []
        if let p = next.pinnedRooms { pinnedRooms = p }
        favoriteStamps = next.favoriteStamps ?? [:]
        boards = next.boards ?? [:]
        spans = next.spans ?? [:]
        applying = false
        Saved.save(Self.takenKey, stored)
        save()
    }
    #endif

    var visibleSections: [String] { sections.filter { !hiddenSections.contains($0) } }

    /// [items] in the chosen order (new ones at the end, as they came), without hidden ones.
    func arrange<T: Identifiable>(_ items: [T], in section: String, includeHidden: Bool = false) -> [T] where T.ID == String {
        let o = order[section] ?? []
        // Each id's place, looked up once (not searched for again at every comparison).
        let rank = Dictionary(o.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        let ranked = items.enumerated().sorted { a, b in
            let ia = rank[a.element.id] ?? (o.count + a.offset)
            let ib = rank[b.element.id] ?? (o.count + b.offset)
            return ia < ib
        }.map(\.element)
        return includeHidden ? ranked : ranked.filter { !hiddenItems.contains($0.id) }
    }

    func move<T: Identifiable>(_ items: [T], in section: String, from: IndexSet, to: Int) where T.ID == String {
        var ids = arrange(items, in: section, includeHidden: true).map(\.id)
        ids.move(fromOffsets: from, toOffset: to)
        order[section] = ids
    }

    func reset() {
        // Saved once, at the end (not once for each part as it's set).
        applying = true
        sections = Self.allSections
        hiddenSections = []
        order = [:]
        hiddenItems = []
        groupByRoom = true
        boards = [:]
        spans = [:]
        applying = false
        save()
    }

    // MARK: Arranged tabs

    /// [ids] (what a tab shows, in its usual order) in the order arranged on [page]; anything new goes at the end.
    func boardOrder(_ page: String, _ ids: [String]) -> [String] {
        guard let saved = boards[page], !saved.isEmpty else { return ids }
        let present = Set(ids)
        var seen = Set<String>()
        var out = saved.filter { present.contains($0) && seen.insert($0).inserted }
        for id in ids where seen.insert(id).inserted { out.append(id) }
        return out
    }

    /// Keeps a tab's new order. Tiles not on it just now (a camera still loading) keep their place after them, and
    /// Favorites' own list follows, so Rooms & Sections shows the same order.
    func setBoard(_ page: String, _ shown: [String]) {
        let on = Set(shown)
        let new = shown + (boards[page] ?? []).filter { !on.contains($0) }
        if boards[page] != new { boards[page] = new }
        if page == favoritesKey {
            let ordered = shown.filter { favorites.contains($0) } + favorites.filter { !on.contains($0) }
            if ordered != favorites { favorites = ordered }
        }
    }

    /// The size chosen for a tile on a tab ([columns, rows]), if one was.
    func span(_ page: String, _ id: String) -> [Int]? { spans["\(page)|\(id)"] }

    func setSpan(_ page: String, _ id: String, _ span: [Int]) {
        let key = "\(page)|\(id)"
        if spans[key] != span { spans[key] = span }
    }

    /// The − on a tile while arranging: off Favorites (it stays in its room), or hidden from Home (Rooms & Sections
    /// brings it back).
    func removeFromBoard(_ page: String, _ id: String) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            if page == favoritesKey {
                if isFavorite(id) { toggleFavorite(id) }
            } else {
                hiddenItems.insert(id)
            }
        }
    }

    /// Rooms in the order chosen (new ones after, alphabetically).
    func arrangeRooms(_ rooms: [String]) -> [String] {
        let o = order["roomOrder"] ?? []
        return rooms.sorted { a, b in
            let ia = o.firstIndex(of: a) ?? Int.max, ib = o.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    func moveRooms(_ rooms: [String], from: IndexSet, to: Int) {
        var r = arrangeRooms(rooms)
        r.move(fromOffsets: from, toOffset: to)
        order["roomOrder"] = r
    }
}

/// The Favorites choice in Home's room bar.
let favoritesKey = "\u{1}favorites"
/// The room bar's All Devices tab.
let allDevicesKey = "\u{1}alldevices"

/// "Add to Favorites" / "Remove from Favorites", for any tile's menu.
struct FavoriteButton: View {
    var id: String
    var body: some View {
        let fav = HomeLayout.shared.isFavorite(id)
        // Words only, like the rest of the tiles' menus (no decorative icons in menus).
        Button(fav ? "Remove from Favorites" : "Add to Favorites") {
            withAnimation(.smooth) { HomeLayout.shared.toggleFavorite(id) }
        }
    }
}

/// Every room something is in: the TVs' rooms, and the rooms of cameras, speakers, lights and devices. [devices]: the
/// devices, when they're already at hand (Home works them out once for each drawing); [roomOf]: every device's room
/// (`SmartHome.roomIndex`), likewise.
@MainActor func homeRooms(_ fleet: Fleet, devices: [HomeDevice]? = nil, roomOf: [String: String]? = nil) -> [String] {
    let h = SmartHome.shared
    let roomOf = roomOf ?? h.roomIndex
    let tvRooms = fleet.tvs.filter { !$0.isUnpaired }.map { h.rooms[$0.id] ?? $0.name }
    let deviceRooms = (h.speakers.map(\.id) + h.lights.map(\.id) + (devices ?? AccessoryStore.shared.all).map(\.id)).compactMap { roomOf[$0] }
    let cameraRooms = NestCameras.shared.cameras.compactMap { h.rooms[$0.id] ?? $0.room }
    return Array(Set(tvRooms + deviceRooms + cameraRooms).filter { !$0.isEmpty }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

/// Matches a thing's room against the room wanted; ``noRoom`` asks for things with none.
let noRoom = "\u{1}none"
func roomMatches(_ actual: String?, _ wanted: String) -> Bool {
    wanted == noRoom ? (actual ?? "").isEmpty : actual == wanted
}

/// [items] sorted into their rooms in one go (``noRoom`` for those in none), keeping their order: what
/// `roomMatches` would pick for each room.
func itemsByRoom<T>(_ items: [T], _ room: (T) -> String?) -> [String: [T]] {
    var out: [String: [T]] = [:]
    for i in items {
        let r = room(i) ?? ""
        out[r.isEmpty ? noRoom : r, default: []].append(i)
    }
    return out
}

/// Rooms & Sections: which sections and rooms Home shows and in what order, the room bar, and what's hidden. (Moving
/// and resizing the tiles themselves is done right on Home: Edit, or press and hold.)
struct EditHomeView: View {
    @Environment(Fleet.self) private var fleet
    @Environment(\.dismiss) private var dismiss
    private let layout = HomeLayout.shared
    private let home = SmartHome.shared
    @State private var confirmReset = false
    // How something gets into Favorites, in this device's words (a Mac is right-clicked, not touched and held).
    #if os(macOS)
    private static let howToFavorite: LocalizedStringKey = "Right-click anything on Home and choose Add to Favorites."
    #else
    private static let howToFavorite: LocalizedStringKey = "Touch and hold anything on Home and choose Add to Favorites."
    #endif

    var body: some View {
        @Bindable var layout = layout
        // Worked out once for the sheet (three parts of it list the rooms).
        let rooms = homeRooms(fleet)
        let grouped = layout.groupByRoom
        // The favourites in the order Home's Favorites tab shows them (not the order they were starred in).
        let cameraIDs = Set(NestCameras.shared.cameras.map(\.id))
        let tvIDs = Set(fleet.tvs.map(\.id))
        let starred = layout.boardOrder(favoritesKey, layout.favoritesByKind(isCamera: { cameraIDs.contains($0) }, isTV: { tvIDs.contains($0) }))
        let moveSection: ((IndexSet, Int) -> Void)? = grouped ? nil : { from, to in
            HomeLayout.shared.sections.move(fromOffsets: from, toOffset: to)
        }
        NavigationStack {
            List {
                Section {
                    ForEach(layout.sections, id: \.self) { key in
                        Toggle(HomeLayout.title(key), isOn: shown(section: key))
                    }
                    // Their order is Home's only while Home isn't grouped by room (grouped, each room is a part of Home
                    // and the rooms have their own order, below): no dragging that does nothing, and no line offering it.
                    .onMove(perform: moveSection)
                } header: { Text("Sections") } footer: {
                    Text(grouped ? "Turn one off to hide it." : "Drag to change the order of Home. Turn one off to hide it.")
                }

                Section {
                    if layout.favorites.isEmpty {
                        Text(Self.howToFavorite).foregroundStyle(.secondary)
                    }
                    ForEach(starred, id: \.self) { id in Text(favoriteName(id)) }
                        .onMove { from, to in
                            var moved = starred
                            moved.move(fromOffsets: from, toOffset: to)
                            // Home's Favorites tab follows this order (the ones not dragged stay where Home has them).
                            layout.setBoard(favoritesKey, moved)
                        }
                        .onDelete { offsets in for i in offsets where starred.indices.contains(i) { layout.toggleFavorite(starred[i]) } }
                } header: { Text("Favorites") } footer: {
                    #if os(macOS)
                    // (A Mac with a mouse has no swipe: the tile's own menu takes it out.)
                    Text("Favorites come first on Home. Drag to reorder. To remove one, right-click it on Home and choose Remove from Favorites. On Home itself, Edit lets you drag and resize every tile.")
                    #else
                    Text("Favorites come first on Home. Drag to reorder; swipe to remove. On Home itself, Edit lets you drag and resize every tile.")
                    #endif
                }

                Section {
                    ForEach(rooms, id: \.self) { r in
                        Toggle(r, isOn: Binding(get: { layout.pinned(in: [r]).count == 1 }, set: { _ in layout.togglePinned(r) }))
                    }
                } header: { Text("Room Bar") } footer: {
                    Text("The rooms with their own button on Home, after Favorites. Every other room is under More.")
                }

                Section {
                    Toggle("Group by Room", isOn: $layout.groupByRoom)
                    if layout.groupByRoom {
                        ForEach(layout.arrangeRooms(rooms), id: \.self) { r in Text(r) }
                            .onMove { layout.moveRooms(rooms, from: $0, to: $1) }
                    }
                } header: { Text("Rooms") } footer: {
                    Text(layout.groupByRoom ? "Home shows each room with everything in it. Drag rooms into the order you want." : "Home shows Cameras, TVs, Speakers, Lights and Devices each together.")
                }

                let tvs = fleet.tvs.filter { !$0.isUnpaired }
                if !tvs.isEmpty {
                    Section("TVs") {
                        ForEach(layout.arrange(tvs, in: "tvs", includeHidden: true)) { tv in
                            Toggle(tv.name, isOn: shown(item: tv.id))
                        }
                        .onMove { layout.move(tvs, in: "tvs", from: $0, to: $1) }
                    }
                }
                if !home.speakers.isEmpty {
                    Section("Speakers") {
                        ForEach(layout.arrange(home.speakers, in: "speakers", includeHidden: true)) { r in
                            Toggle(r.name, isOn: shown(item: r.id))
                        }
                        .onMove { layout.move(home.speakers, in: "speakers", from: $0, to: $1) }
                    }
                }
                if !home.lights.isEmpty {
                    Section("Lights") {
                        ForEach(layout.arrange(home.lights, in: "lights", includeHidden: true)) { l in
                            Toggle(l.name, isOn: shown(item: l.id))
                        }
                        .onMove { layout.move(home.lights, in: "lights", from: $0, to: $1) }
                    }
                }
                let cams = NestCameras.shared.cameras
                if !cams.isEmpty {
                    Section("Cameras") {
                        ForEach(layout.arrange(cams, in: "cameras", includeHidden: true)) { c in
                            Toggle(c.name, isOn: shown(item: c.id))
                        }
                        .onMove { layout.move(cams, in: "cameras", from: $0, to: $1) }
                    }
                }
                let devices = AccessoryStore.shared.all
                if !devices.isEmpty {
                    Section("Devices") {
                        ForEach(layout.arrange(devices, in: "devices", includeHidden: true)) { d in
                            Toggle(d.name, isOn: shown(item: d.id))
                        }
                        .onMove { layout.move(devices, in: "devices", from: $0, to: $1) }
                    }
                }
                Section {
                    Button("Reset to Default", role: .destructive) { confirmReset = true }
                        .confirmationDialog("Reset Home’s layout?", isPresented: $confirmReset, titleVisibility: .visible) {
                            Button("Reset", role: .destructive) { withAnimation { layout.reset() } }
                        } message: {
                            Text("Sections, tile order and sizes, and hidden items go back to how they started. Favorites stay.")
                        }
                }
            }
            #if os(iOS) || os(tvOS)
            .environment(\.editMode, .constant(.active))
            #endif
            .navigationTitle("Rooms & Sections")
            .inlineTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 420, maxWidth: .infinity, minHeight: 520, idealHeight: 520, maxHeight: .infinity)
        #endif
    }

    private func favoriteName(_ id: String) -> String {
        if let t = fleet.tv(id) { return t.name }
        if let c = NestCameras.shared.cameras.first(where: { $0.id == id }) { return c.name }
        if let r = home.speaker(id) { return r.name }
        if let l = home.light(id) { return l.name }
        if let d = AccessoryStore.shared.device(id) { return d.name }
        return "Unavailable"
    }

    private func shown(section key: String) -> Binding<Bool> {
        Binding(get: { !layout.hiddenSections.contains(key) },
                set: { on in if on { layout.hiddenSections.remove(key) } else { layout.hiddenSections.insert(key) } })
    }

    private func shown(item id: String) -> Binding<Bool> {
        Binding(get: { !layout.hiddenItems.contains(id) },
                set: { on in if on { layout.hiddenItems.remove(id) } else { layout.hiddenItems.insert(id) } })
    }
}
